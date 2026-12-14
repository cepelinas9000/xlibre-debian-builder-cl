#!/bin/bash
#
# 03-build-all.sh — sbuild-based parallel orchestrator (refactored)
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Global state / cleanup
# ---------------------------------------------------------------------------

ORIG_BASHPID=$$
RESULTS_DIR=$(mktemp -d)
TMP_DIRS=()
TMP_DIRS_FILE="$RESULTS_DIR/.tmp_dirs"
: > "$TMP_DIRS_FILE"

register_tmpdir() {
    local d="$1"
    TMP_DIRS+=("$d")
    printf '%s\n' "$d" >> "$TMP_DIRS_FILE"
}

cleanup() {
    [[ "${BASHPID:-$$}" == "${ORIG_BASHPID}" ]] || return 0
    local d
    if [[ -f "$TMP_DIRS_FILE" ]]; then
        while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            rm -rf "$d" 2>/dev/null || true
        done < "$TMP_DIRS_FILE"
    fi
    rm -rf "$RESULTS_DIR" "${TMP_DIRS[@]}" 2>/dev/null || true
}
trap cleanup EXIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_META="$SCRIPT_DIR/debian-meta"
GIT_REPOS="$SCRIPT_DIR/git-repos"
WORKSPACE="$SCRIPT_DIR/workspace"
OUT="$SCRIPT_DIR/out"
BOOTSTRAP_REPO="$OUT/_bootstrap"

# ===========================================================================
# OS family + host codename + mirror/keyring/components detection
# ===========================================================================
HOST_SUITE=""; HOST_MIRROR=""; HOST_ID=""
if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    HOST_ID="${ID:-}"
fi

OS_FAMILY="${OS_FAMILY:-}"
if [[ -z "$OS_FAMILY" ]]; then
    case "$HOST_ID" in
        devuan) OS_FAMILY="devuan" ;;
        ubuntu) OS_FAMILY="ubuntu" ;;
        debian) OS_FAMILY="debian" ;;
        *)
            if [[ -f /usr/share/keyrings/devuan-archive-keyring.gpg ]]; then
                OS_FAMILY="devuan"
            elif [[ -f /usr/share/keyrings/ubuntu-archive-keyring.gpg ]]; then
                OS_FAMILY="ubuntu"
            else
                OS_FAMILY="debian"
            fi
            ;;
    esac
fi

if [[ -z "$HOST_SUITE" ]]; then HOST_SUITE="${VERSION_CODENAME:-}"; fi
if [[ -z "$HOST_SUITE" ]]; then HOST_SUITE="${UBUNTU_CODENAME:-}"; fi
if [[ -z "$HOST_SUITE" ]] && command -v lsb_release >/dev/null 2>&1; then
    HOST_SUITE=$(lsb_release -cs 2>/dev/null || true)
