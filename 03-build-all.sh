#!/bin/bash
#
# 03-build-all.sh — sbuild-based parallel orchestrator
#
# Pipeline:
#   0. Ensure sbuild base tarball for $SUITE exists (unshare mode)
#   1. Bootstrap: build SDK-independent packages once (xorgproto) →
#                 out/_bootstrap/ (repo)
#   2. SDK: build $SDK_PKG per branch via sbuild (parallel) →
#           out/<branch-slug>/{modern,v470,v340}/ + Packages/Release
#   3. Deps: build every dependent package against each SDK, in parallel.
#            SDK is exposed to sbuild via --extra-repository.
#   4. Regenerate Packages/Release in every output dir.
#
# Layout:
#   out/<branch-slug>/<profile>/*.deb + Packages + Packages.gz + Release
#   out/<branch-slug>/<profile>/.<pkg>.state     per-package state
#   out/<branch-slug>/.sdk.state                 per-branch SDK state
#   out/_bootstrap/                              SDK-independent repo
#
# Build profiles:
#   BUILD_PROFILES=nocheck,nodoc   → sbuild --profiles=…   for every package
#   Per-package override:           debian-meta/<pkg>/profiles.conf
#                                   (one profile per line, or comma-separated;
#                                    "none" disables global profiles for pkg)
#
# Env:
#   SUITE=unstable            sbuild distribution
#   MIRROR=http://deb.debian.org/debian
#   CHROOT_MODE=unshare       unshare (parallel-safe) | schroot | sudo
#   BASE_TARBALL=/var/lib/sbuild/$SUITE-$arch.tar.zst
#   JOBS=$(nproc)             parallel builds
#   BUILD_PROFILES=""         global Debian build profiles
#   CROSS_PROFILE_BASE=1      copy base SDK debs into v470/v340 dirs too
#   FETCH=1                   git fetch --all --tags --prune
#   REBUILD=1                 ignore state, rebuild everything
#   DRY_RUN=1                 plan only
#   SKIP_REPOS=1              don't regenerate Packages/Release
#   SDK_PKG=xlibre-server
#   SDK_INDEPENDENT=xorgproto
#   PROFILES="modern v470 v340"
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_META="$SCRIPT_DIR/debian-meta"
GIT_REPOS="$SCRIPT_DIR/git-repos"
WORKSPACE="$SCRIPT_DIR/workspace"
OUT="$SCRIPT_DIR/out"
BOOTSTRAP_REPO="$OUT/_bootstrap"

SDK_PKG="${SDK_PKG:-xlibre-server}"
SUITE="${SUITE:-unstable}"
MIRROR="${MIRROR:-http://deb.debian.org/debian}"
CHROOT_MODE="${CHROOT_MODE:-unshare}"
ARCH="$(dpkg --print-architecture)"
BASE_TARBALL="${BASE_TARBALL:-/var/lib/sbuild/${SUITE}-${ARCH}.tar.zst}"

PROFILES=( ${PROFILES:-modern v470 v340} )
SDK_INDEPENDENT=( ${SDK_INDEPENDENT:-xorgproto} )

BUILD_PROFILES="${BUILD_PROFILES:-}"
CROSS_PROFILE_BASE="${CROSS_PROFILE_BASE:-1}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"

FETCH="${FETCH:-0}"
REBUILD="${REBUILD:-0}"
DRY_RUN="${DRY_RUN:-0}"
SKIP_REPOS="${SKIP_REPOS:-0}"

# Results dir for counting per-worker outcomes
RESULTS_DIR=$(mktemp -d)
TMP_DIRS=()
cleanup() { rm -rf "$RESULTS_DIR" "${TMP_DIRS[@]}" 2>/dev/null || true; }
trap cleanup EXIT

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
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
    while [[ $# -gt 1 ]]; do
        printf '%s=%s\n' "$1" "$2" >> "$tmp"
        shift 2
    done
    mv "$tmp" "$file"
}

tree_version() { dpkg-parsechangelog -l"$1/debian/changelog" -S Version 2>/dev/null; }
tree_commit()  { git -C "$1" rev-parse HEAD 2>/dev/null; }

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
        command -v sbuild-createchroot >/dev/null \
            || die "missing sbuild-createchroot (apt install sbuild)"
    fi
    command -v gbp >/dev/null || warn "gbp not found; source builds fall back to dpkg-buildpackage"
}

