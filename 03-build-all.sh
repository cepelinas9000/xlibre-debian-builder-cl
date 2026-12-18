#!/bin/bash
#
# 03-build-all.sh — sbuild-based parallel orchestrator (refactored)
#
# Environment variables of interest (in addition to the original set):
#   SBUILD_TMPDIR          Directory for sbuild/mmdebstrap/piuparts/autopkgtest
#                          temporary files.  Unset → TMPDIR/default.
#   USE_LVM=1              Use the schroot LVM-snapshot backend instead of the
#                          unshare tarball backend.
#   CHROOT_MODE=lvm        Convenience alias for USE_LVM=1, CHROOT_MODE=schroot.
#   LVM_DEVICE             e.g. /dev/vg_name/chroot_lv  (or set LVM_VG+LVM_LV).
#   LVM_VG / LVM_LV        Alternative to LVM_DEVICE.
#   LVM_SNAPSHOT_SIZE      Snapshot size passed to lvcreate (default 2G).
#   LVM_SNAPSHOT_OPTIONS   Full --size/--extents string (overrides SIZE).
#   LVM_LOCATION           Path inside the LV filesystem (default /).
#   LVM_CHROOT_NAME        schroot name (default ${SUITE}-${ARCH}-sbuild).
#   LVM_CHROOT_ALIASES     schroot aliases CSV.
#
# ---------------------------------------------------------------------------
# debian-meta branch overrides (IMPORTANT)
# ---------------------------------------------------------------------------
# Layout:
#   debian-meta/<pkg>/debian/<file>              — base override (any file)
#   debian-meta/<pkg>/branches/<branch>/<file>   — per-branch override (any file)
#
# Precedence (highest → lowest) for any file inside debian/:
#   branch override  >  base override  >  tree's own debian/
#
# Branch overrides apply to:
#   * the SDK package itself (build_sdk_branch), and
#   * every dependent package built against that branch (dispatch_pkg).
#
# This matters for epoch mismatches, e.g. a dependent's
#   Build-Depends: xserver-xlibre-dev (>= 2:1.16)
# cannot be satisfied by an SDK deb whose Version is "25.2.4-1" (epoch 0).
# Fix by either:
#   (A) bumping the SDK changelog to an epoch-bearing version, e.g.
#       debian-meta/xlibre-server/branches/release-25.2/debian/changelog
#       with top version line "2:25.2.4-1", or
#   (B) relaxing the dependent's constraint for that branch via
#       debian-meta/<pkg>/branches/release-25.2/debian/control
#       with e.g. "xserver-xlibre-dev (>= 1.0)".
# Both fixes require dispatch_pkg to honor $bslug (see below).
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
LOGS_DIR="$OUT/logs"

EXTRA_SOURCES_DIR="$SCRIPT_DIR/extra-sources"

# ===========================================================================
# Temporary directory control
# ===========================================================================
# When SBUILD_TMPDIR is set:
#   - TMPDIR is exported, so mktemp / mmdebstrap / piuparts / autopkgtest use it
#   - the generated sbuild.conf sets $unshare_tmpdir_template into it
#   - the sbuild invocation passes TMPDIR explicitly
# When unset: everything falls back to the ambient TMPDIR (usually /tmp).

SBUILD_TMPDIR="${SBUILD_TMPDIR:-}"
if [[ -n "$SBUILD_TMPDIR" ]]; then
    mkdir -p "$SBUILD_TMPDIR" || {
        echo "ERROR: cannot create SBUILD_TMPDIR='$SBUILD_TMPDIR'" >&2
        exit 1
    }
    if [[ ! -d "$SBUILD_TMPDIR" || ! -w "$SBUILD_TMPDIR" ]]; then
        echo "ERROR: SBUILD_TMPDIR is not a writable directory: $SBUILD_TMPDIR" >&2
        exit 1
    fi
    export TMPDIR="$SBUILD_TMPDIR"
fi


# Re-create RESULTS_DIR under TMPDIR (now that TMPDIR may be SBUILD_TMPDIR).
_prev_results="$RESULTS_DIR"
_tmpbase="${TMPDIR:-/tmp}"
_tmpbase="${_tmpbase%/}"
RESULTS_DIR=$(mktemp -d "${_tmpbase}/sbuild-results.XXXXXXXXXX")
TMP_DIRS_FILE="$RESULTS_DIR/.tmp_dirs"
: > "$TMP_DIRS_FILE"
rm -rf "$_prev_results" 2>/dev/null || true
unset _prev_results _tmpbase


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

# ---------------------------------------------------------------------------
# Backports + extra apt repositories
# ---------------------------------------------------------------------------
BACKPORTS="${BACKPORTS:-0}"
BACKPORTS_COMPONENTS="${BACKPORTS_COMPONENTS:-}"

# ---------------------------------------------------------------------------
# Apt cache
# ---------------------------------------------------------------------------
USE_APT_CACHE="${USE_APT_CACHE:-auto}"
APT_PROXY="${APT_PROXY:-}"

_backports_components() {
    if [[ -n "${BACKPORTS_COMPONENTS:-}" ]]; then
        printf '%s' "$BACKPORTS_COMPONENTS"
        return
    fi
    case "$OS_FAMILY" in
        ubuntu) printf 'main restricted universe multiverse' ;;
        *)      printf 'main' ;;
    esac
}

_generate_backports_content() {
    local comp; comp=$(_backports_components)
    cat <<EOF
Types: deb deb-src
URIs: ${MIRROR}
Suites: ${SUITE}-backports
Components: ${comp}
Enabled: yes
Signed-By: ${KEYRING}
EOF
}

