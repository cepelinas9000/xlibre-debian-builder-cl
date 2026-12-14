#!/bin/bash
#
# 04_1-update-repos.sh — rolling/development mode
#
# 1. Fetch every upstream repo in git-repos/ (all refs + tags).
# 2. Pull the control repo (debian-meta's parent .git), autostashing
#    uncommitted changelog edits from earlier runs.
# 3. Refresh each worktree to its branch's current tip
#    (calls 02-setup-worktress.sh FETCH=0 UPDATE=1).
# 4. For each (pkg, branch) worktree, ensure debian/changelog has an
#    entry covering everything up to HEAD, marked UNRELEASED.
#    For tag-less packages (xlibre), the version is
#    <base>+git<YYYYMMDD>.g<hash>-1.
#
# Safe to run repeatedly.  Skips everything when nothing has moved.
#
# Env:
#   JOBS=$(nproc)     parallel changelog updaters
#   DRY_RUN=1         plan only
#   NO_PULL=1         skip the debian-meta `git pull` (offline/local work)
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_META="$SCRIPT_DIR/debian-meta"
GIT_REPOS="$SCRIPT_DIR/git-repos"
WORKSPACE="$SCRIPT_DIR/workspace"
SDK_PKG="${SDK_PKG:-xlibre-server}"

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
DRY_RUN="${DRY_RUN:-0}"
NO_PULL="${NO_PULL:-0}"
REVISION_SUFFIX="${REVISION_SUFFIX:-}"

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; exit 1; }
run()  { if [[ "$DRY_RUN" == "1" ]]; then echo "DRY-RUN: $*"; else "$@"; fi; }
slug() { printf '%s' "$1" | tr '/' '-'; }

RESULTS_DIR=$(mktemp -d); trap 'rm -rf "$RESULTS_DIR"' EXIT
mark() { echo "$2" > "$RESULTS_DIR/$1"; }

# ---------------------------------------------------------------------------
# Tag prefix lookup: releases.conf first, then per-name fallback.
# Empty prefix ⇒ tag-less package (track HEAD).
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

# ---------------------------------------------------------------------------
# Resolve a branch to a ref: refs/heads/, origin/, any remote.
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Version helpers (same semantics as the standalone update-changelogs script).
# ---------------------------------------------------------------------------
split_version() {
    local v="$1" no_epoch="${1##*:}"
    if [[ "$no_epoch" == *-* ]]; then
        UPSTREAM="${no_epoch%-*}"; REVISION="${no_epoch##*-}"
    else
        UPSTREAM="$no_epoch"; REVISION=""
    fi
}

increment_revision() {
    local upstream="$1" revision="$2"
    if [[ -z "$revision" ]]; then
        echo "${upstream}-1${REVISION_SUFFIX}"
    else
        local prefix="${revision%%[0-9]*}" num="${revision#"${revision%%[0-9]*}"}"
        if [[ "$num" =~ ^[0-9]+$ ]]; then
            echo "${upstream}-${prefix}$((num + 1))${REVISION_SUFFIX}"
        else
            echo "${upstream}-${revision}.1${REVISION_SUFFIX}"
        fi
    fi
}

tag_to_upstream() {
    local tag="$1" prefix="$2"
    local v="${tag#${prefix}}"
    v=$(printf '%s' "$v" | sed -E 's/-(rc|alpha|beta|preview|pre)([0-9]*)/~\1\2/gI')
    printf '%s' "$v"
}

extract_git_hash() { [[ "$1" =~ \+git[0-9]{8}\.g([0-9a-f]+) ]] && printf '%s' "${BASH_REMATCH[1]}"; }
extract_git_date() { [[ "$1" =~ \+git([0-9]{8})\.g[0-9a-f]+ ]] && printf '%s' "${BASH_REMATCH[1]}"; }

