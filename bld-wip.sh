#!/bin/bash
#
# 03-build-all.sh — sbuild-based parallel orchestrator (refactored, LVM v7)
#
# Environment variables of interest (in addition to the original set):
#   SBUILD_TMPDIR          Directory for sbuild/mmdebstrap/piuparts/autopkgtest
#                          temporary files.  Unset → TMPDIR/default.
#   USE_LVM=1              Use the LVM-snapshot backend via schroot instead of
#                          the unshare tarball backend.
#   LVM_VG=<vg>            LVM volume group name (required with USE_LVM=1).
#                          MUST NOT be the VG hosting the host's root filesystem
#                          — see the safety note below.
#   LVM_LV_SIZE_GB=<n>     Base filesystem size in GB (default 6).
#
# LVM backend (USE_LVM=1) — auto-managed:
#
#   The tool automatically, on first run, and idempotently on subsequent runs:
#
#     - creates the base LV      <VG>/sbuild-<SUITE>-<ARCH>-base
#     - creates an ext4 fs on it (only if none exists)
#     - populates the chroot     (mmdebstrap --format=directory, marker-guarded)
#     - writes the schroot config (per-run, mangled name)
#
#   The base LV and its filesystem are *persistent* (reused across runs).  Only
#   the schroot config is per-run: its name is mangled like `mktemp` does
#   (e.g. sbuild-bookworm-amd64-a1b2c3d4e5f6) so that concurrent orchestrator
#   invocations never collide.  Each `sbuild` invocation is passed
#   `--chroot=<mangled-name>`; schroot's lvm-snapshot backend then creates one
#   snapshot LV per session (unique name, removed on session end) — this is
#   what makes JOBS-parallel builds work.
#
#   Privileges: LVM administration (vgs, lvs, lvcreate, lvchange, mkfs.ext4,
#   mount/umount, install of the schroot config) requires root.  The invoking
#   user must have sudo privileges for these; the script invokes them via
#   `sudo` and pre-authenticates once at the start of setup so the password
#   is not prompted repeatedly.  `schroot` itself is setuid-root, so the
#   per-session snapshot creation done by sbuild does NOT need sudo; the
#   user must however be in the group permitted by the schroot config
#   (`groups=sbuild`), AND sbuild itself requires the invoking user to be an
#   effective member of the `sbuild` group.  Both conditions are verified
#   before any build is attempted.
#
#   SAFETY: LVM_VG must NOT be the VG that hosts the host's root filesystem.
#   Snapshotting inside the root VG competes with the live root filesystem
#   for free extents, and running out of space in that VG breaks the host.
#   The script refuses to proceed if it detects that LVM_VG == root VG.
#
#   Base LV creation, filesystem creation, and chroot population are serialized
#   between concurrent orchestrators via flock on
#   /tmp/sbuild-lvm-populate-<vg>-<suite>-<arch>.lock.
#
#   Populate is marker-guarded (<mountpoint>/.sbuild-chroot-ready) so that
#   concurrent runs never race on mmdebstrap.
#
#   PARALLEL-SESSION RACE WORKAROUND (schroot backend):
#
#   schroot's 10mount setup script creates /run/schroot/mount/<session-id>
#   on session start and rmdir's it on session end, with no serialization
#   between the two.  Under JOBS>1 a session-end teardown can race with a
#   concurrent session-start setup:
#
#       E: 10mount: mount: /run/schroot/mount/<session-id>:
#                      mount point does not exist
#
#   (Debian #1094739, #489116, #593516, #749897.)
#
#   The script installs a `schroot` wrapper that takes a flock around
#   session begin (shared) and session end (exclusive).  Long-running
#   --run-session commands are NOT locked, so JOBS>1 keeps real parallelism.
#
#   FAILED-BUILD ARTIFACT PRESERVATION (LVM backend only):
#
#   On build failure, sbuild is asked to keep the schroot session alive
#   (`--purge-session=successful`).  After sbuild exits non-zero, the script:
#
#     - finds the still-alive session(s) for our mangled chroot,
#     - copies /build/ (the extracted source + compile outputs inside the
#       chroot) to <build_out>/.failed-build/build/,
#     - ends the session (releasing the snapshot LV).
#
#   copy_logs() then carries .failed-build/ into the per-package log dir,
#   so the failed tree ends up at
#       out/logs/<bslug>/<profile>/<pkg>/.failed-build/build/
#   (or out/logs/_bootstrap/<pkg>/.failed-build/build/ for SDK-independent).
#
#   On success, the session is purged by sbuild normally — no leakage.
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

