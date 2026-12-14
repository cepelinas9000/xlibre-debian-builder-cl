#!/bin/bash
#
# setup-worktrees.sh
#
# One root git repo tracks debian-meta/ (all control files, one .git).
# Upstream sources are independent repositories in git-repos/<pkg>/.
# workspace/ holds disposable git worktrees, one per (pkg, branch).
#
# For every debian-meta/<pkg>/ that has a debian/ directory:
#   * read debian-meta/<pkg>/releases.conf (or default to HEAD)
#   * resolve the branch — local, origin/, or any remote-tracking ref —
#     so 'release/25.1' works even when only origin/release/25.1 exists
#   * create workspace/<pkg>/<slug>/ as a git worktree of git-repos/<pkg>
#   * replace its debian/ with a RELATIVE symlink farm:
#       - primary branch → debian-meta/<pkg>/debian/*
#       - other branches → debian-meta/<pkg>/branches/<branch>/*  (overrides)
#                          then debian-meta/<pkg>/debian/*       (shared)
#   * for non-primary branches, bootstrap
#       debian-meta/<pkg>/branches/<branch>/changelog
#     from the branch's latest upstream tag the first time only.
#     That file is tracked by the root .git; you must `git add` it.
#
# Propagation of primary → branches:
#   * Edits to existing files          → instant (symlinks, no re-run)
#   * Added / removed files in debian/ → re-run with REFRESH=1
#   * New branches in releases.conf    → normal run
#
# Env:
#   FETCH=1     git fetch --all --tags --prune in each upstream repo
#   REFRESH=1   rebuild symlink farms only; don't touch git worktrees
#   UPDATE=1    hard-reset existing worktrees to the branch tip
#   FORCE=1     overwrite upstream-tracked debian/ files we don't replace
#   DRY_RUN=1   print what would be done, touch nothing
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_META="${DEBIAN_META:-$SCRIPT_DIR/debian-meta}"
GIT_REPOS="${GIT_REPOS:-$SCRIPT_DIR/git-repos}"
WORKSPACE="${WORKSPACE:-$SCRIPT_DIR/workspace}"

FETCH="${FETCH:-0}"
REFRESH="${REFRESH:-0}"
UPDATE="${UPDATE:-0}"
FORCE="${FORCE:-0}"
DRY_RUN="${DRY_RUN:-0}"

BOOTSTRAPPED=()

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; exit 1; }
run()  { if [[ "$DRY_RUN" == "1" ]]; then echo "DRY-RUN: $*"; else "$@"; fi; }
slug() { printf '%s' "$1" | tr '/' '-'; }

# ---------------------------------------------------------------------------
# resolve_ref <repo_dir> <branch>
#   Returns a fully-qualified ref that names <branch>, preferring local,
#   then origin/, then any remote-tracking ref.  Prints the ref on stdout,
#   exits non-zero if nothing matches.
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
# read_releases <repo>
#   Emits "<branch>|<prefix>|<primary>" lines.
#   | separator (never appears in branch names or tag prefixes).
#   No releases.conf ⇒ single "HEAD||primary" line.
#   No explicit "primary" token ⇒ first branch is primary.
# ---------------------------------------------------------------------------
read_releases() {
    local repo="$1"
    local conf="$DEBIAN_META/$repo/releases.conf"

    if [[ ! -f "$conf" ]]; then
        printf 'HEAD||primary\n'
        return
    fi

    local -a lines=()
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        lines+=("$line")
    done < "$conf"

    local primary_seen=0
    for line in "${lines[@]}"; do
        # shellcheck disable=SC2086
        set -- $line
        [[ "${3-}" == "primary" ]] && primary_seen=1
    done

    local first=1 branch prefix marker
    for line in "${lines[@]}"; do
        # shellcheck disable=SC2086
        set -- $line
        branch="$1"; prefix="${2-}"; marker="${3-}"
        if [[ "$primary_seen" == "1" ]]; then
            if [[ "$marker" == "primary" ]]; then
                printf '%s|%s|primary\n' "$branch" "$prefix"
            else
                printf '%s|%s|\n'        "$branch" "$prefix"
            fi
        else
            if [[ $first -eq 1 ]]; then
                printf '%s|%s|primary\n' "$branch" "$prefix"
                first=0
            else
                printf '%s|%s|\n'        "$branch" "$prefix"
            fi
        fi
    done
}