_extra_source_files() {
    local d="$EXTRA_SOURCES_DIR"
    [[ -d "$d" ]] || return 0
    local f
    for f in "$d"/*.sources "$d"/*.list; do
        [[ -f "$f" ]] && printf '%s\n' "$f"
    done
}

# Emit shell commands that write the source files into a chroot.
# $1 = path prefix:   '$1'  for mmdebstrap hooks (chroot is $1),
#                     ''    for in-chroot sbuild commands (root is /).
#
# Each emitted command is terminated by a newline; there is NO leading ';'.
# NOTE: do NOT emit "printf '%s' ..." here.  sbuild's unshare backend passes
# --chroot-setup-commands strings through a printf-style expansion, so any
# literal "%s" in the command gets substituted (into "bash -i </dev/tty …").
# Use "echo '<b64>'" instead — base64 alphabet contains no '%', and `base64
# -d` ignores the trailing newline that `echo` adds.
_sources_setup_cmds() {
    local prefix="$1"
    local p="${prefix}/"
    local out=""

    if [[ "$BACKPORTS" == "1" ]]; then
        local content b64
        content=$(_generate_backports_content)
        b64=$(printf '%s' "$content" | base64 -w0)
        out+="mkdir -p \"${p}etc/apt/sources.list.d\" && echo '$b64' | base64 -d > \"${p}etc/apt/sources.list.d/backports.sources\""$'\n'
    else
        out+="rm -f \"${p}etc/apt/sources.list.d/backports.sources\""$'\n'
    fi

    local f name b64
    while IFS= read -r f; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f")
        b64=$(base64 -w0 < "$f")
        out+="mkdir -p \"${p}etc/apt/sources.list.d\" && echo '$b64' | base64 -d > \"${p}etc/apt/sources.list.d/$name\""$'\n'
    done < <(_extra_source_files)

    printf '%s' "$out"
}

_port_open() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -q ":${port} "
    elif command -v nc >/dev/null 2>&1; then
        nc -z localhost "$port" 2>/dev/null
    else
        return 1
    fi
}

_detect_apt_cache() {
    [[ -n "$APT_PROXY" ]] && return 0
    case "$USE_APT_CACHE" in
        0|no|off|false) return 1 ;;
        auto|1|yes|on|true) ;;
        *) warn "unknown USE_APT_CACHE='$USE_APT_CACHE'"; return 1 ;;
    esac
    if _port_open 3142; then
        APT_PROXY="http://localhost:3142"
        return 0
    fi
    [[ "$USE_APT_CACHE" != "auto" ]] && \
        warn "USE_APT_CACHE='$USE_APT_CACHE' but no service on localhost:3142"
    return 1
}

# Emit shell commands that write/remove /etc/apt/apt.conf.d/99proxy.
# See _sources_setup_cmds for why we use `echo` instead of `printf '%s'`.
_apt_proxy_setup_cmd() {
    local prefix="$1"
    local p="${prefix}/"
    if [[ -n "$APT_PROXY" ]]; then
        local content b64
        content="Acquire::http::Proxy \"$APT_PROXY\";"
        b64=$(printf '%s' "$content" | base64 -w0)
        printf 'mkdir -p "%setc/apt/apt.conf.d" && echo "%s" | base64 -d > "%setc/apt/apt.conf.d/99proxy"' \
            "$p" "$b64" "$p"
    else
        printf 'rm -f "%setc/apt/apt.conf.d/99proxy"' "$p"
    fi
}

_make_setup_hook() {
    local parts=()
    if [[ -f "$KEYRING" ]]; then
        parts+=("mkdir -p \"\$1/etc/apt/trusted.gpg.d\" && cp \"$KEYRING\" \"\$1/etc/apt/trusted.gpg.d/\" 2>/dev/null || true")
    fi
    if [[ -n "$APT_PROXY" ]]; then
        local content b64
        content="Acquire::http::Proxy \"$APT_PROXY\";"
        b64=$(printf '%s' "$content" | base64 -w0)
        parts+=("mkdir -p \"\$1/etc/apt/apt.conf.d\" && echo '$b64' | base64 -d > \"\$1/etc/apt/apt.conf.d/99proxy\"")
    fi
    if (( ${#parts[@]} == 0 )); then
        printf ''
        return
    fi
    local first=1 p
    for p in "${parts[@]}"; do
        if (( first )); then
            printf '%s' "$p"
            first=0
        else
            printf '\n%s' "$p"
        fi
    done
}

SDK_PKG="${SDK_PKG:-xlibre-server}"
CHROOT_MODE="${CHROOT_MODE:-unshare}"
REBUILD_CHROOT="${REBUILD_CHROOT:-0}"

# ---------------------------------------------------------------------------
# LVM snapshot chroot backend (opt-in via USE_LVM=1 or CHROOT_MODE=lvm)
# ---------------------------------------------------------------------------
USE_LVM="${USE_LVM:-0}"

LVM_DEVICE="${LVM_DEVICE:-}"
LVM_VG="${LVM_VG:-}"
LVM_LV="${LVM_LV:-}"

LVM_SNAPSHOT_SIZE="${LVM_SNAPSHOT_SIZE:-2G}"
LVM_SNAPSHOT_OPTIONS="${LVM_SNAPSHOT_OPTIONS:-}"
if [[ -z "$LVM_SNAPSHOT_OPTIONS" ]]; then
    LVM_SNAPSHOT_OPTIONS="--size ${LVM_SNAPSHOT_SIZE}"
fi

LVM_LOCATION="${LVM_LOCATION:-/}"

LVM_CHROOT_NAME="${LVM_CHROOT_NAME:-${SUITE}-${ARCH}-sbuild}"
LVM_CHROOT_ALIASES="${LVM_CHROOT_ALIASES:-${SUITE}-sbuild,${SUITE}-${ARCH},${SUITE}}"

# Default: uncompressed .tar.  mmdebstrap on this host only supports
# --format=tar (its --format values are auto/directory/tar/squashfs/ext2/
# ext4/null — there is no tar.zst/tar.xz/tar.gz).
: "${BASE_TARBALL:=$HOME/.cache/sbuild/${SUITE}-${ARCH}.tar}"

PROFILES=( ${PROFILES:-modern v470 v340} )
SDK_INDEPENDENT=( ${SDK_INDEPENDENT:-xorgproto} )

_profile_to_deb_profile() {
    case "$1" in
        modern) printf '' ;;
        v470)   printf 'pkg.xlibre.legacy470' ;;
        v340)   printf 'pkg.xlibre.legacy340' ;;
        *)      printf '%s' "$1" ;;
    esac
}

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

# ---------------------------------------------------------------------------
# Sidecar naming
# ---------------------------------------------------------------------------
# sbuild's unshare backend globs the cache dir for ANY file matching
#   "<chroot>.tar*"
# and unpacks every match as a tar archive.  So a sidecar named
#   forky-amd64.tar.pkgs.list
# is treated as a tar archive and fails with "failed reading 512 bytes".
#
# Fix: sidecars must not contain ".tar" in the filename.  Strip the .tar
# (and any compression suffix) from the base tarball path; put sidecars
# next to it as "<stem>.pkgs.list".  That does not match "<chroot>.tar*".
#
# Additionally, sbuild treats "<chroot>.extra-pkgs*" as a tar archive too.
# Never use that prefix for sidecars.
#
# Given BASE_TARBALL=/path/to/forky-amd64.tar (or .tar.zst, .tar.xz, …),
# return /path/to/forky-amd64.
_tarball_stem() {
    local tarball="$1"
    local dir; dir=$(dirname "$tarball")
    local base; base=$(basename "$tarball")
    # Strip ".tar" and anything after (covers .tar, .tar.gz, .tar.xz, .tar.zst, …)
    base="${base%%.tar*}"
    printf '%s/%s' "$dir" "$base"
}

# Path of the package-list sidecar (does NOT match sbuild's <chroot>.tar* glob).
_tarball_packages_list_file() { printf '%s.pkgs.list' "$(_tarball_stem "$BASE_TARBALL")"; }

_tarball_packages_check() {
    local file; file=$(_tarball_packages_list_file)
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

# Write a marker file.  Creates parent dirs if needed (some callers pass
# slugs derived from branch/profile/pkg names that may once have contained
# slashes) so that mark always succeeds.
mark()  {
    local p="$RESULTS_DIR/$1"
    mkdir -p "$(dirname "$p")"
    echo "$2" > "$p"
}

count_ok() {
    local prefix=$1 n=0 f
    for f in "$RESULTS_DIR/${prefix}".*; do
        [[ -f "$f" ]] && [[ "$(cat "$f")" == "ok" ]] && n=$((n+1))
    done
    echo "$n"
}

# ---------------------------------------------------------------------------
# LVM helpers
# ---------------------------------------------------------------------------
_lvm_device() {
    if [[ -n "$LVM_DEVICE" ]]; then
        printf '%s' "$LVM_DEVICE"
        return 0
    fi
    if [[ -n "$LVM_VG" && -n "$LVM_LV" ]]; then
        printf '/dev/%s/%s' "$LVM_VG" "$LVM_LV"
        return 0
    fi
    return 1
}

_as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo "$@"
    fi
}

_normalize_chroot_mode() {
    # Allow CHROOT_MODE=lvm as a convenience alias.
    if [[ "$CHROOT_MODE" == "lvm" ]]; then
        USE_LVM=1
        CHROOT_MODE=schroot
        log "CHROOT_MODE=lvm → USE_LVM=1, CHROOT_MODE=schroot"
    fi

    if [[ "$USE_LVM" == "1" ]]; then
        if [[ "$CHROOT_MODE" == "unshare" ]]; then
            CHROOT_MODE=schroot
            log "USE_LVM=1 → CHROOT_MODE=schroot"
        fi

        [[ "$CHROOT_MODE" == "schroot" ]] \
            || die "USE_LVM=1 requires CHROOT_MODE=schroot or CHROOT_MODE=lvm"
    fi
}

# ===========================================================================
# debian-meta override helpers (any-file overrides, base + per-branch)
# ===========================================================================
# Layout:
#   debian-meta/<pkg>/debian/<file>              — base override (any file)
#   debian-meta/<pkg>/branches/<branch>/<file>   — per-branch override (any file)
#
# The <branch> path may contain slashes (e.g. "release/25.0") while the
# workspace tree uses a slugified form ("release-25.0").  _find_branch_override_dir
# matches by slugifying the relative path from `branches/`.
#
# Priority (highest → lowest) for any file:
#   branch override  >  base override  >  tree's own debian/

_find_branch_override_dir() {
    local pkg="$1" bslug="$2"
    local branches_root="$DEBIAN_META/$pkg/branches"
    [[ -d "$branches_root" ]] || return 1

    if [[ -d "$branches_root/$bslug" ]]; then
        printf '%s' "$branches_root/$bslug"
        return 0
    fi

    local dir rel
    while IFS= read -r -d '' dir; do
        rel="${dir#$branches_root/}"
        if [[ "$(slug "$rel")" == "$bslug" ]]; then
            printf '%s' "$dir"
            return 0
        fi
    done < <(find "$branches_root" -mindepth 1 -type d -print0 2>/dev/null)

    return 1
}

_effective_debian_file() {
    local tree="$1" bslug="$2" rel="$3"
    local pkg; pkg=$(basename "$(dirname "$tree")")
    local brdir

    if [[ -n "$bslug" ]] && brdir=$(_find_branch_override_dir "$pkg" "$bslug"); then
        if [[ -f "$brdir/$rel" ]]; then
            printf '%s' "$brdir/$rel"
            return 0
        fi
    fi

    if [[ -f "$DEBIAN_META/$pkg/debian/$rel" ]]; then
        printf '%s' "$DEBIAN_META/$pkg/debian/$rel"
        return 0
    fi

    if [[ -f "$tree/debian/$rel" ]]; then
        printf '%s' "$tree/debian/$rel"
        return 0
    fi
    return 1
}

_apply_debian_meta_overrides() {
    local tree="$1" bslug="$2" dest="$3"
    local pkg; pkg=$(basename "$(dirname "$tree")")
    local base="$DEBIAN_META/$pkg/debian"
    local brdir

    if [[ -d "$base" ]]; then
        cp -rL "$base/." "$dest/" 2>/dev/null || true
    fi

    if [[ -n "$bslug" ]] && brdir=$(_find_branch_override_dir "$pkg" "$bslug"); then
        # Log any series file the branch is overriding — a silently-missed
        # override is painful to debug because the build still "succeeds"
        # with the wrong patch set.
        local sf
        for sf in "$brdir"/patches/series "$brdir"/patches/series.*; do
            [[ -f "$sf" ]] && \
                plog "    branch override: patches/$(basename "$sf") ← ${sf#$DEBIAN_META/}"
        done
        cp -rL "$brdir/." "$dest/" 2>/dev/null || true
    fi
}

# ===========================================================================
# Build-log archival
# ===========================================================================
copy_logs() {
    local tmp_root="$1" build_out="$2" dest_dir="$3"
    mkdir -p "$dest_dir"
    rm -f "$dest_dir"/*.build "$dest_dir"/*.changes "$dest_dir"/source-build.log 2>/dev/null || true
    local f
    if [[ -n "$build_out" && -d "$build_out" ]]; then
        for f in "$build_out"/*.build "$build_out"/*.changes; do
            [[ -f "$f" ]] || continue
            cp -f "$f" "$dest_dir/"
        done
    fi
    if [[ -f "$tmp_root/source-build.log" ]]; then
        cp -f "$tmp_root/source-build.log" "$dest_dir/"
    fi
}

# ===========================================================================
# Extra-deb staging (consumed by sbuild --extra-package)
# ===========================================================================
# sbuild's --extra-package creates a resolver apt_archive (visible as
#   Get: file:/build/reproducible-path/resolver-*/apt_archive ./ Packages
# in the sbuild log) from the listed .deb files, and the resolver sees
# them automatically.  No in-chroot install step is needed (and none is
# possible via --chroot-setup-commands: those run BEFORE the archive is
# populated, so the debs are not yet visible inside the chroot).
#
# The staging directory is kept because run_sbuild() enumerates
# $build_out/.extra-debs/*.deb to build the --extra-package argument list.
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
}