setup_chroot() {
    if [[ "$CHROOT_MODE" != "unshare" ]]; then
        log "chroot mode: $CHROOT_MODE (assuming chroot '$SUITE' exists)"
        return
    fi
    if [[ -f "$BASE_TARBALL" ]]; then
        log "base tarball OK: $BASE_TARBALL"
        return
    fi
    log "creating base tarball: $BASE_TARBALL"
    local tmp; tmp=$(mktemp -d); TMP_DIRS+=("$tmp")
    sudo sbuild-createchroot \
        --make-sbuild-tarball="$BASE_TARBALL" \
        "$SUITE" "$tmp/chroot" "$MIRROR" \
        || die "sbuild-createchroot failed"
}

# ===========================================================================
# releases.conf
# ===========================================================================
read_releases() {
    local repo="$1"
    local conf="$DEBIAN_META/$repo/releases.conf"
    if [[ ! -f "$conf" ]]; then
        printf 'HEAD||primary\n'
        return
    fi
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        # shellcheck disable=SC2086
        set -- $line
        printf '%s|%s|%s\n' "$1" "${2-}" "${3-}"
    done < "$conf"
}

# ===========================================================================
# Build profiles per package
# ===========================================================================
pkg_build_profiles() {
    local pkg=$1
    local conf="$DEBIAN_META/$pkg/profiles.conf"

    if [[ ! -f "$conf" ]]; then
        printf '%s' "$BUILD_PROFILES"
        return
    fi

    local result="" line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line//[$' \t']/}"
        [[ -z "$line" ]] && continue
        [[ "$line" == "none" ]] && { printf ''; return; }
        local -a pieces
        IFS=',' read -ra pieces <<< "$line"
        local p
        for p in "${pieces[@]}"; do
            [[ -z "$p" ]] && continue
            result="${result:+$result,}$p"
        done
    done < "$conf"
    printf '%s' "$result"
}

# ===========================================================================
# Source preparation + sbuild invocation
# ===========================================================================

