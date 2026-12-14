#!/bin/bash
#
# 04_2-update-repos-stable.sh — stable/tagged mode
#
# 1. Fetch every upstream repo in git-repos/ (to see new tags).
# 2. For every (pkg, branch) worktree:
#      - resolve the branch's latest tag matching its prefix
#      - checkout that tag (detached) in the worktree
#      - if no tag exists (tag-less package such as xlibre), warn and
#        leave the worktree where it is
# 3. For every changelog: if the topmost entry's Distribution is
#    UNRELEASED, strip it (the dev entry produced by 04_1).  A committed
#    stable history is preserved; only the dev entry goes away.
# 4. Warn if the resulting top entry's upstream version does not match
#    the checked-out tag (i.e. a new tag arrived that has not yet been
#    turned into a changelog release — you must create that entry).
#
# Env:
#   JOBS=$(nproc)     parallel workers (mostly I/O)
#   DRY_RUN=1         plan only
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_META="$SCRIPT_DIR/debian-meta"
GIT_REPOS="$SCRIPT_DIR/git-repos"
WORKSPACE="$SCRIPT_DIR/workspace"
SDK_PKG="${SDK_PKG:-xlibre-server}"

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
DRY_RUN="${DRY_RUN:-0}"

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; exit 1; }
run()  { if [[ "$DRY_RUN" == "1" ]]; then echo "DRY-RUN: $*"; else "$@"; fi; }
slug() { printf '%s' "$1" | tr '/' '-'; }

RESULTS_DIR=$(mktemp -d); trap 'rm -rf "$RESULTS_DIR"' EXIT
mark() { echo "$2" > "$RESULTS_DIR/$1"; }
count_ok() {
    local prefix=$1 n=0 f
    for f in "$RESULTS_DIR/${prefix}".*; do
        [[ -f "$f" ]] && [[ "$(cat "$f")" == "ok" ]] && n=$((n+1))
    done
    echo "$n"
}

# ---------------------------------------------------------------------------
branch_tag_prefix() {
    local repo="$1" branch="$2"
    local conf="$DEBIAN_META/$repo/releases.conf"
    if [[ -f "$conf" ]]; then
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            # shellcheck disable=SC2086
            set -- $line
            [[ $# -lt 1 ]] && continue
            [[ "$1" == "$branch" ]] && { printf '%s' "${2-}"; return; }
        done < "$conf"
    fi
    case "$repo" in
        xlibre)                 printf '' ;;
        xlibre-server)          printf 'xlibre-xserver-' ;;
        xorgproto)              printf 'xorgproto-' ;;
        xserver-xlibre-input-*) printf 'xlibre-xf86-input-%s-' "${repo#xserver-xlibre-input-}" ;;
        xserver-xlibre-video-*) printf 'xlibre-xf86-video-%s-' "${repo#xserver-xlibre-video-}" ;;
        *)                      printf 'v' ;;
    esac
}

resolve_ref() {
    local repo_dir="$1" branch="$2"
    if git -C "$repo_dir" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null 2>&1; then
        printf 'refs/heads/%s' "$branch"; return 0
    fi
    if git -C "$repo_dir" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null 2>&1; then
        printf 'refs/remotes/origin/%s' "$branch"; return 0
    fi
    local ref
    ref=$(git -C "$repo_dir" for-each-ref --format='%(refname)' \
          "refs/remotes/*/$branch" 2>/dev/null | head -n1)
    [[ -n "$ref" ]] && { printf '%s' "$ref"; return 0; }
    return 1
}