# LVM runtime state (populated by setup_lvm_chroot when USE_LVM=1)
_LVM_BASE_LV_NAME=""
_LVM_CHROOT_NAME=""
_LVM_CHROOT_CONFIG=""

register_tmpdir() {
    local d="$1"
    TMP_DIRS+=("$d")
    printf '%s\n' "$d" >> "$TMP_DIRS_FILE"
}

_lvm_cleanup() {
    if [[ -n "${_LVM_CHROOT_CONFIG:-}" && -f "$_LVM_CHROOT_CONFIG" ]]; then
        sudo -n rm -f "$_LVM_CHROOT_CONFIG" 2>/dev/null \
            || rm -f "$_LVM_CHROOT_CONFIG" 2>/dev/null \
            || true
    fi
}

cleanup() {
    [[ "${BASHPID:-$$}" == "${ORIG_BASHPID}" ]] || return 0
    _lvm_cleanup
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
# LVM snapshot chroot backend (opt-in via USE_LVM=1)
# ---------------------------------------------------------------------------
USE_LVM="${USE_LVM:-0}"
LVM_VG="${LVM_VG:-}"
LVM_LV_SIZE_GB="${LVM_LV_SIZE_GB:-6}"

_LVM_SNAPSHOT_SIZE_GB=2

_lvm_base_lv_name()    { printf 'sbuild-%s-%s-base' "$SUITE" "$ARCH"; }
_lvm_chroot_prefix()   { printf 'sbuild-%s-%s' "$SUITE" "$ARCH"; }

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
_tarball_stem() {
    local tarball="$1"
    local dir; dir=$(dirname "$tarball")
    local base; base=$(basename "$tarball")
    base="${base%%.tar*}"
    printf '%s/%s' "$dir" "$base"
}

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
# Privileged-helper (sudo wrapper)
# ---------------------------------------------------------------------------
_as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo "$@"
    fi
}

# ---------------------------------------------------------------------------
# Chroot mode normalization
# ---------------------------------------------------------------------------
_normalize_chroot_mode() {
    if [[ "$USE_LVM" == "1" ]]; then
        if [[ "$CHROOT_MODE" != "schroot" ]]; then
            CHROOT_MODE=schroot
            log "USE_LVM=1 → CHROOT_MODE=schroot"
        fi
    fi
}

# ===========================================================================
# schroot session serializer (parallel-session race workaround)
# ===========================================================================
# See header: "PARALLEL-SESSION RACE WORKAROUND".
#
# Creates $RESULTS_DIR/bin/schroot, a wrapper around the real schroot binary
# that takes an flock:
#   - session end   (-e / --end-session)   : exclusive
#   - session begin (-b / --begin-session) : shared
#   - session run   (-r / --run-session)   : no lock (preserves parallelism)
# and prepends $RESULTS_DIR/bin to PATH.  sbuild resolves `schroot` via PATH,
# so every schroot call it makes (begin / run / end) goes through the wrapper.