# ---------------------------------------------------------------------------
# bootstrap_version <repo> <branch> <prefix>
#   Derive a starting Debian version from the branch's latest upstream
#   tag (reachable via resolve_ref, so origin-only branches work too).
# ---------------------------------------------------------------------------
bootstrap_version() {
    local repo="$1" branch="$2" prefix="$3"
    local repo_dir="$GIT_REPOS/$repo"

    [[ -n "$prefix" && -d "$repo_dir" ]] || { echo "0.0.0-1"; return; }

    local ref
    ref=$(resolve_ref "$repo_dir" "$branch") || { echo "0.0.0-1"; return; }

    local tag
    tag=$(git -C "$repo_dir" describe --tags --abbrev=0 \
                                     --match "${prefix}*" "$ref" 2>/dev/null || true)
    [[ -n "$tag" ]] || { echo "0.0.0-1"; return; }

    local v="${tag#${prefix}}"
    v=$(printf '%s' "$v" | sed -E 's/-(rc|alpha|beta|preview|pre)([0-9]*)/~\1\2/gI')
    echo "${v}-1"
}

# ---------------------------------------------------------------------------
# bootstrap_branch_changelog <repo> <branch> <prefix>
#   Create branches/<branch>/changelog if missing.  Idempotent.
# ---------------------------------------------------------------------------
bootstrap_branch_changelog() {
    local repo="$1" branch="$2" prefix="$3"
    local dir="$DEBIAN_META/$repo/branches/$branch"
    local changelog="$dir/changelog"
    local shared_cl="$DEBIAN_META/$repo/debian/changelog"

    [[ -f "$changelog" ]] && return 0

    local source maintainer version
    source=$(dpkg-parsechangelog -l"$shared_cl" -S Source       2>/dev/null || true)
    maintainer=$(dpkg-parsechangelog -l"$shared_cl" -S Maintainer 2>/dev/null || true)
    version=$(bootstrap_version "$repo" "$branch" "$prefix")
    [[ -n "$source"     ]] || source="$repo"
    [[ -n "$maintainer" ]] || maintainer="Unknown Maintainer <unknown@localhost>"

    log "  bootstrap: $changelog ($source $version)"
    BOOTSTRAPPED+=("$changelog")

    [[ "$DRY_RUN" == "1" ]] && { echo "DRY-RUN: write $changelog"; return 0; }

    mkdir -p "$dir"
    {
        printf '%s (%s) UNRELEASED; urgency=medium\n\n' "$source" "$version"
        printf '  * Bootstrap changelog for branch %s.\n\n' "$branch"
        printf ' -- %s  %s\n' "$maintainer" "$(date -R)"
    } > "$changelog"
}