# ===========================================================================
# Per-run sbuild config (auto-generated)
# ===========================================================================
SBUILD_CONFIG_FILE="$RESULTS_DIR/sbuild.conf"

_perl_squote() {
    local s="$1"
    s=$(printf '%s' "$s" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g")
    printf "'%s'" "$s"
}

_generate_sbuild_config() {
    local components_csv keyring_pkg setup_hook
    components_csv=$(echo "$COMPONENTS" | tr ' ' ',')
    keyring_pkg=$(_keyring_package)
    setup_hook=$(_make_setup_hook)

    local -a mm_args=(
        "--mirror=$MIRROR"
        "--components=$components_csv"
        "--include=$keyring_pkg"
    )
    [[ -n "$setup_hook" ]] && mm_args+=("--setup-hook=$setup_hook")
    if [[ -n "$APT_PROXY" ]]; then
        mm_args+=("--aptopt=Acquire::http::Proxy \"${APT_PROXY}\";")
    fi

    local mm_args_perl="" a
    for a in "${mm_args[@]}"; do
        mm_args_perl+="        $(_perl_squote "$a"),"$'\n'
    done

    local tmpdir_perl=""
    if [[ -n "${SBUILD_TMPDIR:-}" ]]; then
        tmpdir_perl="\$unshare_tmpdir_template = $(_perl_squote "${SBUILD_TMPDIR%/}/tmp.sbuild.XXXXXXXXXX");"
    fi

    cat > "$SBUILD_CONFIG_FILE" <<EOF
if (-r "\$ENV{HOME}/.config/sbuild/config.pl") {
    do "\$ENV{HOME}/.config/sbuild/config.pl";
}
\$chroot_mode = "$CHROOT_MODE";
${tmpdir_perl}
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
${mm_args_perl}    ],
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

# Read the version of a package tree, honoring debian-meta overrides.
# $1 = tree path, $2 = optional slugified branch name.
tree_version() {
    local tree="$1" bslug="${2:-}"
    local changelog
    changelog=$(_effective_debian_file "$tree" "$bslug" "changelog" 2>/dev/null) || return 0
    dpkg-parsechangelog -l"$changelog" -S Version 2>/dev/null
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
    if [[ "$USE_LVM" == "1" ]]; then
        command -v schroot >/dev/null \
            || die "missing schroot (required for USE_LVM=1)"
        command -v lvs >/dev/null \
            || die "missing lvs (required for USE_LVM=1)"
    fi
    case "$BASE_TARBALL" in
        *.tar.zst|*.tzst)
            command -v zstd >/dev/null || die "missing zstd (needed to read $BASE_TARBALL)"
            ;;
    esac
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

# A *valid* tarball: non-empty, readable, and lists at least one of the
# expected top-level directories.
#
# IMPORTANT: use `grep -c` (not `grep -q`) in the pipelines below.  `grep -q`
# exits on the first match, which causes SIGPIPE on the writer (`printf`) when
# the listing is large.  Under `set -o pipefail` the pipeline's exit status
# then becomes 141 (nonzero) even though a match was found, making this
# function reject perfectly valid tarballs.  `grep -c` reads all input, so no
# SIGPIPE, and we test the count.
_tarball_valid() {
    local tarball="$1"
    [[ -s "$tarball" ]] || return 1
    local listing
    listing=$(_list_tarball "$tarball")
    [[ -n "$listing" ]] || return 1
    local n
    n=$(printf '%s\n' "$listing" | grep -cE '(^|/)(etc|usr|var)/' || true)
    [[ "${n:-0}" -gt 0 ]]
}

_tarball_has_keyring() {
    local tarball="$1"
    [[ -s "$tarball" ]] || return 1
    local listing
    listing=$(_list_tarball "$tarball")
    [[ -n "$listing" ]] || return 1
    local n
    n=$(printf '%s\n' "$listing" \
        | grep -cE '(^|/)usr/share/keyrings/[^/]*keyring[^/]*\.gpg$|(^|/)etc/apt/trusted\.gpg\.d/[^/]*keyring[^/]*\.gpg$|(^|/)etc/apt/trusted\.gpg$' \
        || true)
    [[ "${n:-0}" -gt 0 ]]
}

# Remove stale plain-text sidecar files that would match sbuild's
# <chroot>.tar* tarball glob:
#   <BASE_TARBALL>.packages       (old-old naming)
#   <BASE_TARBALL>.pkgs.list      (previous naming — triggers the failure!)
# Real tar archives are left alone.
_migrate_old_packages_sidecar() {
    local old
    for old in "${BASE_TARBALL}.packages" "${BASE_TARBALL}.pkgs.list"; do
        [[ -f "$old" ]] || continue
        local n
        n=$(_list_tarball "$old" | grep -c . || true)
        if [[ "${n:-0}" -gt 0 ]]; then
            continue   # real tar archive; leave alone
        fi
        warn "removing stale plain-text sidecar matching sbuild tarball glob: $old"
        warn "  (sbuild treats <chroot>.tar* as a tar archive; sidecars must not contain '.tar')"
        rm -f "$old"
    done
    return 0
}

# Remove stale plain-text .extra-pkgs* sidecars.  sbuild's unshare backend
# treats ANY file matching "<chroot>.extra-pkgs*" as a tar archive to unpack;
# leaving plain text with that prefix around causes "failed reading 512 bytes"
# at session creation.  Real tar archives are left untouched.
_remove_stale_extra_pkgs() {
    local d; d=$(dirname "$BASE_TARBALL")
    local b; b=$(basename "$BASE_TARBALL")
    local f n
    shopt -s nullglob
    for f in "$d/$b.extra-pkgs" "$d/$b.extra-pkgs".*; do
        [[ -f "$f" ]] || continue
        n=$(_list_tarball "$f" | grep -c . || true)
        if [[ "${n:-0}" -gt 0 ]]; then continue; fi
        warn "removing stale plain-text sidecar: $f"
        warn "  (sbuild treats <chroot>.extra-pkgs* as a tar archive — never plain text)"
        rm -f "$f"
    done
    shopt -u nullglob
}

_purge_stale_partial_dirs() {
    local d; d=$(dirname "$BASE_TARBALL")
    [[ -d "$d" ]] || return 0
    find "$d" -maxdepth 1 -type d -name '.partial.*' -exec rm -rf {} + 2>/dev/null || true
}

_chroot_create_unshare() {
    # mmdebstrap on this host only supports --format=tar (uncompressed).
    # Refuse to write into any other extension — writing tar data into a
    # *.tar.zst filename produces a file sbuild cannot read.
    case "$BASE_TARBALL" in
        *.tar) : ;;
        *)
            die "BASE_TARBALL must end in .tar — this mmdebstrap only supports
    --format=tar (uncompressed); it does not accept tar.zst/tar.xz/etc.
      got:      $BASE_TARBALL
      fix:      BASE_TARBALL=\$HOME/.cache/sbuild/\${SUITE}-\${ARCH}.tar
      or:       install a newer mmdebstrap that supports compressed formats,
                or produce the tarball externally and point BASE_TARBALL at it."
            ;;
    esac

    local components_csv keyring_pkg setup_hook
    components_csv=$(echo "$COMPONENTS" | tr ' ' ',')
    keyring_pkg=$(_keyring_package)
    setup_hook=$(_make_setup_hook)

    mkdir -p "$(dirname "$BASE_TARBALL")"
    _purge_stale_partial_dirs
    rm -f "$BASE_TARBALL" "${BASE_TARBALL}.packages" \
          "${BASE_TARBALL}.extra-pkgs" "${BASE_TARBALL}.extra-pkgs.list" \
          "${BASE_TARBALL}.pkgs.list"

    # Build into a temp dir (atomic mv on success) so a killed run cannot
    # leave a half-written file at $BASE_TARBALL.
    local tmpoutdir
    tmpoutdir=$(mktemp -d "$(dirname "$BASE_TARBALL")/.partial.XXXXXX")
    register_tmpdir "$tmpoutdir"
    local partial="$tmpoutdir/$(basename "$BASE_TARBALL")"

    local -a include_list=("$keyring_pkg")
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && include_list+=("$pkg")
    done < <(_chroot_extra_packages)

    log "creating base tarball (mmdebstrap): $BASE_TARBALL"
    log "  staging file:              $partial"
    log "  format:                    tar (uncompressed)"
    log "  OS_FAMILY=$OS_FAMILY SUITE=$SUITE MIRROR=$MIRROR"
    log "  KEYRING=$KEYRING COMPONENTS='$COMPONENTS' KEYRING_PKG=$keyring_pkg"
    log "  include packages:          ${include_list[*]}"

    local -a args=(
        --variant=buildd
        --arch="$ARCH"
        --format=tar
        --components="$components_csv"
        --skip=output/mknod
    )
    local inc
    for inc in "${include_list[@]}"; do
        args+=(--include="$inc")
    done
    [[ -f "$KEYRING" ]]    && args+=(--keyring="$KEYRING")
    [[ -n "$setup_hook" ]] && args+=(--setup-hook="$setup_hook")

    local customize_cmds="" sc
    sc=$(_sources_setup_cmds '$1')
    [[ -n "$sc" ]] && customize_cmds+="$sc"$'\n'
    if [[ -n "$APT_PROXY" ]]; then
        local pc
        pc=$(_apt_proxy_setup_cmd '$1')
        [[ -n "$pc" ]] && customize_cmds+="$pc"$'\n'
    fi
    if [[ -n "$customize_cmds" ]]; then
        args+=(--customize-hook="$customize_cmds")
    fi

    args+=( "$SUITE" "$partial" "$MIRROR" )

    (
        for fd in {3..20}; do
            eval "exec $fd>&-"
        done
        mmdebstrap "${args[@]}"
    ) || die "mmdebstrap failed"

    if ! _tarball_valid "$partial"; then
        local sz; sz=$(stat -c %s "$partial" 2>/dev/null || echo 0)
        die "mmdebstrap produced invalid/empty tarball ($sz bytes): $partial"
    fi

    mv -f "$partial" "$BASE_TARBALL"
    rm -rf "$tmpoutdir"

    { printf '%s\n' "${include_list[@]}"; } | sort -u > "$(_tarball_packages_list_file)"

    if ! _tarball_has_keyring "$BASE_TARBALL"; then
        warn "tarball is valid but contains no apt keyring"
        warn "  inspect with: tar -tf '$BASE_TARBALL' | grep -i keyring"
    fi
    log "base tarball created: $BASE_TARBALL ($(du -h "$BASE_TARBALL" | cut -f1))"
}