_setup_schroot_serializer() {
    [[ "$CHROOT_MODE" == "schroot" ]] || return 0

    local real_schroot
    real_schroot=$(command -v schroot) || {
        warn "schroot not found in PATH; cannot install serializer wrapper"
        return 0
    }

    # Avoid re-wrapping if we have already done it.
    if [[ "$real_schroot" == "$RESULTS_DIR/bin/schroot" ]]; then
        return 0
    fi

    if ! command -v flock >/dev/null 2>&1; then
        warn "flock not found; schroot session-teardown race may still occur"
        return 0
    fi

    local wrapdir="$RESULTS_DIR/bin"
    mkdir -p "$wrapdir"

    local wrapper="$wrapdir/schroot"
    cat > "$wrapper" <<'WRAPPER_EOF'
#!/bin/bash
# schroot-serialize — schroot wrapper that serializes session teardown
# against concurrent session creation.
#
# Background:
#   schroot's 10mount setup script creates /run/schroot/mount/<session-id>
#   on session start and rmdir's it on session end.  Under parallel builds,
#   a session-end rmdir can race with a concurrent session-start
#   mkdir/mount, producing:
#
#       E: 10mount: mount: /run/schroot/mount/<session-id>:
#                      mount point does not exist
#
#   See Debian bugs #1094739, #489116, #593516, #749897.
#
# Lock protocol:
#   - session end   (-e / --end-session)   : exclusive lock
#   - session begin (-b / --begin-session) : shared lock
#   - session run   (-r / --run-session)   : no lock (long-running; does not
#                                            touch mount points)
#   - everything else                      : no lock

set -euo pipefail

REAL_SCHROOT="${SBUILD_REAL_SCHROOT:?SBUILD_REAL_SCHROOT not set by 03-build-all.sh}"
LOCKFILE="${TMPDIR:-/tmp}/sbuild-schroot-serialize-${UID}.lock"

is_end=0
is_begin=0
for arg in "$@"; do
    [[ "$arg" == "--" ]] && break
    case "$arg" in
        -e|--end-session)   is_end=1 ;;
        -b|--begin-session) is_begin=1 ;;
    esac
done

exec 200>"$LOCKFILE"
if [[ "$is_end" == "1" ]]; then
    flock -x 200
elif [[ "$is_begin" == "1" ]]; then
    flock -s 200
fi

exec "$REAL_SCHROOT" "$@"
WRAPPER_EOF

    chmod +x "$wrapper"

    export SBUILD_REAL_SCHROOT="$real_schroot"
    export PATH="$wrapdir:$PATH"

    log "schroot serializer installed: $wrapper (real: $real_schroot)"
}

# ===========================================================================
# Pre-flight checks
# ===========================================================================

_check_sbuild_group() {
    [[ "$CHROOT_MODE" == "schroot" ]] || return 0

    local user; user=$(id -un)

    if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx 'sbuild'; then
        return 0
    fi

    if getent group sbuild 2>/dev/null | cut -d: -f4 | tr ',' '\n' | grep -qx "$user"; then
        die "user '$user' is listed in /etc/group for 'sbuild', but the group
    is not effective in this shell.

    This happens after 'sbuild-adduser' / 'usermod -aG' — the change to
    /etc/group is visible to *new* logins, but the current shell's group
    vector is stale.  Activate it with:

        newgrp sbuild

    and re-run this script.  (Logging out and back in also works.)"
    else
        die "user '$user' is not a member of the 'sbuild' group, which is
    required for schroot-based builds (CHROOT_MODE=schroot, USE_LVM=1).

    Fix with:

        sudo sbuild-adduser $user

    then activate the new group in the current shell with:

        newgrp sbuild

    (or log out and back in) and re-run this script."
    fi
}

_root_vg_name() {
    local root_src
    root_src=$(findmnt -no SOURCE / 2>/dev/null || true)
    [[ -n "$root_src" && -b "$root_src" ]] || return 1
    _as_root lvs --noheadings -o vg_name "$root_src" 2>/dev/null \
        | tr -d ' \t' || true
}