# Latest tag on <branch> matching <prefix>.
latest_tag_on_branch() {
    local wt="$1" branch="$2" prefix="$3"
    local ref
    if [[ "$branch" == "HEAD" ]]; then
        ref="HEAD"
    else
        # In the worktree the checked-out ref is already the branch tip
        # after a prior 04_1 run, so describe against HEAD is fine.
        ref="HEAD"
    fi
    git -C "$wt" describe --tags --abbrev=0 --match "${prefix}*" "$ref" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Strip the topmost entry from a changelog.
# ---------------------------------------------------------------------------
strip_top_entry() {
    local changelog="$1"

    local n_entries
    n_entries=$(grep -cE '^[a-zA-Z0-9][a-zA-Z0-9+.-]* \(' "$changelog" || true)
    if [[ "${n_entries:-0}" -lt 2 ]]; then
        warn "  only $n_entries entry; refusing to strip"
        return 1
    fi

    local tmp; tmp=$(mktemp)
    awk '
        BEGIN {entry=0}
        /^[a-zA-Z0-9][a-zA-Z0-9+.-]* \(/ {entry++}
        entry>=2 {print}
    ' "$changelog" > "$tmp"
    mv "$tmp" "$changelog"
    return 0
}

changelog_distribution() { dpkg-parsechangelog -l"$1" -S Distribution 2>/dev/null; }
changelog_version()      { dpkg-parsechangelog -l"$1" -S Version      2>/dev/null; }

# ---------------------------------------------------------------------------
# Per-worktree stable-ification.
# ---------------------------------------------------------------------------
stabilize_one() {
    local repo="$1" branch="$2"
    local wt="$WORKSPACE/$repo/$(slug "$branch")"
    local tag_key="stable.$repo.$(slug "$branch")"

    [[ -d "$wt" ]] || { mark "$tag_key" skip; return 0; }

    local prefix; prefix=$(branch_tag_prefix "$repo" "$branch")
    log "  [$repo/$branch] prefix='$prefix'"

    # 1. Checkout latest tag
    if [[ -z "$prefix" ]]; then
        warn "$repo/$branch: tag-less package; leaving at current HEAD"
        mark "$tag_key" skip
    else
        local tag
        tag=$(latest_tag_on_branch "$wt" "$branch" "$prefix")
        if [[ -z "$tag" ]]; then
            warn "$repo/$branch: no tag matching '${prefix}*'; leaving worktree alone"
            mark "$tag_key" skip
        else
            log "    checkout: $tag"
            if [[ "$DRY_RUN" == "1" ]]; then
                echo "DRY-RUN (in $wt): git checkout -f --detach $tag"
            else
                if git -C "$wt" checkout -f --detach "refs/tags/$tag" >/dev/null 2>&1; then
                    mark "$tag_key" ok
                else
                    warn "$repo/$branch: checkout $tag failed"
                    mark "$tag_key" fail
                fi
            fi
        fi
    fi

    # 2. Changelog: strip top entry if UNRELEASED
    local changelog="$wt/debian/changelog"
    [[ -e "$changelog" ]] || { warn "$repo/$branch: no changelog"; return 0; }

    local dist; dist=$(changelog_distribution "$changelog")
    if [[ "$dist" != "UNRELEASED" ]]; then
        log "    changelog already stable ($dist)"
        return 0
    fi

    local ver; ver=$(changelog_version "$changelog")
    log "    unstable changelog ($ver, $dist) → stripping top entry"

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN: strip top entry from $changelog"
        return 0
    fi
    if strip_top_entry "$changelog"; then
        log "    stripped: $changelog"
    else
        warn "$repo/$branch: could not strip top entry"
    fi

    # 3. Verify new top matches the tag (if we checked one out)
    if [[ -n "${tag:-}" ]]; then
        local tag_upstream new_ver new_up
        tag_upstream="${tag#${prefix}}"
        tag_upstream=$(printf '%s' "$tag_upstream" | sed -E 's/-(rc|alpha|beta|preview|pre)([0-9]*)/~\1\2/gI')
        new_ver=$(changelog_version "$changelog")
        new_up="${new_ver##*:}"; new_up="${new_up%-*}"
        if [[ "$new_up" != "$tag_upstream" ]]; then
            warn "$repo/$branch: changelog upstream '$new_up' ≠ tag upstream '$tag_upstream'"
            warn "  → create a release entry (e.g. dch --newversion=${tag_upstream}-1) before building"
        fi
    fi
}

dispatch_stable() {
    local spec="$1"
    local repo branch; IFS='|' read -r repo branch <<< "$spec"
    stabilize_one "$repo" "$branch"
}

run_parallel() {
    local dispatch=$1; shift
    local running=0 task
    for task in "$@"; do
        if (( running >= JOBS )); then wait -n 2>/dev/null || true; (( running-- )) || true; fi
        "$dispatch" "$task" &
        (( running++ )) || true
    done
    wait 2>/dev/null || true
}

# ---------------------------------------------------------------------------
main() {
    [[ -d "$DEBIAN_META" ]] || die "missing $DEBIAN_META"
    [[ -d "$GIT_REPOS"   ]] || die "missing $GIT_REPOS"
    [[ -d "$WORKSPACE"   ]] || die "missing $WORKSPACE (run 02-setup-worktress.sh)"

    log "=================================================="
    log "Step 1/3: fetch all upstream repos (to pick up new tags)"
    log "=================================================="
    local repo
    for repo in "$GIT_REPOS"/*/; do
        [[ -d "$repo/.git" ]] || continue
        local name; name=$(basename "$repo")
        log "  fetch: $name"
        run git -C "$repo" fetch --all --tags --prune --quiet \
            || warn "$name: fetch failed"
    done

    log "=================================================="
    log "Step 2/3: gather tasks"
    log "=================================================="
    local -a tasks=()
    local d pkg conf line b
    for d in "$DEBIAN_META"/*/; do
        [[ -d "$d/debian" ]] || continue
        pkg=$(basename "$d")
        conf="$d/releases.conf"
        if [[ -f "$conf" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="${line%%#*}"
                # shellcheck disable=SC2086
                set -- $line
                [[ $# -lt 1 ]] && continue
                b="$1"
                [[ -d "$WORKSPACE/$pkg/$(slug "$b")" ]] && tasks+=("$pkg|$b")
            done < "$conf"
        else
            [[ -d "$WORKSPACE/$pkg/HEAD" ]] && tasks+=("$pkg|HEAD")
        fi
    done
    log "  worktrees to stabilize: ${#tasks[@]}"

    log "=================================================="
    log "Step 3/3: pin worktrees to tags; strip UNRELEASED entries (JOBS=$JOBS)"
    log "=================================================="
    [[ ${#tasks[@]} -gt 0 ]] && run_parallel dispatch_stable "${tasks[@]}"

    log "=================================================="
    log "Summary"
    log "  Tagged checkouts ok:      $(count_ok stable)"
    log "  (skipped/failed entries warned above)"
    log "=================================================="
    log "Next: ./03-build-all.sh   (builds the stable tree)"
    log "After building, review changes with:"
    log "  git -C $SCRIPT_DIR status"
    log "  git -C $SCRIPT_DIR diff"
    log "Commit the stripped changelogs when satisfied."
    log "=================================================="
}

main "$@"