_chroot_create_schroot() {
    local stale=( /etc/schroot/chroot.d/*"${SUITE}-${ARCH}-sbuild"* )
    if (( ${#stale[@]} )) && [[ -e "${stale[0]}" ]]; then
        log "removing stale schroot configs: ${stale[*]}"
        sudo rm -f "${stale[@]}"
    fi
    sudo rm -f "$BASE_TARBALL" "${BASE_TARBALL}.packages" \
              "${BASE_TARBALL}.extra-pkgs" "${BASE_TARBALL}.extra-pkgs.list" \
              "${BASE_TARBALL}.pkgs.list"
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

    { printf '%s\n' "${include_list[@]}"; } | sort -u > "$(_tarball_packages_list_file)"
}

# Create/install an LVM-snapshot schroot config.  The base LV must already
# contain a prepared sbuild chroot (created separately, e.g. with
# debootstrap); this function only wires it up to sbuild via schroot.
setup_lvm_chroot() {
    local dev
    dev=$(_lvm_device) \
        || die "USE_LVM=1 requires LVM_DEVICE or both LVM_VG and LVM_LV"

    [[ -b "$dev" ]] || die "LVM device not found: $dev"

    if ! lvs --noheadings -o lv_name "$dev" >/dev/null 2>&1; then
        die "not an LVM logical volume: $dev"
    fi

    command -v schroot >/dev/null \
        || die "missing schroot (required for USE_LVM=1)"
    [[ -n "$LVM_CHROOT_NAME" ]] \
        || die "LVM_CHROOT_NAME must not be empty"

    local conf_dir="/etc/schroot/chroot.d"
    local conf="$conf_dir/${LVM_CHROOT_NAME}.conf"
    local tmp_conf
    tmp_conf=$(mktemp "${TMPDIR:-/tmp}/schroot-lvm.XXXXXX")

    local alias_line=""
    [[ -n "$LVM_CHROOT_ALIASES" ]] \
        && alias_line="aliases=$LVM_CHROOT_ALIASES"

    cat > "$tmp_conf" <<EOF
[$LVM_CHROOT_NAME]
description=sbuild LVM snapshot chroot ($SUITE/$ARCH)
type=lvm-snapshot
device=$dev
location=$LVM_LOCATION
groups=sbuild
root-groups=root,sbuild
source-groups=sbuild
source-root-groups=root,sbuild
mount-options=-o noatime
lvm-snapshot-options=$LVM_SNAPSHOT_OPTIONS
$alias_line
run-setup-scripts=true
run-exec-scripts=true
EOF

    if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: would install $conf:"
        cat "$tmp_conf"
        rm -f "$tmp_conf"
        return 0
    fi

    _as_root mkdir -p "$conf_dir"
    _as_root install -m 0644 "$tmp_conf" "$conf" \
        || die "failed to install $conf"
    rm -f "$tmp_conf"

    log "configured LVM snapshot schroot: $conf"
    log "  device=$dev location=$LVM_LOCATION"
    log "  lvm-snapshot-options='$LVM_SNAPSHOT_OPTIONS'"

    if ! schroot -l 2>/dev/null | grep -qx "chroot:$LVM_CHROOT_NAME"; then
        warn "schroot does not list '$LVM_CHROOT_NAME' yet; check $conf"
    fi
}

setup_chroot() {
    if [[ "$USE_LVM" == "1" ]]; then
        setup_lvm_chroot
        return
    fi

    if [[ "$CHROOT_MODE" != "unshare" ]]; then
        log "chroot mode: $CHROOT_MODE (assuming chroot '$SUITE' exists)"; return
    fi

    # Clean up old-sidecar names that match sbuild's <chroot>.tar* glob,
    # plus stray .extra-pkgs* plain-text files.
    _migrate_old_packages_sidecar
    _remove_stale_extra_pkgs

    if [[ "$REBUILD_CHROOT" == "1" ]]; then
        log "REBUILD_CHROOT=1 → rebuilding base tarball"
        _chroot_create_unshare; return
    fi

    if [[ -f "$BASE_TARBALL" ]]; then
        if ! _tarball_valid "$BASE_TARBALL"; then
            local sz; sz=$(stat -c %s "$BASE_TARBALL" 2>/dev/null || echo 0)
            warn "base tarball is corrupt/invalid ($sz bytes): $BASE_TARBALL"
            case "$BASE_TARBALL" in
                *.tar)
                    warn "  a previous run was probably interrupted"
                    ;;
                *)
                    warn "  NOTE: mmdebstrap on this host only produces --format=tar."
                    warn "  A *.tar.zst name from an earlier run is uncompressed tar"
                    warn "  misnamed as zstd (that is why tar --zstd -tf cannot read it)."
                    ;;
            esac
            warn "  removing and rebuilding"
            rm -f "$BASE_TARBALL" "${BASE_TARBALL}.packages" \
                  "${BASE_TARBALL}.extra-pkgs" "${BASE_TARBALL}.extra-pkgs.list" \
                  "${BASE_TARBALL}.pkgs.list"
            if [[ "$DRY_RUN" == "1" ]]; then
                warn "  DRY_RUN: skipping rebuild"
                return
            fi
            _chroot_create_unshare
            return
        fi
        local age_days
        age_days=$(( ( $(date +%s) - $(stat -c %Y "$BASE_TARBALL") ) / 86400 ))
        log "base tarball OK: $BASE_TARBALL (age ${age_days}d)"
        log "  configured extra packages: $( _chroot_extra_packages | tr '\n' ' ')"
        _tarball_packages_check
        if ! _tarball_has_keyring "$BASE_TARBALL"; then
            warn "existing tarball is valid but has no apt keyring — 'apt-get update' will fail"
            warn "  set REBUILD_CHROOT=1 to recreate it"
            warn "  inspect with: tar -tf '$BASE_TARBALL' | grep -i keyring"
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
# Branch patches/series override support
#
# Layout (highest → lowest precedence, applied during prepare_source):
#   debian-meta/<pkg>/branches/<branch>/patches/series        ← branch
#   debian-meta/<pkg>/debian/patches/series                   ← base override
#   <tree>/debian/patches/series                              ← tree
#
# The same rules apply to series.v340, series.v470, etc.  Whichever file
# debian/rules ends up selecting via QUILT_SERIES (or the default "series"),
# the branch can override it independently.
#
# Detection + verification happen here; the actual copy is still done by
# _apply_debian_meta_overrides (unchanged, already generic).
# ===========================================================================

# Resolve the effective series file for a given tree/branch, honoring the
# same precedence as _effective_debian_file.
# $1 = tree, $2 = bslug, $3 = series basename (e.g. "series" or "series.v340")
_effective_series_file() {
    local tree="$1" bslug="$2" series_name="${3:-series}"
    local pkg; pkg=$(basename "$(dirname "$tree")")
    local brdir

    if [[ -n "$bslug" ]] && brdir=$(_find_branch_override_dir "$pkg" "$bslug"); then
        [[ -f "$brdir/patches/$series_name" ]] \
            && { printf '%s' "$brdir/patches/$series_name"; return 0; }
    fi
    [[ -f "$DEBIAN_META/$pkg/debian/patches/$series_name" ]] \
        && { printf '%s' "$DEBIAN_META/$pkg/debian/patches/$series_name"; return 0; }
    [[ -f "$tree/debian/patches/$series_name" ]] \
        && { printf '%s' "$tree/debian/patches/$series_name"; return 0; }
    return 1
}

# Verify that every patch referenced in a series file exists in the final
# debian/patches dir.  Emits warnings (not errors) so build continues and
# quilt produces the real diagnostic.
# $1 = series file path, $2 = patches dir (e.g. $workdir/debian/patches)
_verify_series_patches() {
    local series_file="$1" patches_dir="$2"
    [[ -f "$series_file" && -d "$patches_dir" ]] || return 0

    local missing=0 line patch
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        patch="${line%% *}"     # first token, ignores quilt options
        if [[ ! -f "$patches_dir/$patch" ]]; then
            warn "    series ($series_file) references missing patch: $patch"
            missing=$((missing + 1))
        fi
    done < "$series_file"

    if (( missing > 0 )); then
        warn "    patches dir: $patches_dir"
        warn "    available:   $(ls "$patches_dir" 2>/dev/null | tr '\n' ' ')"
    fi
    return 0
}

# Detect the QUILT_SERIES basename selected by debian/rules for a build
# profile.  Mirrors the rule in the rules file ("legacy340 → series.v340"),
# so verification checks the right file.  Returns the series basename
# ("series" by default, or "series.<suffix>" if the rules file would set
# QUILT_SERIES accordingly).  Empty output = cannot determine; caller
# should then check both.
# $1 = rules file path, $2 = PKG_SUFFIX (e.g. "legacy340" or "")
_rules_quilt_series_name() {
    local rules="$1" suffix="${2:-}"
    [[ -f "$rules" ]] || { printf ''; return 0; }

    # Prefer an explicit grep over sourcing: rules files use GNU make syntax.
    # Match  "QUILT_SERIES = <name>"  conditioned on PKG_SUFFIX=<suffix>.
    if [[ -n "$suffix" ]]; then
        local hit
        hit=$(awk -v suf="$suffix" '
            /^ifeq[[:space:]]*\([$][(]PKG_SUFFIX[)]/ { in_block=1; line=$0; next }
            in_block && /endif/ { in_block=0; next }
            in_block && line ~ "\\(" suf "\\)" && match($0, /QUILT_SERIES[[:space:]]*[:+]?=[[:space:]]*[^[:space:]]+/) {
                n=split($0, p, "="); gsub(/^[[:space:]]+|[[:space:]]+$/, "", p[2]); print p[2]; exit
            }
        ' "$rules")
        [[ -n "$hit" ]] && { printf '%s' "$hit"; return 0; }
    fi
    printf 'series'
}


# ===========================================================================
# Source preparation
# ===========================================================================
# Stage the source tree into a working directory, applying debian-meta
# overrides (base + branch) on top of the tree's own debian/ dir.
#
# $1 = tree path (workspace/<pkg>/<bslug or HEAD>)
# $2 = staging dir
# $3 = optional slugified branch name (for SDK builds AND dependent builds)
prepare_source() {
    local tree="$1" outdir="$2" branch_slug="${3:-}"
    [[ -d "$tree" ]] || { warn "no tree: $tree"; return 1; }
    mkdir -p "$outdir"
    local build_log="$outdir/source-build.log"
    : > "$build_log"

    local changelog
    changelog=$(_effective_debian_file "$tree" "$branch_slug" "changelog") \
        || { echo "no changelog found for $tree" >>"$build_log"; \
             warn "no changelog for $tree"; return 1; }

    local version source
    version=$(dpkg-parsechangelog -l"$changelog" -S Version 2>/dev/null)
    source=$(dpkg-parsechangelog -l"$changelog" -S Source  2>/dev/null)
    [[ -n "$version" && -n "$source" ]] \
        || { echo "cannot parse $changelog" >>"$build_log"; \
             warn "cannot parse $changelog"; return 1; }

    local format="" format_src
    if format_src=$(_effective_debian_file "$tree" "$branch_slug" "source/format"); then
        format=$(cat "$format_src")
    fi
    format="${format:-3.0 (quilt)}"

    local ver_no_epoch="${version#*:}"
    local upstream_version="$ver_no_epoch"
    [[ "$format" == *quilt* ]] && upstream_version="${ver_no_epoch%-*}"

    plog "    source: $tree — $source $version [$format] (changelog: ${changelog#$SCRIPT_DIR/})"

    local workdir="$outdir/${source}-${upstream_version}"
    rm -rf "$workdir"; mkdir -p "$workdir"
    ( cd "$tree" && tar -cf - --exclude=.git --exclude=./debian . ) \
        | ( cd "$workdir" && tar -xf - ) \
        || { echo "failed to stage upstream from $tree" >>"$build_log"; \
             warn "failed to stage upstream from $tree"; return 1; }

    if [[ "$format" == *quilt* ]]; then
        local orig="$outdir/${source}_${upstream_version}.orig.tar.xz"
        plog "    creating orig tarball: $(basename "$orig")"
        if ! tar -cJf "$orig" -C "$outdir" "$(basename "$workdir")" >>"$build_log" 2>&1; then
            warn "failed to create orig tarball for $source"
            sed 's/^/      /' "$build_log" >&2
            return 1
        fi
    fi

    # Stage debian/: tree's own debian/ first, then apply overrides
    # (base + branch), overwriting any same-named files.
    mkdir -p "$workdir/debian"
    if [[ -d "$tree/debian" ]]; then
        if ! cp -rL "$tree/debian/." "$workdir/debian/" >>"$build_log" 2>&1; then
            warn "failed to copy tree's debian/ into staging"
            sed 's/^/      /' "$build_log" >&2
            return 1
        fi
    fi
    _apply_debian_meta_overrides "$tree" "$branch_slug" "$workdir/debian"

    local _series_file
    shopt -s nullglob
    for _series_file in "$workdir/debian/patches"/series "$workdir/debian/patches"/series.*; do
        [[ -f "$_series_file" ]] || continue
        _verify_series_patches "$_series_file" "$workdir/debian/patches"
    done
    shopt -u nullglob

    if ! ( cd "$workdir" && dpkg-buildpackage -S -us -uc -d -nc >>"$build_log" 2>&1 ); then
        warn "source build failed: $tree"
        sed 's/^/      /' "$build_log" >&2
        return 1
    fi

    local dsc
    dsc=$(ls "$outdir"/*.dsc 2>/dev/null | head -n1)
    [[ -n "$dsc" ]] || { echo "no .dsc produced" >>"$build_log"; \
                         warn "no .dsc produced from $tree"; return 1; }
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
    )

    # Sources + proxy go in as chroot-setup-commands: they write files
    # under /etc/apt/ that must exist before the resolver runs.
    local src_cmds
    src_cmds=$(_sources_setup_cmds '')
    [[ -n "$src_cmds" ]] && args+=(--chroot-setup-commands="$src_cmds")

    if [[ -n "$APT_PROXY" || -f "$BASE_TARBALL" ]]; then
        args+=(--chroot-setup-commands="$(_apt_proxy_setup_cmd '')")
    fi

    # Extra debs: sbuild's --extra-package creates a resolver apt_archive
    # (visible as Get: file:/build/reproducible-path/resolver-*/apt_archive)
    # and the resolver sees the packages automatically.  No chroot-setup
    # command is emitted for them: those commands run BEFORE the archive
    # is populated, so the debs are not yet visible inside the chroot.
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

    TMPDIR="${SBUILD_TMPDIR:-${TMPDIR:-/tmp}}" \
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
    local log_dest="$LOGS_DIR/_bootstrap/$pkg"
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
        || { copy_logs "$tmp" "" "$log_dest"; warn "$pkg: source build failed"; return 0; }

    mkdir -p "$tmp/out"

    local -a sargs=()
    local combined
    combined=$(_combine_profiles "$profiles" "nocheck")
    [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

    local sbuild_failed=0
    if ! run_sbuild "$dsc" "$tmp/out" "${sargs[@]}"; then
        sbuild_failed=1
    fi
    copy_logs "$tmp" "$tmp/out" "$log_dest"

    if [[ "$sbuild_failed" == "1" ]]; then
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
    version=$(tree_version "$tree" "$bslug")
    commit=$(tree_commit "$tree")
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
    dsc=$(prepare_source "$tree" "$tmp" "$bslug") \
        || { copy_logs "$tmp" "" "$LOGS_DIR/$bslug/_source/$SDK_PKG"; \
             warn "$SDK_PKG @ $branch: source failed"; mark "sdk.$bslug" fail; return 0; }

    local failed=0 p
    for p in "${PROFILES[@]}"; do
        local log_dest="$LOGS_DIR/$bslug/$p/$SDK_PKG"
        local deb_profile; deb_profile=$(_profile_to_deb_profile "$p")
        local combined
        combined=$(_combine_profiles "$pkg_profiles" "$deb_profile" "nocheck")

        local bdir="$tmp/out-$p"
        mkdir -p "$bdir"
        stage_extra_debs "$bdir" "$BOOTSTRAP_REPO"

        local -a sargs=()
        [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

        log "    $SDK_PKG @ $branch [$p] profiles='$combined'"
        local sbuild_failed=0
        if ! run_sbuild "$dsc" "$bdir" "${sargs[@]}"; then
            sbuild_failed=1
        fi
        copy_logs "$tmp" "$bdir" "$log_dest"

        if [[ "$sbuild_failed" == "1" ]]; then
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

    # NOTE: pass $bslug so branch debian-meta overrides are honored when
    # reading the dependent's effective version.  Without this, a
    # branch-specific changelog/control override would never be observed
    # here and the state comparison would always mismatch or match wrongly.
    local v c sv sc profiles
    v=$(tree_version "$tree" "$bslug"); c=$(tree_commit "$tree")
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
    local log_dest="$LOGS_DIR/$bslug/$profile/$pkg"
    local sdks; sdks=$(sdk_state_path "$bslug")
    local tag; tag=$(slug "$bslug/$profile/$pkg")

    # NOTE: pass $bslug to tree_version / prepare_source.  The dependent's
    # debian-meta/<pkg>/branches/<bslug>/ overrides (e.g. a relaxed Build-
    # Depends constraint for that branch) are applied during source prep;
    # without $bslug those overrides would be silently ignored.
    local version commit profiles sv sc
    version=$(tree_version "$tree" "$bslug"); commit=$(tree_commit "$tree")
    profiles=$(pkg_build_profiles "$pkg")
    sv=$(state_get "$sdks" version); sc=$(state_get "$sdks" commit)

    local deb_profile; deb_profile=$(_profile_to_deb_profile "$profile")
    local combined
    combined=$(_combine_profiles "$profiles" "$deb_profile" "nocheck")

    log "    BUILD: $pkg → $bslug/$profile profiles='$combined'"
    log "      dep ver: $version ($commit)"
    log "      sdk ver: $sv ($sc)"
    log "      sdk repo: $dest"

    local tmp; tmp=$(mktemp -d); register_tmpdir "$tmp"
    local dsc
    dsc=$(prepare_source "$tree" "$tmp" "$bslug") \
        || { copy_logs "$tmp" "" "$log_dest"; \
             warn "$pkg @ $bslug/$profile: source failed"; mark "pkg.$tag" fail; return 0; }

    mkdir -p "$tmp/out"
    stage_extra_debs "$tmp/out" "$dest"
    local nd; nd=$(ls "$tmp/out/.extra-debs"/*.deb 2>/dev/null | wc -l)
    plog "    staged $nd deb(s) from $bslug/$profile for --extra-package"

    local -a sargs=()
    [[ -n "$combined" ]] && sargs+=(--profiles="$combined")

    local sbuild_failed=0
    if ! run_sbuild "$dsc" "$tmp/out" "${sargs[@]}"; then
        sbuild_failed=1
    fi
    copy_logs "$tmp" "$tmp/out" "$log_dest"

    if [[ "$sbuild_failed" == "1" ]]; then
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
    mkdir -p "$OUT" "$BOOTSTRAP_REPO" "$LOGS_DIR"

    _normalize_chroot_mode
    check_tools

    if _detect_apt_cache; then
        log "apt cache:                 enabled (proxy $APT_PROXY)"
    else
        log "apt cache:                 disabled"
    fi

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
    log "Backports:                 $BACKPORTS (suite=${SUITE}-backports)"
    log "Extra sources dir:         $EXTRA_SOURCES_DIR ($( _extra_source_files | wc -l ) file(s))"
    log "Apt cache proxy:           ${APT_PROXY:-<disabled>}"
    log "sbuild temp directory:     ${SBUILD_TMPDIR:-<TMPDIR/default>}"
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

    if [[ "$USE_LVM" == "1" ]]; then
        local lvm_dev
        lvm_dev=$(_lvm_device || true)
        log "LVM snapshot chroot:       $LVM_CHROOT_NAME"
        log "  device:                  ${lvm_dev:-<unset>}"
        log "  snapshot options:        $LVM_SNAPSHOT_OPTIONS"
        log "  location:                $LVM_LOCATION"
        log "  aliases:                 ${LVM_CHROOT_ALIASES:-<none>}"
    fi

    log "Output:                    $OUT"
    log "Logs:                      $LOGS_DIR"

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
    log "  Logs under:               $LOGS_DIR"
    log "=================================================="
}

main "$@"