_check_lvm_vg_safe() {
    local vg="$1"
    local root_vg
    root_vg=$(_root_vg_name || true)
    [[ -n "$root_vg" ]] || return 0

    if [[ "$root_vg" == "$vg" ]]; then
        die "refusing to use LVM_VG='$vg' — this is the volume group that
    hosts the host's root filesystem.

    Using the root VG for build storage is dangerous: each sbuild session
    creates a snapshot LV inside the VG; snapshot allocation competes with
    the live root filesystem for free extents.  Filling the VG breaks the
    host (no space for root write-amplification, journal, /var, …).

    Use a dedicated VG for build storage instead.  To create one:

        sudo pvcreate /dev/sdX
        sudo vgcreate build /dev/sdX

    or point LVM_VG at an existing non-root VG.

    Current setup:
      LVM_VG:           $vg
      root filesystem:  $(findmnt -no SOURCE / 2>/dev/null)
      root VG:          $root_vg"
    fi
}

# ===========================================================================
# debian-meta override helpers (any-file overrides, base + per-branch)
# ===========================================================================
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
    rm -rf "$dest_dir/.failed-build" 2>/dev/null || true
    local f
    if [[ -n "$build_out" && -d "$build_out" ]]; then
        for f in "$build_out"/*.build "$build_out"/*.changes; do
            [[ -f "$f" ]] || continue
            cp -f "$f" "$dest_dir/"
        done
        if [[ -d "$build_out/.failed-build" ]]; then
            cp -r "$build_out/.failed-build" "$dest_dir/.failed-build"
        fi
    fi
    if [[ -f "$tmp_root/source-build.log" ]]; then
        cp -f "$tmp_root/source-build.log" "$dest_dir/"
    fi
}

# ===========================================================================
# Extra-deb staging
# ===========================================================================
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
# Tool check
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
        for t in schroot lvs vgs lvcreate mkfs.ext4 blkid findmnt; do
            command -v "$t" >/dev/null \
                || die "missing tool: $t (required for USE_LVM=1)"
        done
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

_migrate_old_packages_sidecar() {
    local old
    for old in "${BASE_TARBALL}.packages" "${BASE_TARBALL}.pkgs.list"; do
        [[ -f "$old" ]] || continue
        local n
        n=$(_list_tarball "$old" | grep -c . || true)
        if [[ "${n:-0}" -gt 0 ]]; then
            continue
        fi
        warn "removing stale plain-text sidecar matching sbuild tarball glob: $old"
        rm -f "$old"
    done
    return 0
}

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
        rm -f "$f"
    done
    shopt -u nullglob
}

_purge_stale_partial_dirs() {
    local d; d=$(dirname "$BASE_TARBALL")
    [[ -d "$d" ]] || return 0
    find "$d" -maxdepth 1 -type d -name '.partial.*' -exec rm -rf {} + 2>/dev/null || true
}

# ===========================================================================
# unshare backend: create base tarball
# ===========================================================================
_chroot_create_unshare() {
    case "$BASE_TARBALL" in
        *.tar) : ;;
        *)
            die "BASE_TARBALL must end in .tar — this mmdebstrap only supports
    --format=tar (uncompressed); it does not accept tar.zst/tar.xz/etc.
      got:      $BASE_TARBALL
      fix:      BASE_TARBALL=\$HOME/.cache/sbuild/\${SUITE}-\${ARCH}.tar"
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

# ===========================================================================
# LVM backend: auto-create base LV, filesystem, chroot, schroot config
# ===========================================================================

_fs_exists() {
    local dev="$1"
    _as_root blkid -p "$dev" >/dev/null 2>&1
}

_lv_exists() {
    local vg="$1" lv="$2"
    _as_root lvs --noheadings "$vg/$lv" >/dev/null 2>&1
}

_wait_device_node() {
    local dev="$1" i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [[ -b "$dev" ]] && return 0
        sleep 0.5
    done
    return 1
}

_lvm_ensure_base_lv() {
    [[ -n "$LVM_VG" ]] || die "USE_LVM=1 requires LVM_VG"

    if ! _as_root vgs "$LVM_VG" >/dev/null 2>&1; then
        die "LVM volume group not found: $LVM_VG (or sudo failed)"
    fi

    local lv_name dev
    lv_name=$(_lvm_base_lv_name)
    dev="/dev/${LVM_VG}/${lv_name}"
    _LVM_BASE_LV_NAME="$lv_name"

    if _lv_exists "$LVM_VG" "$lv_name"; then
        log "LVM: base LV exists: $dev"
    else
        log "LVM: creating base LV $dev (${LVM_LV_SIZE_GB}G)"
        _as_root lvcreate -L "${LVM_LV_SIZE_GB}G" -n "$lv_name" "$LVM_VG" \
            || die "lvcreate failed: $dev"
        _wait_device_node "$dev" \
            || die "LVM: device node $dev did not appear after lvcreate"
    fi

    if [[ ! -b "$dev" ]]; then
        _as_root lvchange -ay "$dev" 2>/dev/null || true
        _wait_device_node "$dev" || true
        [[ -b "$dev" ]] \
            || die "LVM: device node $dev does not exist and could not be activated"
    fi

    if _fs_exists "$dev"; then
        log "LVM: filesystem present on $dev"
    else
        log "LVM: creating ext4 filesystem on $dev"
        _as_root mkfs.ext4 -q -F "$dev" || die "mkfs.ext4 failed: $dev"
    fi
}

_lvm_populate_chroot() {
    local dev="$1"
    local mountpoint
    mountpoint=$(mktemp -d "${TMPDIR:-/tmp}/sbuild-lvm-mnt.XXXXXXXXXX")
    register_tmpdir "$mountpoint"

    local lockfile="/tmp/sbuild-lvm-populate-${LVM_VG}-${SUITE}-${ARCH}.lock"
    exec 9>"$lockfile" || true
    flock -x 9 2>/dev/null || true

    _as_root umount "$dev" 2>/dev/null || true

    if ! _as_root mount "$dev" "$mountpoint"; then
        exec 9>&-
        rm -rf "$mountpoint"
        die "LVM: mount failed: $dev"
    fi

    local marker="$mountpoint/.sbuild-chroot-ready"
    if _as_root test -f "$marker"; then
        log "LVM: chroot already populated; skipping mmdebstrap"
        _as_root umount "$mountpoint" || true
        exec 9>&-
        rm -rf "$mountpoint"
        return 0
    fi

    if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: would populate chroot in $dev via mmdebstrap --format=directory"
        _as_root umount "$mountpoint" || true
        exec 9>&-
        rm -rf "$mountpoint"
        return 0
    fi

    log "LVM: populating chroot in $dev (mmdebstrap --format=directory)"

    local components_csv keyring_pkg setup_hook
    components_csv=$(echo "$COMPONENTS" | tr ' ' ',')
    keyring_pkg=$(_keyring_package)
    setup_hook=$(_make_setup_hook)

    local -a include_list=("$keyring_pkg")
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && include_list+=("$pkg")
    done < <(_chroot_extra_packages)

    local -a args=(
        --variant=buildd
        --arch="$ARCH"
        --format=directory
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

    args+=( "$SUITE" "$mountpoint" "$MIRROR" )

    local rc=0
    (
        for fd in {3..8} 10; do
            eval "exec $fd>&-" 2>/dev/null || true
        done
        for fd in {11..20}; do
            eval "exec $fd>&-" 2>/dev/null || true
        done
        _as_root env TMPDIR="${TMPDIR:-/tmp}" mmdebstrap "${args[@]}"
    ) || rc=1

    if [[ "$rc" != "0" ]]; then
        _as_root umount "$mountpoint" || true
        exec 9>&-
        rm -rf "$mountpoint"
        die "LVM: mmdebstrap failed while populating chroot"
    fi

    _as_root touch "$marker"
    if ! _as_root umount "$mountpoint"; then
        exec 9>&-
        rm -rf "$mountpoint"
        die "LVM: umount failed: $mountpoint"
    fi
    exec 9>&-
    rm -rf "$mountpoint"
    log "LVM: chroot populated"
}

_lvm_write_schroot_config() {
    local dev="$1"
    local run_id chroot_name conf_dir conf tmp_conf
    run_id=$(printf '%04x%04x%04x' "$RANDOM" "$RANDOM" "$RANDOM")
    chroot_name="$(_lvm_chroot_prefix)-${run_id}"

    conf_dir="/etc/schroot/chroot.d"
    conf="$conf_dir/${chroot_name}.conf"
    tmp_conf=$(mktemp "${TMPDIR:-/tmp}/schroot-lvm.XXXXXXXXXX")
    register_tmpdir "$tmp_conf"

    # NOTE: run-setup-scripts and run-exec-scripts are NOT emitted.  They were
    # deprecated in schroot 1.3 (2009) and their effect was removed in 1.5.0;
    # modern schroot warns "Obsolete key" for each.  Setup scripts are now
    # always run for all chroot types except "plain", so no opt-in is needed.
    cat > "$tmp_conf" <<EOF
[${chroot_name}]
description=sbuild LVM snapshot chroot ($SUITE/$ARCH, run=$run_id)
type=lvm-snapshot
device=$dev
location=/
groups=sbuild
root-groups=root,sbuild
source-groups=sbuild
source-root-groups=root,sbuild
mount-options=-o noatime
lvm-snapshot-options=--size ${_LVM_SNAPSHOT_SIZE_GB}G
EOF

    _LVM_CHROOT_NAME="$chroot_name"
    _LVM_CHROOT_CONFIG="$conf"

    if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: would install $conf:"
        cat "$tmp_conf"
        rm -f "$tmp_conf"
        return 0
    fi

    _as_root mkdir -p "$conf_dir"
    _as_root install -m 0644 "$tmp_conf" "$conf" \
        || die "LVM: failed to install $conf"
    rm -f "$tmp_conf"

    log "LVM: schroot config installed: $conf"
    log "LVM: chroot name:           $chroot_name"
    log "LVM: chroot device:         $dev"
}

setup_lvm_chroot() {
    [[ -n "$LVM_VG" ]] || die "USE_LVM=1 requires LVM_VG"

    local t
    for t in schroot lvs vgs lvcreate mkfs.ext4 blkid findmnt; do
        command -v "$t" >/dev/null || die "missing tool: $t (required for USE_LVM=1)"
    done

    if (( EUID != 0 )); then
        log "LVM: requesting sudo credentials (required for LVM operations)"
        sudo -v || die "sudo authentication failed (required for LVM operations)"
    fi

    _check_lvm_vg_safe "$LVM_VG"

    _lvm_ensure_base_lv

    local lv_name dev
    lv_name=$(_lvm_base_lv_name)
    dev="/dev/${LVM_VG}/${lv_name}"

    _lvm_populate_chroot "$dev"
    _lvm_write_schroot_config "$dev"

    log "LVM: ready (base=$dev, chroot=${_LVM_CHROOT_NAME:-<dry-run>})"
}

# ===========================================================================
# schroot backend: pre-existing chroot (non-LVM)
# ===========================================================================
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

setup_chroot() {
    if [[ "$CHROOT_MODE" == "schroot" ]]; then
        _check_sbuild_group
        _setup_schroot_serializer
    fi

    if [[ "$USE_LVM" == "1" ]]; then
        setup_lvm_chroot
        return
    fi

    if [[ "$CHROOT_MODE" != "unshare" ]]; then
        log "chroot mode: $CHROOT_MODE (assuming chroot '$SUITE' exists)"; return
    fi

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
# ===========================================================================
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

_verify_series_patches() {
    local series_file="$1" patches_dir="$2"
    [[ -f "$series_file" && -d "$patches_dir" ]] || return 0

    local missing=0 line patch
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        patch="${line%% *}"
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

_rules_quilt_series_name() {
    local rules="$1" suffix="${2:-}"
    [[ -f "$rules" ]] || { printf ''; return 0; }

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
# Failed-build artifact preservation (LVM backend only)
# ===========================================================================
_extract_failed_build() {
    local build_out="$1"
    local keep_dir="$build_out/.failed-build"

    [[ -n "${_LVM_CHROOT_NAME:-}" ]] || return 0

    local prefix="session:${_LVM_CHROOT_NAME}-"
    local session_lines
    session_lines=$(schroot -l --all-sessions 2>/dev/null \
        | grep "^${prefix}" || true)

    if [[ -z "$session_lines" ]]; then
        return 0
    fi

    mkdir -p "$keep_dir"

    local session_line session_name extracted=0
    while IFS= read -r session_line; do
        [[ -n "$session_line" ]] || continue
        session_name="${session_line#session:}"
        [[ -n "$session_name" ]] || continue

        if schroot -c "session:${session_name}" -- test -d /build 2>/dev/null; then
            plog "    extracting /build from session: $session_name"
            if schroot -c "session:${session_name}" -- \
                tar -cf - -C / build 2>/dev/null \
                | tar -xf - -C "$keep_dir" 2>/dev/null; then
                extracted=1
            else
                warn "    failed to extract /build from session $session_name"
            fi
        fi

        schroot -e -c "session:${session_name}" 2>/dev/null || \
            sudo -n schroot -e -c "session:${session_name}" 2>/dev/null || \
            warn "    failed to end session: $session_name (may need 'schroot -e -c session:$session_name' manually)"
    done <<< "$session_lines"

    if [[ "$extracted" == "1" ]]; then
        local sz
        sz=$(du -sh "$keep_dir/build" 2>/dev/null | cut -f1 || echo "?")
        plog "    saved failed build tree: $keep_dir/build ($sz)"
    fi
}

# ===========================================================================
# Source preparation
# ===========================================================================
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

    if [[ "$USE_LVM" == "1" && -n "${_LVM_CHROOT_NAME:-}" ]]; then
        args+=(--chroot="$_LVM_CHROOT_NAME")
        args+=(--purge-session=successful)
    fi

    local src_cmds
    src_cmds=$(_sources_setup_cmds '')
    [[ -n "$src_cmds" ]] && args+=(--chroot-setup-commands="$src_cmds")

    local proxy_cmd
    proxy_cmd=$(_apt_proxy_setup_cmd '')
    [[ -n "$proxy_cmd" ]] && args+=(--chroot-setup-commands="$proxy_cmd")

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

    local rc=0
    TMPDIR="${SBUILD_TMPDIR:-${TMPDIR:-/tmp}}" \
    DEB_BUILD_OPTIONS="${DEB_BUILD_OPTIONS:+$DEB_BUILD_OPTIONS }nocheck" \
    LVM_SUPPRESS_FD_WARNINGS=1 \
    SBUILD_CONFIG="$SBUILD_CONFIG_FILE" sbuild "${args[@]}" || rc=$?

    if [[ $rc -ne 0 && "$USE_LVM" == "1" && -n "${_LVM_CHROOT_NAME:-}" ]]; then
        _extract_failed_build "$build_out" || true
    fi

    return $rc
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
# Phase 2 — SDK per branch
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

    if [[ "$USE_LVM" == "1" && -z "$LVM_VG" ]]; then
        die "USE_LVM=1 requires LVM_VG=<vg>

    Provide the name of a dedicated LVM volume group for build storage:

        USE_LVM=1 LVM_VG=build LVM_LV_SIZE_GB=8 ./03-build-all.sh

    NOTE: LVM_VG must NOT be the VG that hosts the host's root
    filesystem — see 'SAFETY' in the header of this script."
    fi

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
    if [[ "$USE_LVM" == "1" ]]; then
        log "Base tarball:              <unused, LVM backend>"
    else
        log "Base tarball:              $BASE_TARBALL"
    fi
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
        log "LVM backend:               enabled"
        log "  LVM_VG:                  ${LVM_VG:-<unset>}"
        log "  LVM_LV_SIZE_GB:          $LVM_LV_SIZE_GB"
        log "  base LV:                 ${LVM_VG}/${_LVM_BASE_LV_NAME:-$( _lvm_base_lv_name )}"
        log "  chroot name:             ${_LVM_CHROOT_NAME:-<pending>}"
        log "  snapshot size:           ${_LVM_SNAPSHOT_SIZE_GB}G (per session)"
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