fi
if [[ -z "$HOST_SUITE" && -f /etc/debian_version ]]; then
    _dv=$(cat /etc/debian_version 2>/dev/null || true)
    case "$_dv" in
        */*)  HOST_SUITE="${_dv%%/*}" ;;
        sid)  HOST_SUITE="sid" ;;
    esac
    unset _dv
fi

: "${SUITE:=$HOST_SUITE}"
[[ -n "$SUITE" ]] || { echo "ERROR: cannot detect suite from host; set SUITE explicitly" >&2; exit 1; }
if [[ -n "$HOST_SUITE" && "$SUITE" != "$HOST_SUITE" ]]; then
    echo "NOTE: SUITE=$SUITE differs from host codename '$HOST_SUITE'" >&2
fi

ARCH="$(dpkg --print-architecture)"
case "$OS_FAMILY" in
    debian) HOST_MIRROR="http://deb.debian.org/debian" ;;
    devuan) HOST_MIRROR="http://deb.devuan.org/merged" ;;
    ubuntu)
        case "$ARCH" in
            amd64|i386) HOST_MIRROR="http://archive.ubuntu.com/ubuntu" ;;
            *)          HOST_MIRROR="http://ports.ubuntu.com/ubuntu-ports" ;;
        esac
        ;;
    *) echo "ERROR: unknown OS_FAMILY='$OS_FAMILY'" >&2; exit 1 ;;
esac
: "${MIRROR:=$HOST_MIRROR}"

case "$OS_FAMILY" in
    debian) : "${KEYRING:=/usr/share/keyrings/debian-archive-keyring.gpg}" ;;
    devuan) : "${KEYRING:=/usr/share/keyrings/devuan-archive-keyring.gpg}" ;;
    ubuntu) : "${KEYRING:=/usr/share/keyrings/ubuntu-archive-keyring.gpg}" ;;
esac

case "$OS_FAMILY" in
    ubuntu) : "${COMPONENTS:=main restricted universe multiverse}" ;;
    *)      : "${COMPONENTS:=main}" ;;
esac

_keyring_package() {
    case "$OS_FAMILY" in
        debian) printf 'debian-archive-keyring' ;;
        ubuntu) printf 'ubuntu-keyring' ;;
        devuan) printf 'devuan-keyring' ;;
        *)      printf 'debian-archive-keyring' ;;
    esac
}

_make_setup_hook() {
    [[ -f "$KEYRING" ]] || { printf ''; return; }
    printf 'mkdir -p "$1/etc/apt/trusted.gpg.d" && cp "%s" "$1/etc/apt/trusted.gpg.d/" 2>/dev/null || true' "$KEYRING"
}

SDK_PKG="${SDK_PKG:-xlibre-server}"
CHROOT_MODE="${CHROOT_MODE:-unshare}"
REBUILD_CHROOT="${REBUILD_CHROOT:-0}"
: "${BASE_TARBALL:=$HOME/.cache/sbuild/${SUITE}-${ARCH}.tar.zst}"

# Internal profile names → out/<branch>/<profile>/ directory names.
PROFILES=( ${PROFILES:-modern v470 v340} )
SDK_INDEPENDENT=( ${SDK_INDEPENDENT:-xorgproto} )

# ---------------------------------------------------------------------------
# Map internal profile names to Debian Build-Profiles (DEB_BUILD_PROFILES).
#
#   modern  → ""                         (stock server, no legacy Nvidia)
#   v470    → "pkg.xlibre.legacy470"     (matches debian/control Build-Profiles:)
#   v340    → "pkg.xlibre.legacy340"
#
# Unknown names pass through verbatim, so you can extend PROFILES with any
# Debian build profile (e.g. "cross", "stage1") if a package needs it.
# ---------------------------------------------------------------------------
_profile_to_deb_profile() {
    case "$1" in
        modern) printf '' ;;
        v470)   printf 'pkg.xlibre.legacy470' ;;
        v340)   printf 'pkg.xlibre.legacy340' ;;
        *)      printf '%s' "$1" ;;
    esac
}

# Combine several comma-separated profile lists into one, deduping.
_combine_profiles() {
    local -a arr=()
    local arg part existing dup
    for arg in "$@"; do
        [[ -z "$arg" ]] && continue
        IFS=',' read -ra parts <<< "$arg"
        for part in "${parts[@]}"; do
            [[ -z "$part" ]] && continue
            dup=0
            for existing in "${arr[@]}"; do
                [[ "$existing" == "$part" ]] && { dup=1; break; }
            done
            [[ "$dup" == "0" ]] && arr+=("$part")
        done
    done
    (IFS=','; printf '%s' "${arr[*]}")
}

# ---------------------------------------------------------------------------
# Packages baked into the base chroot tarball (in addition to the keyring).
# Sources (all combined, deduplicated):
#   - $CHROOT_EXTRA_PACKAGES  (space-separated, env var)
#   - $DEBIAN_META/chroot-packages.conf (one per line, '#' comments)
# ---------------------------------------------------------------------------
: "${CHROOT_EXTRA_PACKAGES:=x11-xserver-utils xauth x11-utils}"

_chroot_extra_packages() {
    local p line
    for p in ${CHROOT_EXTRA_PACKAGES:-}; do
        printf '%s\n' "$p"
    done
    local file="$DEBIAN_META/chroot-packages.conf"
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        printf '%s\n' "$line"
    done < "$file"
}

# IMPORTANT: do NOT use ".packages" as the sidecar suffix — sbuild's unshare
# chroot backend treats "<chroot>.packages" as a tar archive and will abort
# with "failed reading 512 bytes" if it finds a plain-text file there.
_tarball_packages_file() { printf '%s.extra-pkgs' "$BASE_TARBALL"; }

_tarball_packages_check() {
    local file; file=$(_tarball_packages_file)
    local desired; desired=$( { printf '%s\n' "$(_keyring_package)"; _chroot_extra_packages; } | sort -u)
    if [[ ! -f "$file" ]]; then
        warn "base tarball has no recorded package list."
        warn "  desired: $(echo "$desired" | tr '\n' ' ')"
        warn "  set REBUILD_CHROOT=1 to (re)build with the current list"
        return 0
    fi
    local actual; actual=$(sort -u "$file")
    [[ "$desired" == "$actual" ]] && return 0
    warn "base tarball package list differs from current configuration:"
    warn "  desired:    $(echo "$desired" | tr '\n' ' ')"
    warn "  in tarball: $(echo "$actual" | tr '\n' ' ')"
    warn "  set REBUILD_CHROOT=1 to rebuild the tarball"
}

BUILD_PROFILES="${BUILD_PROFILES:-}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"

FETCH="${FETCH:-0}"
REBUILD="${REBUILD:-0}"
DRY_RUN="${DRY_RUN:-0}"
SKIP_REPOS="${SKIP_REPOS:-0}"

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
plog() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; exit 1; }
slug() { printf '%s' "$1" | tr '/' '-'; }

mark()  { echo "$2" > "$RESULTS_DIR/$1"; }
count_ok() {
    local prefix=$1 n=0 f
    for f in "$RESULTS_DIR/${prefix}".*; do
        [[ -f "$f" ]] && [[ "$(cat "$f")" == "ok" ]] && n=$((n+1))
    done
    echo "$n"
}

# ===========================================================================
# Chroot-setup-commands script: find and install staged extra debs.
# Runs *inside* the chroot, before apt-get build-dep.
# ===========================================================================
MARKER_SETUP_CMD='
m=""
for base in /build /tmp /var/lib/sbuild; do
    [ -d "$base" ] || continue
    found=$(find "$base" -maxdepth 5 -name .sbuild-extra-debs-marker 2>/dev/null | head -n1)
    if [ -n "$found" ]; then m="$found"; break; fi
done
if [ -n "$m" ]; then
    d=$(dirname "$m")
    n=$(ls "$d"/*.deb 2>/dev/null | wc -l)
    echo "[sbuild-extra-debs] marker=$m debs=$n"
    if [ "$n" -gt 0 ]; then
        DEBIAN_FRONTEND=noninteractive apt-get -y \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            install "$d"/*.deb
    else
        echo "[sbuild-extra-debs] marker found but no .deb files — nothing to do"
    fi
else
    echo "[sbuild-extra-debs] no marker found (no extra debs staged)"
fi
'

stage_extra_debs() {
    local build_out="$1"; shift
    local stage="$build_out/.extra-debs"
    mkdir -p "$stage"
    local src deb
    for src in "$@"; do
        [[ -d "$src" ]] || continue
        for deb in "$src"/*.deb; do
            [[ -f "$deb" ]] || continue
            cp -f "$deb" "$stage/"
        done
    done
    touch "$stage/.sbuild-extra-debs-marker"
}

# ===========================================================================
# Per-run sbuild config (auto-generated)
# ===========================================================================
SBUILD_CONFIG_FILE="$RESULTS_DIR/sbuild.conf"

_generate_sbuild_config() {
    local components_csv keyring_pkg setup_hook
    components_csv=$(echo "$COMPONENTS" | tr ' ' ',')
    keyring_pkg=$(_keyring_package)
    setup_hook=$(_make_setup_hook)

    cat > "$SBUILD_CONFIG_FILE" <<EOF
if (-r "\$ENV{HOME}/.config/sbuild/config.pl") {
    do "\$ENV{HOME}/.config/sbuild/config.pl";
}
\$chroot_mode = "$CHROOT_MODE";
\$environment_filter = [
    '^PATH\$',
    '^TERM\$',
    '^HOME\$',
    '^LOGNAME\$',
    '^USER\$',
    '^USERNAME\$',
    '^SHELL\$',
    '^LANG\$',
    '^LANGUAGE\$',
    '^LC_.*\$',
    '^SOURCE_DATE_EPOCH\$',
    '^DEB(IAN|SIGN)?_[A-Z_]+\$',
    '^(C(PP|XX)?|LD|F)FLAGS(_APPEND)?\$',
    '^DEB_BUILD_OPTIONS\$',
    '^DEB_BUILD_PROFILES\$',
];
\$unshare_mmdebstrap_extra_args = [
    qr/^(${SUITE})\$/ , [
        '--mirror=${MIRROR}',
        '--components=${components_csv}',
        '--include=${keyring_pkg}',
        '--setup-hook=${setup_hook}',
    ],
];
EOF
    log "generated sbuild config: $SBUILD_CONFIG_FILE"
}

# ===========================================================================
# State helpers
# ===========================================================================
state_get() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 0
    grep -E "^${key}=" "$file" 2>/dev/null | head -n1 | cut -d= -f2- || true
}
state_write() {
    local file="$1"; shift
    local tmp="${file}.tmp.$$"
    mkdir -p "$(dirname "$file")"
    : > "$tmp"
    while [[ $# -gt 1 ]]; do printf '%s=%s\n' "$1" "$2" >> "$tmp"; shift 2; done
    mv "$tmp" "$file"
}

tree_version() {
    local tree="$1"
    local pkg; pkg=$(basename "$(dirname "$tree")")
    if [[ -e "$tree/debian/changelog" ]]; then
        dpkg-parsechangelog -l"$tree/debian/changelog" -S Version 2>/dev/null
    elif [[ -e "$DEBIAN_META/$pkg/debian/changelog" ]]; then
        dpkg-parsechangelog -l"$DEBIAN_META/$pkg/debian/changelog" -S Version 2>/dev/null
    fi
}
tree_commit() { git -C "$1" rev-parse HEAD 2>/dev/null; }

sdk_state_path() { printf '%s/%s/.sdk.state' "$OUT" "$1"; }
pkg_state_path() { printf '%s/%s/%s/.%s.state' "$OUT" "$1" "$2" "$3"; }

# ===========================================================================
# Tool check, chroot setup
# ===========================================================================
check_tools() {
    local t
    for t in sbuild dpkg-buildpackage dpkg-scanpackages dpkg-parsechangelog; do
        command -v "$t" >/dev/null || die "missing tool: $t"
    done
    if [[ "$CHROOT_MODE" == "unshare" ]]; then
        command -v mmdebstrap >/dev/null || die "missing mmdebstrap"
    fi
    command -v gbp >/dev/null || warn "gbp not found; source builds will use dpkg-buildpackage + overlay"
}

_list_tarball() {
    local tarball="$1"
    case "$tarball" in
        *.tar.zst|*.tzst) tar --zstd -tf "$tarball" 2>/dev/null \
                              || tar -I zstd -tf "$tarball" 2>/dev/null \
                              || true ;;
        *.tar.xz)         tar -tJf "$tarball" 2>/dev/null || true ;;
        *.tar.gz|*.tgz)   tar -tzf "$tarball" 2>/dev/null || true ;;
        *.tar.bz2)        tar -tjf "$tarball" 2>/dev/null || true ;;
        *)                tar -tf  "$tarball" 2>/dev/null || true ;;
    esac
}

_tarball_has_keyring() {
    local tarball="$1"
    [[ -s "$tarball" ]] || return 1
    local listing
    listing=$(_list_tarball "$tarball")
    [[ -n "$listing" ]] || return 1
    printf '%s\n' "$listing" \
        | grep -qE '(^|/)usr/share/keyrings/[^/]*keyring[^/]*\.gpg$|(^|/)etc/apt/trusted\.gpg\.d/[^/]*keyring[^/]*\.gpg$|(^|/)etc/apt/trusted\.gpg$' \
        && return 0
    return 1
}

_migrate_old_packages_sidecar() {
    local old="${BASE_TARBALL}.packages"
    [[ -f "$old" ]] || return 0
    if _list_tarball "$old" | grep -q .; then
        return 0
    fi
    warn "removing stale plain-text sidecar: $old"
    warn "  (sbuild treats <chroot>.packages as a tar archive — never plain text)"
    rm -f "$old"
}

_chroot_create_unshare() {
    local components_csv keyring_pkg setup_hook
    components_csv=$(echo "$COMPONENTS" | tr ' ' ',')
    keyring_pkg=$(_keyring_package)
    setup_hook=$(_make_setup_hook)

    mkdir -p "$(dirname "$BASE_TARBALL")"
    rm -f "$BASE_TARBALL" "${BASE_TARBALL}.packages"

    local -a include_list=("$keyring_pkg")
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && include_list+=("$pkg")
    done < <(_chroot_extra_packages)

    log "creating base tarball (mmdebstrap): $BASE_TARBALL"
    log "  OS_FAMILY=$OS_FAMILY SUITE=$SUITE MIRROR=$MIRROR"
    log "  KEYRING=$KEYRING COMPONENTS='$COMPONENTS' KEYRING_PKG=$keyring_pkg"
    log "  include packages:          ${include_list[*]}"

    local -a args=(
        --variant=buildd
        --arch="$ARCH"
        --format=auto
        --components="$components_csv"
        --skip=output/mknod
    )
    local inc
    for inc in "${include_list[@]}"; do
        args+=(--include="$inc")
    done
    [[ -f "$KEYRING" ]]    && args+=(--keyring="$KEYRING")
    [[ -n "$setup_hook" ]] && args+=(--setup-hook="$setup_hook")
    args+=( "$SUITE" "$BASE_TARBALL" "$MIRROR" )

    (
        for fd in {3..20}; do
            eval "exec $fd>&-"
        done
        mmdebstrap "${args[@]}"
    ) || die "mmdebstrap failed"

    [[ -s "$BASE_TARBALL" ]] || die "mmdebstrap produced empty tarball"

    { printf '%s\n' "${include_list[@]}"; } | sort -u > "$(_tarball_packages_file)"

    if ! _tarball_has_keyring "$BASE_TARBALL"; then
        warn "tarball created but no apt keyring detected inside it"
    fi
    log "base tarball created: $BASE_TARBALL ($(du -h "$BASE_TARBALL" | cut -f1))"
}

_chroot_create_schroot() {
    local stale=( /etc/schroot/chroot.d/*"${SUITE}-${ARCH}-sbuild"* )
    if (( ${#stale[@]} )) && [[ -e "${stale[0]}" ]]; then
        log "removing stale schroot configs: ${stale[*]}"
        sudo rm -f "${stale[@]}"
    fi
    sudo rm -f "$BASE_TARBALL" "${BASE_TARBALL}.packages"
    [[ -f "$KEYRING" ]] || warn "archive keyring not found: $KEYRING"

    local -a include_list=("$(_keyring_package)")
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && include_list+=("$pkg")
    done < <(_chroot_extra_packages)
    local include_csv
    include_csv=$(IFS=,; echo "${include_list[*]}")

    log "creating base tarball (sbuild-createchroot): $BASE_TARBALL"
    log "  include packages:          ${include_list[*]}"

    local tmp; tmp=$(mktemp -d); register_tmpdir "$tmp"
    sudo sbuild-createchroot \
        --make-sbuild-tarball="$BASE_TARBALL" \
        --keyring="$KEYRING" \
        --components="$(echo "$COMPONENTS" | tr ' ' ',')" \
        --debootstrap-options="--include=$include_csv" \
        "$SUITE" "$tmp/chroot" "$MIRROR" \
        || die "sbuild-createchroot failed"

    { printf '%s\n' "${include_list[@]}"; } | sort -u > "$(_tarball_packages_file)"
}

setup_chroot() {
    if [[ "$CHROOT_MODE" != "unshare" ]]; then
        log "chroot mode: $CHROOT_MODE (assuming chroot '$SUITE' exists)"; return
    fi

    _migrate_old_packages_sidecar

    if [[ "$REBUILD_CHROOT" == "1" ]]; then
        log "REBUILD_CHROOT=1 → rebuilding base tarball"
        _chroot_create_unshare; return
    fi
    if [[ -f "$BASE_TARBALL" ]]; then
        local age_days
        age_days=$(( ( $(date +%s) - $(stat -c %Y "$BASE_TARBALL") ) / 86400 ))
        log "base tarball OK: $BASE_TARBALL (age ${age_days}d)"
        log "  configured extra packages: $( _chroot_extra_packages | tr '\n' ' ')"
        _tarball_packages_check
        if ! _tarball_has_keyring "$BASE_TARBALL"; then
            warn "existing tarball has no apt keyring — 'apt-get update' will fail"
            warn "  set REBUILD_CHROOT=1 to recreate it"
        fi
        if (( age_days > 30 )); then
            warn "base tarball is ${age_days} days old — consider REBUILD_CHROOT=1"
        fi
        return
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
        warn "base tarball missing: $BASE_TARBALL (DRY_RUN: continuing)"; return
    fi
    log "base tarball missing: $BASE_TARBALL → creating automatically"
    _chroot_create_unshare
}

# ===========================================================================
# releases.conf
# ===========================================================================
read_releases() {
    local repo="$1"
    local conf="$DEBIAN_META/$repo/releases.conf"
    if [[ ! -f "$conf" ]]; then printf 'HEAD||primary\n'; return; fi
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        set -- $line
        printf '%s|%s|%s\n' "$1" "${2-}" "${3-}"
    done < "$conf"
}

# ===========================================================================
# Extra build profiles per package (optional profiles.conf)
# ===========================================================================
pkg_build_profiles() {
    local pkg=$1
    local conf="$DEBIAN_META/$pkg/profiles.conf"
    if [[ ! -f "$conf" ]]; then printf '%s' "$BUILD_PROFILES"; return; fi

    local result="" line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line//[$' \t']/}"
        [[ -z "$line" ]] && continue
        [[ "$line" == "none" ]] && { printf ''; return; }
        local -a pieces; IFS=',' read -ra pieces <<< "$line"
        local p
        for p in "${pieces[@]}"; do
            [[ -z "$p" ]] && continue
            result="${result:+$result,}$p"
        done
    done < "$conf"
    printf '%s' "$result"
}

# ===========================================================================
# Source preparation
# ===========================================================================
locate_debian_dir() {
    local tree="$1"
    local pkg; pkg=$(basename "$(dirname "$tree")")
    if [[ -e "$tree/debian/changelog" ]]; then printf '%s' "$tree/debian"; return 0; fi
    if [[ -e "$DEBIAN_META/$pkg/debian/changelog" ]]; then
        printf '%s' "$DEBIAN_META/$pkg/debian"; return 0
    fi
    return 1
}

prepare_source() {
    local tree="$1" outdir="$2"
    [[ -d "$tree" ]] || { warn "no tree: $tree"; return 1; }
    mkdir -p "$outdir"
    local build_log="$outdir/source-build.log"

    local debian_src=""
    debian_src=$(locate_debian_dir "$tree") \
        || { warn "no debian/ for $tree"; return 1; }

    local version source format
    version=$(dpkg-parsechangelog -l"$debian_src/changelog" -S Version 2>/dev/null)
    source=$(dpkg-parsechangelog -l"$debian_src/changelog" -S Source  2>/dev/null)
    [[ -n "$version" && -n "$source" ]] \
        || { warn "cannot parse $debian_src/changelog"; return 1; }

    format=""
    [[ -f "$debian_src/source/format" ]] && format=$(cat "$debian_src/source/format")
    format="${format:-3.0 (quilt)}"

    local ver_no_epoch="${version#*:}"
    local upstream_version="$ver_no_epoch"
    [[ "$format" == *quilt* ]] && upstream_version="${ver_no_epoch%-*}"

    plog "    source: $tree (debian ← $debian_src) — $source $version [$format]"

    local workdir="$outdir/${source}-${upstream_version}"
    rm -rf "$workdir"; mkdir -p "$workdir"
    ( cd "$tree" && tar -cf - --exclude=.git --exclude=./debian . ) \
        | ( cd "$workdir" && tar -xf - ) \
        || { warn "failed to stage upstream from $tree"; return 1; }

    if [[ "$format" == *quilt* ]]; then
        local orig="$outdir/${source}_${upstream_version}.orig.tar.xz"
        plog "    creating orig tarball: $(basename "$orig")"
        if ! tar -cJf "$orig" -C "$outdir" "$(basename "$workdir")" >>"$build_log" 2>&1; then
            warn "failed to create orig tarball for $source"
            sed 's/^/      /' "$build_log" >&2
            return 1
        fi
    fi

    mkdir -p "$workdir/debian"
    if ! cp -rL "$debian_src/." "$workdir/debian/" >>"$build_log" 2>&1; then
        warn "failed to copy debian/ into staging"
        sed 's/^/      /' "$build_log" >&2
        return 1
    fi

    if ! ( cd "$workdir" && dpkg-buildpackage -S -us -uc -d -nc >>"$build_log" 2>&1 ); then
        warn "source build failed: $tree"
        sed 's/^/      /' "$build_log" >&2
        return 1
    fi

    local dsc
    dsc=$(ls "$outdir"/*.dsc 2>/dev/null | head -n1)
    [[ -n "$dsc" ]] || { warn "no .dsc produced from $tree"; return 1; }
    printf '%s' "$dsc"
}

run_sbuild() {
    local dsc="$1" build_out="$2"; shift 2
    mkdir -p "$build_out"

    local -a args=(
        --dist="$SUITE"
        --chroot-mode="$CHROOT_MODE"
        --build-dir="$build_out"
        --no-run-lintian
        --no-run-piuparts
        --no-run-autopkgtest
        --no-clean-source
        --chroot-setup-commands="$MARKER_SETUP_CMD"
    )
    local deb
    for deb in "$build_out"/.extra-debs/*.deb; do
        [[ -f "$deb" ]] || continue
        args+=(--extra-package="$deb")
    done
    args+=("$@")
    args+=("$dsc")

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN: SBUILD_CONFIG=$SBUILD_CONFIG_FILE sbuild ${args[*]}"
        return 0
    fi

    # Build profiles go exclusively through --profiles=; we add "nocheck"
    # to skip dh_auto_test.  DEB_BUILD_OPTIONS=nocheck below is the standard
    # "skip tests" toggle.  DEB_BUILD_PROFILES is NOT set in the environment
    # (sbuild controls it via --profiles).
    DEB_BUILD_OPTIONS="${DEB_BUILD_OPTIONS:+$DEB_BUILD_OPTIONS }nocheck" \
    SBUILD_CONFIG="$SBUILD_CONFIG_FILE" sbuild "${args[@]}"
}

# ===========================================================================
# Deb placement, repo generation
# ===========================================================================
place_deb() {
    local deb="$1" dest="$2"
    local base; base=$(basename "$deb")
    local pkg="${base%%_*}"
    mkdir -p "$dest"
    local f
    for f in "$dest/${pkg}_"*.deb; do [[ -f "$f" ]] && rm -f "$f"; done
    cp "$deb" "$dest/"
}

generate_repo() {
    local dir="$1"
    [[ -d "$dir" ]] || return 0
    compgen -G "$dir/*.deb" >/dev/null || return 0
    if [[ "$DRY_RUN" == "1" ]]; then echo "DRY-RUN: dpkg-scanpackages $dir"; return 0; fi

    (
        cd "$dir"
        dpkg-scanpackages -m . /dev/null > Packages 2>/dev/null \
            || dpkg-scanpackages -m .       > Packages
        gzip -9 -c Packages > Packages.gz
        cat > Release <<EOF
Origin: xlibre-local
Label: xlibre-local
Suite: local
Codename: local
Architectures: $ARCH
Date: $(date -u '+%a, %d %b %Y %H:%M:%S UTC')
Description: $(basename "$(dirname "$dir")")/$(basename "$dir")
EOF
    )
}

copy_all_debs() {
    local src_dir="$1" dst_dir="$2"
    local deb
    for deb in "$src_dir"/*.deb; do
        [[ -f "$deb" ]] || continue
        place_deb "$deb" "$dst_dir"
    done
}

# ===========================================================================
# Phase 1 — SDK-independent packages
# ===========================================================================
build_independent_once() {
    local pkg="$1"
    local tree="$WORKSPACE/$pkg/HEAD"
    local state="$BOOTSTRAP_REPO/.${pkg}.state"
    [[ -d "$tree" ]] || { warn "$pkg: no tree at $tree"; return 0; }

    local version commit profiles
    version=$(tree_version "$tree"); commit=$(tree_commit "$tree")
    profiles=$(pkg_build_profiles "$pkg")

    if [[ "$REBUILD" != "1" && -f "$state" ]] \
       && [[ "$(state_get "$state" version)"  == "$version" ]] \
       && [[ "$(state_get "$state" commit)"   == "$commit"  ]] \
       && [[ "$(state_get "$state" profiles)" == "$profiles" ]]; then
        log "  $pkg $version ($commit) up to date"; return 0
    fi

    log "  build: $pkg $version ($commit) [profiles='$profiles']"

    local tmp; tmp=$(mktemp -d); register_tmpdir "$tmp"
    local dsc
    dsc=$(prepare_source "$tree" "$tmp") \
        || { warn "$pkg: source build failed"; return 0; }

    mkdir -p "$tmp/out"

    local -a sargs=()
    local combined
    combined=$(_combine_profiles "$profiles" "nocheck")
    [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

    if ! run_sbuild "$dsc" "$tmp/out" "${sargs[@]}"; then
        warn "$pkg: sbuild failed"; return 0
    fi

    local n=0 deb
    for deb in "$tmp/out"/*.deb; do
        [[ -f "$deb" ]] || continue
        place_deb "$deb" "$BOOTSTRAP_REPO"
        n=$((n+1))
    done
    log "  $pkg: $n deb(s) → $BOOTSTRAP_REPO"

    state_write "$state" \
        version  "$version" commit "$commit" \
        profiles "$profiles" \
        built_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    mark "bootstrap.$pkg" ok
}

# ===========================================================================
# Phase 2 — SDK per branch (built once per profile)
# ===========================================================================
sdk_up_to_date() {
    local bslug="$1" version="$2" commit="$3" profiles="$4"
    local st; st=$(sdk_state_path "$bslug")
    [[ "$REBUILD" == "1" ]] && return 1
    [[ ! -f "$st" ]] && return 1
    [[ "$(state_get "$st" version)"  == "$version"  ]] || return 1
    [[ "$(state_get "$st" commit)"   == "$commit"   ]] || return 1
    [[ "$(state_get "$st" profiles)" == "$profiles" ]] || return 1
    local p
    for p in "${PROFILES[@]}"; do
        local d="$OUT/$bslug/$p"
        [[ -d "$d" ]] && compgen -G "$d/*.deb" >/dev/null || return 1
    done
    return 0
}

build_sdk_branch() {
    local branch="$1"
    local bslug; bslug=$(slug "$branch")
    local tree="$WORKSPACE/$SDK_PKG/$bslug"
    [[ -d "$tree" ]] || { warn "$SDK_PKG @ $branch: no tree"; return 0; }

    local version commit pkg_profiles
    version=$(tree_version "$tree"); commit=$(tree_commit "$tree")
    pkg_profiles=$(pkg_build_profiles "$SDK_PKG")
    [[ -n "$version" && -n "$commit" ]] \
        || { warn "$SDK_PKG @ $branch: version/commit unreadable"; return 0; }

    if sdk_up_to_date "$bslug" "$version" "$commit" "$pkg_profiles"; then
        log "  $SDK_PKG @ $branch: up to date ($version, $commit)"
        mark "sdk.$bslug" skipped; return 0
    fi

    log "  $SDK_PKG @ $branch — $version ($commit)"

    local tmp; tmp=$(mktemp -d); register_tmpdir "$tmp"
    local dsc
    dsc=$(prepare_source "$tree" "$tmp") \
        || { warn "$SDK_PKG @ $branch: source failed"; mark "sdk.$bslug" fail; return 0; }

    local failed=0 p
    for p in "${PROFILES[@]}"; do
        local deb_profile; deb_profile=$(_profile_to_deb_profile "$p")
        local combined
        combined=$(_combine_profiles "$pkg_profiles" "$deb_profile" "nocheck")

        local bdir="$tmp/out-$p"
        mkdir -p "$bdir"
        stage_extra_debs "$bdir" "$BOOTSTRAP_REPO"

        local -a sargs=()
        [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

        log "    $SDK_PKG @ $branch [$p] profiles='$combined'"
        if ! run_sbuild "$dsc" "$bdir" "${sargs[@]}"; then
            warn "$SDK_PKG @ $branch [$p]: sbuild failed"
            failed=1
            continue
        fi

        local dest="$OUT/$bslug/$p"
        mkdir -p "$dest"
        local deb n=0
        for deb in "$bdir"/*.deb; do
            [[ -f "$deb" ]] || continue
            place_deb "$deb" "$dest"
            n=$((n+1))
        done
        log "    $SDK_PKG @ $branch [$p]: $n deb(s) → $dest"
    done

    if [[ "$failed" == "1" ]]; then
        warn "$SDK_PKG @ $branch: one or more profiles failed"
        mark "sdk.$bslug" fail
        return 0
    fi

    for p in "${PROFILES[@]}"; do
        local d="$OUT/$bslug/$p"
        mkdir -p "$d"
        copy_all_debs "$BOOTSTRAP_REPO" "$d"
        generate_repo "$d"
    done

    state_write "$(sdk_state_path "$bslug")" \
        version  "$version" commit "$commit" \
        profiles "$pkg_profiles" \
        built_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    log "  $SDK_PKG @ $branch: distributed + repos generated"
    mark "sdk.$bslug" ok
}

# ===========================================================================
# Phase 3 — dependent packages
# ===========================================================================
pkg_needs_rebuild() {
    local pkg="$1" bslug="$2" profile="$3"
    local tree="$WORKSPACE/$pkg/HEAD"
    local st; st=$(pkg_state_path "$bslug" "$profile" "$pkg")
    local sdks; sdks=$(sdk_state_path "$bslug")

    [[ "$REBUILD" == "1" ]] && return 0
    [[ ! -f "$st"   ]] && return 0
    [[ ! -f "$sdks" ]] && return 0

    local v c sv sc profiles
    v=$(tree_version "$tree"); c=$(tree_commit "$tree")
    sv=$(state_get "$sdks" version); sc=$(state_get "$sdks" commit)
    profiles=$(pkg_build_profiles "$pkg")

    [[ "$(state_get "$st" version)"     == "$v"        ]] || return 0
    [[ "$(state_get "$st" commit)"      == "$c"        ]] || return 0
    [[ "$(state_get "$st" sdk_version)" == "$sv"       ]] || return 0
    [[ "$(state_get "$st" sdk_commit)"  == "$sc"       ]] || return 0
    [[ "$(state_get "$st" profiles)"    == "$profiles" ]] || return 0
    return 1
}

dispatch_pkg() {
    local spec="$1"
    local pkg bslug profile
    IFS='|' read -r pkg bslug profile <<< "$spec"

    local tree="$WORKSPACE/$pkg/HEAD"
    local dest="$OUT/$bslug/$profile"
    local sdks; sdks=$(sdk_state_path "$bslug")
    local tag="$bslug/$profile/$pkg"

    local version commit profiles sv sc
    version=$(tree_version "$tree"); commit=$(tree_commit "$tree")
    profiles=$(pkg_build_profiles "$pkg")
    sv=$(state_get "$sdks" version); sc=$(state_get "$sdks" commit)

    local deb_profile; deb_profile=$(_profile_to_deb_profile "$profile")
    local combined
    combined=$(_combine_profiles "$profiles" "$deb_profile" "nocheck")

    log "    BUILD: $pkg → $bslug/$profile profiles='$combined'"

    local tmp; tmp=$(mktemp -d); register_tmpdir "$tmp"
    local dsc
    dsc=$(prepare_source "$tree" "$tmp") \
        || { warn "$pkg @ $bslug/$profile: source failed"; mark "pkg.$tag" fail; return 0; }

    mkdir -p "$tmp/out"
    stage_extra_debs "$tmp/out" "$dest"
    local nd; nd=$(ls "$tmp/out/.extra-debs"/*.deb 2>/dev/null | wc -l)
    plog "    staged $nd deb(s) from $bslug/$profile for in-chroot install"

    local -a sargs=()
    [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

    if ! run_sbuild "$dsc" "$tmp/out" "${sargs[@]}"; then
        warn "$pkg @ $bslug/$profile: sbuild failed"; mark "pkg.$tag" fail; return 0
    fi

    local deb n=0
    for deb in "$tmp/out"/*.deb; do
        [[ -f "$deb" ]] || continue
        place_deb "$deb" "$dest"
        n=$((n+1))
    done
    log "    $pkg @ $bslug/$profile: $n deb(s)"

    state_write "$(pkg_state_path "$bslug" "$profile" "$pkg")" \
        version     "$version" \
        commit      "$commit" \
        sdk_version "$sv" \
        sdk_commit  "$sc" \
        profiles    "$profiles" \
        built_at    "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    mark "pkg.$tag" ok
}

# ===========================================================================
# Worker pool
# ===========================================================================
run_parallel() {
    local dispatch_fn=$1; shift
    local running=0 task
    for task in "$@"; do
        if (( running >= JOBS )); then wait -n 2>/dev/null || true; (( running-- )) || true; fi
        "$dispatch_fn" "$task" &
        (( running++ )) || true
    done
    wait 2>/dev/null || true
}

# ===========================================================================
# Main
# ===========================================================================
main() {
    [[ -d "$DEBIAN_META" ]] || die "missing $DEBIAN_META"
    [[ -d "$WORKSPACE"   ]] || die "missing $WORKSPACE (run 02-setup-worktress.sh)"
    mkdir -p "$OUT" "$BOOTSTRAP_REPO"

    check_tools
    _generate_sbuild_config
    setup_chroot

    if [[ "$FETCH" == "1" ]]; then
        local repo
        for repo in "$GIT_REPOS"/*/; do
            [[ -d "$repo/.git" ]] || continue
            log "fetch: $repo"
            git -C "$repo" fetch --all --tags --prune --quiet || warn "fetch failed: $repo"
        done
    fi

    local -a sdk_branches=()
    local branch prefix marker
    while IFS='|' read -r branch prefix marker; do
        [[ -n "$branch" ]] && sdk_branches+=("$branch")
    done < <(read_releases "$SDK_PKG")
    [[ ${#sdk_branches[@]} -gt 0 ]] || die "no branches for $SDK_PKG"

    local -a dep_pkgs=() indep_pkgs=()
    local d pkg p is_indep
    for d in "$DEBIAN_META"/*/; do
        [[ -d "$d/debian" ]] || continue
        pkg=$(basename "$d")
        [[ "$pkg" == "$SDK_PKG" ]] && continue
        is_indep=0
        for p in "${SDK_INDEPENDENT[@]}"; do
            [[ "$p" == "$pkg" ]] && { is_indep=1; break; }
        done
        if [[ "$is_indep" == "1" ]]; then indep_pkgs+=("$pkg"); else dep_pkgs+=("$pkg"); fi
    done

    log "OS family:                 $OS_FAMILY"
    log "Host codename:             ${HOST_SUITE:-<unknown>}"
    log "Suite / mirror:            $SUITE / $MIRROR"
    log "Keyring / pkg:             $KEYRING ($(_keyring_package))"
    log "Components:                $COMPONENTS"
    log "Base tarball:              $BASE_TARBALL"
    log "Chroot extra packages:     $( _chroot_extra_packages | tr '\n' ' ')"
    log "SBUILD_CONFIG:             $SBUILD_CONFIG_FILE"
    log "SDK branches:              ${sdk_branches[*]}"
    local p
    for p in "${PROFILES[@]}"; do
        local dp; dp=$(_profile_to_deb_profile "$p")
        log "  profile '$p'  → DEB_BUILD_PROFILES='${dp:-<none>}'"
    done
    log "Build profiles (global):   ${BUILD_PROFILES:-<none>}"
    log "Dependent packages:        ${#dep_pkgs[@]}"
    log "SDK-independent packages:  ${#indep_pkgs[@]} (${indep_pkgs[*]:-none})"
    log "Parallel jobs:             $JOBS"
    log "Chroot mode:               $CHROOT_MODE ($SUITE)"
    log "Output:                    $OUT"

    if [[ ${#indep_pkgs[@]} -gt 0 ]]; then
        log "=================================================="
        log "Phase 1: SDK-independent packages (built once)"
        log "=================================================="
        for pkg in "${indep_pkgs[@]}"; do build_independent_once "$pkg"; done
        generate_repo "$BOOTSTRAP_REPO"
    fi

    log "=================================================="
    log "Phase 2: build SDK ($SDK_PKG) per branch"
    log "=================================================="
    run_parallel build_sdk_branch "${sdk_branches[@]}"

    log "=================================================="
    log "Phase 3: dependent packages against each SDK"
    log "=================================================="
    local -a tasks=()
    local bslug profile
    for branch in "${sdk_branches[@]}"; do
        bslug=$(slug "$branch")
        for profile in "${PROFILES[@]}"; do
            local dir="$OUT/$bslug/$profile"
            if [[ ! -d "$dir" ]] || ! compgen -G "$dir/*.deb" >/dev/null; then
                warn "SDK $branch/$profile missing; skipping its dependents"
                continue
            fi
            for pkg in "${dep_pkgs[@]}"; do
                pkg_needs_rebuild "$pkg" "$bslug" "$profile" \
                    && tasks+=("$pkg|$bslug|$profile")
            done
        done
    done

    log "Tasks queued:              ${#tasks[@]}"
    [[ ${#tasks[@]} -gt 0 ]] && run_parallel dispatch_pkg "${tasks[@]}"

    if [[ "$SKIP_REPOS" != "1" ]]; then
        log "=================================================="
        log "Phase 4: regenerate repository indexes"
        log "=================================================="
        for branch in "${sdk_branches[@]}"; do
            bslug=$(slug "$branch")
            for profile in "${PROFILES[@]}"; do
                generate_repo "$OUT/$bslug/$profile"
            done
        done
        [[ ${#indep_pkgs[@]} -gt 0 ]] && generate_repo "$BOOTSTRAP_REPO"
    fi

    local total_pkg
    total_pkg=$(ls "$RESULTS_DIR"/pkg.* 2>/dev/null | wc -l)
    log "=================================================="
    log "Summary"
    log "  SDK builds:               $(count_ok sdk)"
    log "  Bootstrap builds:         $(count_ok bootstrap)"
    log "  Dep package builds (ok):  $(count_ok pkg)"
    log "  Dep package builds (fail):$(( total_pkg > 0 ? total_pkg - $(count_ok pkg) : 0 ))"
    log "  Repos under:              $OUT/<branch-slug>/{$(IFS=,; echo "${PROFILES[*]}")}"
    log "=================================================="
}

main "$@"