# ---------------------------------------------------------------------------
# Per-worktree changelog refresh.  Idempotent.
# ---------------------------------------------------------------------------
update_one_worktree() {
    local repo="$1" branch="$2"
    local wt="$WORKSPACE/$repo/$(slug "$branch")"
    local changelog="$wt/debian/changelog"

    [[ -d "$wt" ]]         || { mark "cl.$repo.$(slug "$branch")" skip; return 0; }
    [[ -e "$changelog" ]]  || { warn "$repo/$branch: no changelog"; mark "cl.$repo.$(slug "$branch")" skip; return 0; }

    local persistent; persistent=$(realpath "$changelog")
    [[ "$persistent" == "$DEBIAN_META"/* ]] \
        || warn "$repo/$branch: changelog resolves outside debian-meta ($persistent)"

    local prefix; prefix=$(branch_tag_prefix "$repo" "$branch")
    local current_version current_dist
    current_version=$(dpkg-parsechangelog -l"$changelog" -S Version 2>/dev/null)
    current_dist=$(dpkg-parsechangelog -l"$changelog" -S Distribution 2>/dev/null)
    [[ -n "$current_version" ]] || { warn "$repo/$branch: cannot parse Version"; mark "cl.$repo.$(slug "$branch")" skip; return 0; }

    split_version "$current_version"
    local current_upstream="$UPSTREAM" current_revision="$REVISION"

    log "  [$repo/$branch] $current_version ($current_dist) prefix='$prefix'"

    local new_version="" since_ref="" tag="" n=0

    if [[ -z "$prefix" ]]; then
        # ---------------- tag-less: track HEAD ----------------------------
        local head_hash head_date last_hash last_date full_hash
        head_hash=$(git -C "$wt" rev-parse --short=7 HEAD)
        head_date=$(date -u -d "@$(git -C "$wt" log -1 --format=%ct HEAD)" +%Y%m%d)
        last_hash=$(extract_git_hash "$current_version")
        last_date=$(extract_git_date "$current_version")

        if [[ "$last_hash" == "$head_hash" && "$last_date" == "$head_date" ]]; then
            log "    up to date ($head_hash)"
            mark "cl.$repo.$(slug "$branch")" ok; return 0
        fi

        local base="${current_upstream%%+git*}"
        [[ -n "$base" ]] || base="0.0.0"
        new_version="${base}+git${head_date}.g${head_hash}-1${REVISION_SUFFIX}"

        if [[ -n "$last_hash" ]]; then
            full_hash=$(git -C "$wt" rev-parse --verify --quiet "${last_hash}^{commit}" || true)
            if [[ -n "$full_hash" ]]; then
                since_ref="$full_hash"
                n=$(git -C "$wt" rev-list --count "${since_ref}..HEAD")
                [[ "$n" -eq 0 ]] && { log "    no new commits"; mark "cl.$repo.$(slug "$branch")" ok; return 0; }
            fi
        fi
        if [[ -z "$since_ref" ]]; then
            local root
            root=$(git -C "$wt" rev-list --max-parents=0 HEAD | head -n1)
            if [[ -n "$root" ]] && git -C "$wt" rev-parse --verify --quiet "${root}^^{commit}" >/dev/null 2>&1; then
                since_ref="${root}^"
            else
                since_ref="$root"
            fi
        fi
    else
        # ---------------- tagged -----------------------------------------
        tag=$(git -C "$wt" describe --tags --abbrev=0 --match "${prefix}*" HEAD 2>/dev/null || true)
        if [[ -z "$tag" ]]; then
            warn "$repo/$branch: no tag matching '${prefix}*'"
            mark "cl.$repo.$(slug "$branch")" skip; return 0
        fi
        n=$(git -C "$wt" rev-list --count "${tag}..HEAD")
        local tag_version; tag_version=$(tag_to_upstream "$tag" "$prefix")

        if [[ "$current_upstream" == "$tag_version" ]]; then
            if [[ "$n" -eq 0 ]]; then
                log "    up to date ($tag)"
                mark "cl.$repo.$(slug "$branch")" ok; return 0
            fi
            if [[ "$current_dist" != "UNRELEASED" ]]; then
                new_version=$(increment_revision "$current_upstream" "$current_revision")
                since_ref="HEAD~$n"
            else
                new_version=""
                since_ref="HEAD~$n"
            fi
        else
            new_version="${tag_version}-1${REVISION_SUFFIX}"
            since_ref="$tag"
        fi
    fi

    log "    gbp dch --since=$since_ref${new_version:+ --new-version=$new_version}"

    local args=(
        dch --since="$since_ref"
        --distribution=UNRELEASED
        --spawn-editor=never
        --
        debian/
    )
    [[ -n "$new_version" ]] && args+=(--new-version="$new_version")

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN (in $wt): gbp ${args[*]}"
        mark "cl.$repo.$(slug "$branch")" ok; return 0
    fi

    if ! ( cd "$wt" && gbp "${args[@]}" ); then
        warn "$repo/$branch: gbp dch failed"
        mark "cl.$repo.$(slug "$branch")" fail; return 0
    fi

    # Safety net: gbp may replace the symlink via temp+rename.
    if [[ ! -L "$changelog" ]]; then
        warn "$repo/$branch: gbp clobbered symlink; restoring"
        [[ -f "$changelog" ]] && cp "$changelog" "$persistent"
        rm -f "$changelog"
        ln -sfn "$(realpath --relative-to="$(dirname "$changelog")" "$persistent")" "$changelog"
    fi

    log "    changelog updated: $persistent"
    mark "cl.$repo.$(slug "$branch")" ok
}

# ---------------------------------------------------------------------------
# Parallel worker pool
# ---------------------------------------------------------------------------
dispatch_cl() {
    local spec="$1"
    local repo branch; IFS='|' read -r repo branch <<< "$spec"
    update_one_worktree "$repo" "$branch"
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
# Main
# ---------------------------------------------------------------------------
main() {
    [[ -d "$DEBIAN_META" ]] || die "missing $DEBIAN_META"
    [[ -d "$GIT_REPOS"   ]] || die "missing $GIT_REPOS"
    [[ -d "$WORKSPACE"   ]] || die "missing $WORKSPACE (run 02-setup-worktress.sh)"
    [[ -x "$SCRIPT_DIR/02-setup-worktress.sh" ]] \
        || die "missing $SCRIPT_DIR/02-setup-worktress.sh"

    log "=================================================="
    log "Step 1/4: fetch all upstream repos"
    log "=================================================="
    local repo
    for repo in "$GIT_REPOS"/*/; do
        [[ -d "$repo/.git" ]] || continue
        local name; name=$(basename "$repo")
        log "  fetch: $name"
        run git -C "$repo" fetch --all --tags --prune --quiet \
            || warn "$name: fetch failed"
    done

    if [[ "$NO_PULL" != "1" ]]; then
        log "=================================================="
        log "Step 2/4: pull control repo (debian-meta)"
        log "=================================================="
        if git -C "$SCRIPT_DIR" remote 2>/dev/null | grep -q .; then
            local dirty
            dirty=$(git -C "$SCRIPT_DIR" status --porcelain 2>/dev/null || true)
            if [[ -n "$dirty" ]]; then
                log "  uncommitted changes present; stashing for pull"
                if run git -C "$SCRIPT_DIR" stash --include-untracked \
                       -m "04_1 autostash $(date +%s)"; then
                    if run git -C "$SCRIPT_DIR" pull --ff-only; then
                        run git -C "$SCRIPT_DIR" stash pop \
                            || warn "stash pop conflicts — resolve manually"
                    else
                        warn "pull failed; restoring stash"
                        run git -C "$SCRIPT_DIR" stash pop || warn "stash pop also failed"
                    fi
                else
                    warn "stash failed; skipping pull"
                fi
            else
                run git -C "$SCRIPT_DIR" pull --ff-only \
                    || warn "pull failed (ff-only); continuing with local state"
            fi
        else
            log "  no remote configured; skipping pull"
        fi
    fi

    log "=================================================="
    log "Step 3/4: refresh worktrees to branch tips"
    log "=================================================="
    FETCH=0 UPDATE=1 "$SCRIPT_DIR/02-setup-worktress.sh" \
        || die "worktree refresh failed"

    log "=================================================="
    log "Step 4/4: refresh changelogs (JOBS=$JOBS)"
    log "=================================================="
    local -a tasks=()
    local branch
    while IFS='|' read -r branch _ _; do
        [[ -n "$branch" ]] && tasks+=("$SDK_PKG|$branch")
    done < <(awk -F'|' '{print}' "$DEBIAN_META/$SDK_PKG/releases.conf" 2>/dev/null \
             | grep -v '^#' | grep -v '^$' \
             | sed -E 's/[[:space:]]+/|/g; s/^([^|]*)\|([^|]*)\|?.*/\1|\2|/')
    # Simpler, safer: iterate debian-meta dirs and consult releases.conf
    tasks=()
    local d pkg
    for d in "$DEBIAN_META"/*/; do
        [[ -d "$d/debian" ]] || continue
        pkg=$(basename "$d")
        local conf="$d/releases.conf"
        if [[ -f "$conf" ]]; then
            local line b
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

    log "  changelog tasks: ${#tasks[@]}"
    [[ ${#tasks[@]} -gt 0 ]] && run_parallel dispatch_cl "${tasks[@]}"

    log "=================================================="
    log "Done.  Review changes to debian-meta with:"
    log "  git -C $SCRIPT_DIR status"
    log "  git -C $SCRIPT_DIR diff"
    log "Commit reviewed UNRELEASED entries when satisfied."
    log "=================================================="
}

main "$@"