# Build a source package from a workspace tree.
# Prints path to the .dsc on stdout.  Returns non-zero on failure.
prepare_source() {
    local tree="$1" outdir="$2"

    [[ -d "$tree" ]] || { warn "no tree: $tree"; return 1; }
    mkdir -p "$outdir"

    local ok=0
    if [[ -f "$tree/debian/gbp.conf" ]] && command -v gbp >/dev/null 2>&1; then
        log "    source (gbp): $tree"
        if ( cd "$tree"
             gbp buildpackage -S -us -uc \
                 --git-ignore-new \
                 --git-tarball-dir="$outdir" \
                 --git-export-dir="$outdir" >/dev/null 2>&1 ); then
            ok=1
        fi
    else
        log "    source (dpkg): $tree"
        local src="$outdir/src"
        mkdir -p "$src"
        cp -a "$tree/." "$src/"
        rm -f "$src/.git"
        if ( cd "$src" && dpkg-buildpackage -S -us -uc -d >/dev/null 2>&1 ); then
            ok=1
        fi
    fi

    if [[ "$ok" != "1" ]]; then
        warn "source build failed: $tree"
        return 1
    fi

    local dsc
    dsc=$(ls "$outdir"/*.dsc 2>/dev/null | head -n1)
    [[ -n "$dsc" ]] || { warn "no .dsc produced from $tree"; return 1; }
    printf '%s' "$dsc"
}

# Run sbuild on a .dsc; result debs land in $build_out.
# Usage: run_sbuild <dsc> <build_out> [extra sbuild args...]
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
    args+=("$@")
    args+=("$dsc")

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN: sbuild ${args[*]}"
        return 0
    fi
    sbuild "${args[@]}"
}

# ===========================================================================
# Deb placement and repo generation
# ===========================================================================
categorize_deb() {
    local base; base=$(basename "$1")
    local pkg="${base%%_*}"
    if   [[ "$pkg" == *-legacy340 ]]; then echo v340
    elif [[ "$pkg" == *-legacy470 ]]; then echo v470
    else                                    echo modern
    fi
}

place_deb() {
    local deb="$1" dest="$2"
    local base; base=$(basename "$deb")
    local pkg="${base%%_*}"
    mkdir -p "$dest"
    local f
    for f in "$dest/${pkg}_"*.deb; do
        [[ -f "$f" ]] && rm -f "$f"
    done
    cp "$deb" "$dest/"
}

generate_repo() {
    local dir="$1"
    [[ -d "$dir" ]] || return 0
    compgen -G "$dir/*.deb" >/dev/null || return 0

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN: dpkg-scanpackages $dir"
        return 0
    fi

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

# Copy all debs from src_dir to dst_dir.
copy_all_debs() {
    local src_dir="$1" dst_dir="$2"
    local deb
    for deb in "$src_dir"/*.deb; do
        [[ -f "$deb" ]] || continue
        place_deb "$deb" "$dst_dir"
    done
}

# ===========================================================================
# Phase 1 — build SDK-independent packages once
# ===========================================================================
build_independent_once() {
    local pkg="$1"
    local tree="$WORKSPACE/$pkg/HEAD"
    local state="$BOOTSTRAP_REPO/.${pkg}.state"

    [[ -d "$tree" ]] || { warn "$pkg: no tree at $tree"; return 0; }

    local version commit profiles
    version=$(tree_version "$tree")
    commit=$(tree_commit  "$tree")
    profiles=$(pkg_build_profiles "$pkg")

    if [[ "$REBUILD" != "1" && -f "$state" ]] \
       && [[ "$(state_get "$state" version)"  == "$version" ]] \
       && [[ "$(state_get "$state" commit)"   == "$commit"  ]] \
       && [[ "$(state_get "$state" profiles)" == "$profiles" ]]; then
        log "  $pkg $version ($commit) up to date"
        return 0
    fi

    log "  build: $pkg $version ($commit) [profiles='$profiles']"

    local tmp; tmp=$(mktemp -d); TMP_DIRS+=("$tmp")
    local dsc
    dsc=$(prepare_source "$tree" "$tmp" 2>/dev/null) \
        || { warn "$pkg: source build failed"; return 0; }

    local -a sargs=()
    [[ -n "$profiles" ]] && sargs+=(--profiles="$profiles")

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
        version  "$version" \
        commit   "$commit" \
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

    local version commit profiles
    version=$(tree_version "$tree")
    commit=$(tree_commit  "$tree")
    profiles=$(pkg_build_profiles "$SDK_PKG")
    [[ -n "$version" && -n "$commit" ]] \
        || { warn "$SDK_PKG @ $branch: version/commit unreadable"; return 0; }

    if sdk_up_to_date "$bslug" "$version" "$commit" "$profiles"; then
        log "  $SDK_PKG @ $branch: up to date ($version, $commit)"
        mark "sdk.$bslug" skipped
        return 0
    fi

    log "  $SDK_PKG @ $branch — $version ($commit) [profiles='$profiles']"

    local tmp; tmp=$(mktemp -d); TMP_DIRS+=("$tmp")
    local dsc
    dsc=$(prepare_source "$tree" "$tmp" 2>/dev/null) \
        || { warn "$SDK_PKG @ $branch: source failed"; mark "sdk.$bslug" fail; return 0; }

    local -a sargs=(
        --extra-repository="deb [trusted=yes] file://$BOOTSTRAP_REPO ./"
    )
    [[ -n "$profiles" ]] && sargs+=(--profiles="$profiles")

    if ! run_sbuild "$dsc" "$tmp/out" "${sargs[@]}"; then
        warn "$SDK_PKG @ $branch: sbuild failed"; mark "sdk.$bslug" fail; return 0
    fi

    # Distribute debs by category.
    local -a base_debs=()
    local deb cat
    for deb in "$tmp/out"/*.deb; do
        [[ -f "$deb" ]] || continue
        cat=$(categorize_deb "$deb")
        if [[ "$cat" == "modern" ]]; then
            base_debs+=("$deb")
        fi
        place_deb "$deb" "$OUT/$bslug/$cat"
    done

    # Optionally cross-pollinate base debs into legacy dirs.
    if [[ "$CROSS_PROFILE_BASE" == "1" ]]; then
        local p d
        for p in "${PROFILES[@]}"; do
            [[ "$p" == "modern" ]] && continue
            d="$OUT/$bslug/$p"
            mkdir -p "$d"
            for deb in "${base_debs[@]}"; do
                place_deb "$deb" "$d"
            done
        done
    fi

    # Seed the bootstrap debs into every profile dir so dep packages see
    # xorgproto's packages without needing a separate --extra-repository.
    local p d
    for p in "${PROFILES[@]}"; do
        d="$OUT/$bslug/$p"
        mkdir -p "$d"
        copy_all_debs "$BOOTSTRAP_REPO" "$d"
        generate_repo "$d"
    done

    state_write "$(sdk_state_path "$bslug")" \
        version  "$version" \
        commit   "$commit" \
        profiles "$profiles" \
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
    v=$(tree_version "$tree")
    c=$(tree_commit  "$tree")
    sv=$(state_get "$sdks" version)
    sc=$(state_get "$sdks" commit)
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
    version=$(tree_version "$tree")
    commit=$(tree_commit  "$tree")
    profiles=$(pkg_build_profiles "$pkg")
    sv=$(state_get "$sdks" version)
    sc=$(state_get "$sdks" commit)

    log "    BUILD: $pkg → $bslug/$profile [profiles='$profiles']"

    local tmp; tmp=$(mktemp -d); TMP_DIRS+=("$tmp")
    local dsc
    dsc=$(prepare_source "$tree" "$tmp" 2>/dev/null) \
        || { warn "$pkg @ $bslug/$profile: source failed"; mark "pkg.$tag" fail; return 0; }

    local -a sargs=(
        --extra-repository="deb [trusted=yes] file://$dest ./"
    )
    [[ -n "$profiles" ]] && sargs+=(--profiles="$profiles")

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
# Parallel worker pool
# ===========================================================================
run_parallel() {
    local dispatch_fn=$1
    shift
    local running=0 task
    for task in "$@"; do
        if (( running >= JOBS )); then
            wait -n 2>/dev/null || true
            (( running-- )) || true
        fi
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
    setup_chroot

    if [[ "$FETCH" == "1" ]]; then
        local repo
        for repo in "$GIT_REPOS"/*/; do
            [[ -d "$repo/.git" ]] || continue
            log "fetch: $repo"
            git -C "$repo" fetch --all --tags --prune --quiet \
                || warn "fetch failed: $repo"
        done
    fi

    # Enumerate branches and packages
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

    log "SDK branches:              ${sdk_branches[*]}"
    log "Profiles:                  ${PROFILES[*]}"
    log "Build profiles (global):   ${BUILD_PROFILES:-<none>}"
    log "Dependent packages:        ${#dep_pkgs[@]}"
    log "SDK-independent packages:  ${#indep_pkgs[@]} (${indep_pkgs[*]:-none})"
    log "Parallel jobs:             $JOBS"
    log "Chroot mode:               $CHROOT_MODE ($SUITE)"
    log "Output:                    $OUT"

    # ---- Phase 1: SDK-independent ----------------------------------------
    if [[ ${#indep_pkgs[@]} -gt 0 ]]; then
        log "=================================================="
        log "Phase 1: SDK-independent packages (built once)"
        log "=================================================="
        for pkg in "${indep_pkgs[@]}"; do
            build_independent_once "$pkg"
        done
        generate_repo "$BOOTSTRAP_REPO"
    fi

    # ---- Phase 2: SDKs (parallel) ----------------------------------------
    log "=================================================="
    log "Phase 2: build SDK ($SDK_PKG) per branch"
    log "=================================================="
    run_parallel build_sdk_branch "${sdk_branches[@]}"

    # ---- Phase 3: dependent packages (parallel) --------------------------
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
                if pkg_needs_rebuild "$pkg" "$bslug" "$profile"; then
                    tasks+=("$pkg|$bslug|$profile")
                fi
            done
        done
    done

    log "Tasks queued:              ${#tasks[@]}"
    if [[ ${#tasks[@]} -gt 0 ]]; then
        run_parallel dispatch_pkg "${tasks[@]}"
    fi

    # ---- Phase 4: final repo regeneration --------------------------------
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

    # ---- Summary ---------------------------------------------------------
    log "=================================================="
    log "Summary"
    log "  SDK builds:               $(count_ok sdk)"
    log "  Bootstrap builds:         $(count_ok bootstrap)"
    log "  Dep package builds (ok):  $(count_ok pkg)"
    log "  Dep package builds (fail):$(($(count_ok pkg) == $(ls "$RESULTS_DIR"/pkg.* 2>/dev/null | wc -l) ? 0 : $(ls "$RESULTS_DIR"/pkg.* 2>/dev/null | wc -l) - $(count_ok pkg)))"
    log "  Repos under:              $OUT/<branch-slug>/{$(IFS=,; echo "${PROFILES[*]}")}"
    log "=================================================="
}

main "$@"