# ---------------------------------------------------------------------------
# populate_debian <repo> <branch> <worktree> <is_primary>
# ---------------------------------------------------------------------------
populate_debian() {
    local repo="$1" branch="$2" worktree="$3" is_primary="$4"
    local shared="$DEBIAN_META/$repo/debian"
    local per_branch="$DEBIAN_META/$repo/branches/$branch"

    [[ -d "$shared" ]] || { warn "$repo: missing $shared"; return 1; }

    # Only refuse to overwrite upstream-tracked debian/ files that we
    # have no replacement for in debian-meta.
    local tracked_file name
    local -a clashes=()
    while IFS= read -r tracked_file; do
        [[ -z "$tracked_file" ]] && continue
        name="${tracked_file#debian/}"
        [[ -e "$shared/$name"     ]] && continue
        [[ -e "$per_branch/$name" ]] && continue
        clashes+=("$tracked_file")
    done < <(git -C "$worktree" ls-files -- debian/ 2>/dev/null || true)

    if [[ ${#clashes[@]} -gt 0 && "$FORCE" != "1" ]]; then
        warn "$repo ($branch): upstream tracks ${#clashes[@]} debian/ file(s) we don't replace:"
        local f
        for f in "${clashes[@]}"; do warn "    $f"; done
        warn "  re-run with FORCE=1 to overwrite, or copy them into debian-meta/$repo/debian/"
        return 1
    fi

    if [[ "$is_primary" != "1" && ! -f "$per_branch/changelog" ]]; then
        warn "$repo ($branch): missing $per_branch/changelog"; return 1
    fi

    if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY-RUN: rm -rf $worktree/debian && mkdir -p $worktree/debian"
    else
        rm -rf "$worktree/debian"
        mkdir -p "$worktree/debian"
    fi

    local f target

    # 1. Per-branch overrides (highest priority).
    if [[ -d "$per_branch" ]]; then
        while IFS= read -r -d '' f; do
            name="$(basename "$f")"
            target="$(realpath --relative-to="$worktree/debian" "$f")"
            run ln -sfn "$target" "$worktree/debian/$name"
        done < <(find "$per_branch" -mindepth 1 -maxdepth 1 -print0)
    fi

    # 2. Shared files fill gaps (skip changelog for non-primary).
    while IFS= read -r -d '' f; do
        name="$(basename "$f")"
        if [[ "$name" == "changelog" && "$is_primary" != "1" ]]; then
            continue
        fi
        [[ -e "$worktree/debian/$name" ]] && continue
        target="$(realpath --relative-to="$worktree/debian" "$f")"
        run ln -sfn "$target" "$worktree/debian/$name"
    done < <(find "$shared" -mindepth 1 -maxdepth 1 -print0)

    # 3. Hide debian/ from git in this worktree.
    if [[ "$DRY_RUN" != "1" ]]; then
        local git_dir exclude
        git_dir=$(git -C "$worktree" rev-parse --absolute-git-dir)
        exclude="$git_dir/info/exclude"
        mkdir -p "$(dirname "$exclude")"
        grep -qx '/debian/' "$exclude" 2>/dev/null \
            || echo '/debian/' >> "$exclude"
    fi

    log "  populated $worktree/debian/ (primary=$is_primary)"
}

# ---------------------------------------------------------------------------
ensure_worktree() {
    local repo="$1" branch="$2"
    local repo_dir="$GIT_REPOS/$repo"
    local wt="$WORKSPACE/$repo/$(slug "$branch")"

    [[ -d "$repo_dir" ]] || { warn "$repo: missing $repo_dir"; return 1; }
    git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1 \
        || { warn "$repo: $repo_dir is not a git repo"; return 1; }

    if [[ "$FETCH" == "1" ]]; then
        run git -C "$repo_dir" fetch --all --tags --prune --quiet \
            || warn "$repo: git fetch failed"
    fi

    if [[ ! -e "$wt" ]]; then
        local ref
        if [[ "$branch" == "HEAD" ]]; then
            ref="HEAD"
        else
            ref=$(resolve_ref "$repo_dir" "$branch") || {
                warn "$repo: branch '$branch' not found (refs/heads, origin/, any remote). Try FETCH=1."
                return 1
            }
        fi
        run git -C "$repo_dir" worktree add --detach --quiet "$wt" "$ref"
        log "  worktree created: $wt (detached at $branch via $ref)"
    elif [[ "$UPDATE" == "1" ]]; then
        local ref
        if [[ "$branch" == "HEAD" ]]; then
            ref=$(git -C "$repo_dir" rev-parse HEAD)
        else
            ref=$(resolve_ref "$repo_dir" "$branch") || {
                warn "$repo: branch '$branch' not found for update"; return 1
            }
        fi
        run git -C "$wt" reset --hard --quiet "$ref"
        log "  worktree updated: $wt -> $branch"
    fi
}

# ---------------------------------------------------------------------------
prune_worktrees() {
    local repo="$1"; shift
    local -a keep=("$@")
    local wt_dir="$WORKSPACE/$repo"
    local repo_dir="$GIT_REPOS/$repo"
    [[ -d "$wt_dir" ]] || return 0

    local d name k keep_this
    for d in "$wt_dir"/*/; do
        [[ -d "$d" ]] || continue
        name="$(basename "$d")"
        keep_this=0
        for k in "${keep[@]}"; do
            [[ "$(slug "$k")" == "$name" ]] && { keep_this=1; break; }
        done
        if [[ "$keep_this" == "0" ]]; then
            log "  pruning stale worktree: $d"
            run git -C "$repo_dir" worktree remove --force "$d" 2>/dev/null \
                || run rm -rf "$d"
        fi
    done
    [[ "$DRY_RUN" != "1" ]] && git -C "$repo_dir" worktree prune 2>/dev/null || true
}

# ---------------------------------------------------------------------------
process_repo() {
    local repo="$1"
    log "========================================================"
    log "Repo: $repo"

    local -a branches=()
    local branch prefix primary is_primary wt
    while IFS='|' read -r branch prefix primary; do
        [[ -z "$branch" ]] && continue
        is_primary=0
        [[ "$primary" == "primary" ]] && is_primary=1
        branches+=("$branch")
        wt="$WORKSPACE/$repo/$(slug "$branch")"

        log "  branch: $branch (primary=$is_primary prefix='$prefix')"

        if [[ "$REFRESH" == "1" ]]; then
            [[ -d "$wt" ]] || { warn "$repo ($branch): no worktree; run without REFRESH=1"; continue; }
        else
            ensure_worktree "$repo" "$branch" \
                || { warn "$repo ($branch): setup failed, continuing"; continue; }
        fi

        if [[ "$is_primary" != "1" ]]; then
            bootstrap_branch_changelog "$repo" "$branch" "$prefix"
        fi
        populate_debian "$repo" "$branch" "$wt" "$is_primary" \
            || warn "$repo ($branch): populate failed, continuing"
    done < <(read_releases "$repo")

    [[ ${#branches[@]} -eq 0 ]] && { warn "$repo: no branches configured"; return 0; }
    log "  branches: ${branches[*]}"

    [[ "$REFRESH" != "1" ]] && prune_worktrees "$repo" "${branches[@]}"
}

# ---------------------------------------------------------------------------
main() {
    [[ -d "$DEBIAN_META" ]] || die "missing $DEBIAN_META"
    [[ -d "$GIT_REPOS"   ]] || die "missing $GIT_REPOS"
    mkdir -p "$WORKSPACE"

    local -a repos=()
    local d
    for d in "$DEBIAN_META"/*/; do
        [[ -d "$d/debian" ]] || continue
        repos+=( "$(basename "$d")" )
    done
    [[ ${#repos[@]} -gt 0 ]] || die "no repos under $DEBIAN_META"
    log "Repos: ${repos[*]}"
    log "REFRESH=$REFRESH  FETCH=$FETCH  UPDATE=$UPDATE  DRY_RUN=$DRY_RUN"

    local repo
    for repo in "${repos[@]}"; do
        process_repo "$repo" || warn "$repo: processing failed, continuing"
    done

    log "========================================================"
    log "Done.  Workspace: $WORKSPACE"

    if [[ ${#BOOTSTRAPPED[@]} -gt 0 ]]; then
        log "New files created under debian-meta/ — commit them to the root .git:"
        local f
        for f in "${BOOTSTRAPPED[@]}"; do
            printf '  git add %s\n' "${f#"$SCRIPT_DIR"/}"
        done
    fi
}

main "$@"
