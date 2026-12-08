#!/usr/bin/env bash
set -euo pipefail
# Prevent Git Bash / MSYS2 on Windows from rewriting `<branch>:<path>` git specs.
export MSYS_NO_PATHCONV=1

# Rebase-friendly fork synchronization script.
#
# Topology:
#   <UPSTREAM_BRANCH> (1:1 fast-forward mirror of <UPSTREAM_REMOTE>/<UPSTREAM_BRANCH>)
#     └── <META_BRANCH> (.fork/ tooling + repo-specific agent rules/conventions)
#           ├── fork/<feature-1>
#           ├── fork/<feature-2>
#           └── ...
#                 └── <INTEGRATION_BRANCH> (rebuilt from <META_BRANCH> + --no-ff merges)

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"
GIT_DIR="$(git rev-parse --git-dir)"
STATE_FILE="$GIT_DIR/fork-sync-state"

# Defaults (can be overridden by .fork/config)
UPSTREAM_REMOTE="upstream"
FORK_REMOTE="origin"
UPSTREAM_BRANCH="master"
META_BRANCH="fork/meta"
INTEGRATION_BRANCH="custom"
MANIFEST_FILE=".fork/manifest.txt"

load_config() {
  local raw=""
  if [ -f ".fork/config" ]; then
    raw="$(cat ".fork/config")"
  elif git show "$META_BRANCH:.fork/config" >/dev/null 2>&1; then
    raw="$(git show "$META_BRANCH:.fork/config")"
  else
    return 0
  fi

  while IFS='=' read -r key val; do
    key="$(printf '%s' "$key" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -z "$key" ] && continue
    case "$key" in
      \#*) continue ;;
    esac
    val="$(printf '%s' "$val" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//;s/^'\''//;s/'\''$//')"
    case "$key" in
      UPSTREAM_REMOTE) UPSTREAM_REMOTE="$val" ;;
      FORK_REMOTE) FORK_REMOTE="$val" ;;
      UPSTREAM_BRANCH) UPSTREAM_BRANCH="$val" ;;
      META_BRANCH) META_BRANCH="$val" ;;
      INTEGRATION_BRANCH) INTEGRATION_BRANCH="$val" ;;
      MANIFEST_FILE) MANIFEST_FILE="$val" ;;
    esac
  done <<EOF
$raw
EOF
}

usage() {
  cat <<'EOF'
Usage: git fork-sync [OPTIONS]   (or: bash .fork/sync.sh [OPTIONS])

Synchronize a rebase-friendly fork using the topology:
  master -> fork/meta -> fork/<feature>* -> custom

Options:
  (no flags)          Fetch upstream, fast-forward master, rebase fork/meta and
                      active manifest branches (--onto), rebuild custom.
  --no-fetch          Skip `git fetch` (use local upstream refs or propagate
                      changes made on fork/meta).
  --rebuild-only      Skip fetch and rebases; only rebuild custom from fork/meta
                      and the active manifest branches.
  --push              After a successful sync/rebuild, push master and force-push
                      (--force-with-lease) fork/meta, active branches, and custom.
  --continue          Resume an interrupted sync after resolving a conflict and
                      finishing `git rebase --continue` or `git merge --continue`.
  --abort             Clear saved sync state after aborting a conflicted git op.
  --status            Show fork topology, branch lag, and untracked fork/* branches.
  --new <name>        Create a new feature branch fork/<name> from fork/meta.
  --pr <branch>       Build a clean upstream PR branch pr/<name> above master
                      (excluding fork/meta commits).
  -h, --help          Show this help message.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

git_op_in_progress() {
  [ -d "$GIT_DIR/rebase-merge" ] || [ -d "$GIT_DIR/rebase-apply" ] || [ -f "$GIT_DIR/MERGE_HEAD" ] || [ -f "$GIT_DIR/CHERRY_PICK_HEAD" ]
}

assert_clean_worktree() {
  if git_op_in_progress; then
    die "A git rebase/merge/cherry-pick is currently in progress. Finish or abort it first."
  fi
  if [ -n "$(git status --porcelain)" ]; then
    die "Working tree is not clean. Commit or stash your changes before running fork-sync."
  fi
}

branch_exists() {
  git show-ref --verify --quiet "refs/heads/$1"
}

read_manifest() {
  local raw=""
  if git show "$META_BRANCH:$MANIFEST_FILE" >/dev/null 2>&1; then
    raw="$(git show "$META_BRANCH:$MANIFEST_FILE")"
  elif [ -f "$MANIFEST_FILE" ]; then
    raw="$(cat "$MANIFEST_FILE")"
  else
    return 0
  fi

  while IFS= read -r line; do
    line="$(printf '%s' "$line" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -z "$line" ] && continue
    case "$line" in
      \#*) continue ;;
    esac
    printf '%s\n' "$line"
  done <<EOF
$raw
EOF
}

save_state() {
  cat > "$STATE_FILE" <<EOF
OLD_META=$OLD_META
PHASE=$PHASE
DO_PUSH=$DO_PUSH
EOF
}

load_state() {
  [ -f "$STATE_FILE" ] || die "No saved sync state found. Nothing to continue."
  while IFS='=' read -r key val; do
    val="$(printf '%s' "$val" | tr -d '\r')"
    case "$key" in
      OLD_META) OLD_META="$val" ;;
      PHASE) PHASE="$val" ;;
      DO_PUSH) SAVED_PUSH="$val" ;;
    esac
  done < "$STATE_FILE"
}

cmd_status() {
  local current
  current="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --short HEAD)"
  printf 'Current branch : %s\n' "$current"
  if [ -f "$STATE_FILE" ]; then
    printf 'Sync state     : IN PROGRESS (%s)\n' "$STATE_FILE"
  else
    printf 'Sync state     : idle\n'
  fi

  if branch_exists "$UPSTREAM_BRANCH" && git show-ref --verify --quiet "refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"; then
    local counts behind ahead
    counts="$(git rev-list --left-right --count "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH...$UPSTREAM_BRANCH")"
    behind="$(printf '%s' "$counts" | awk '{print $1}')"
    ahead="$(printf '%s' "$counts" | awk '{print $2}')"
    printf '%-15s: behind %s=%s, ahead=%s\n' "$UPSTREAM_BRANCH" "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" "$behind" "$ahead"
  else
    printf '%-15s: missing local branch or remote ref %s/%s\n' "$UPSTREAM_BRANCH" "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH"
  fi

  if branch_exists "$META_BRANCH" && branch_exists "$UPSTREAM_BRANCH"; then
    local counts behind ahead
    counts="$(git rev-list --left-right --count "$UPSTREAM_BRANCH...$META_BRANCH")"
    behind="$(printf '%s' "$counts" | awk '{print $1}')"
    ahead="$(printf '%s' "$counts" | awk '{print $2}')"
    printf '%-15s: +%s commits ahead of %s (behind=%s)\n' "$META_BRANCH" "$ahead" "$UPSTREAM_BRANCH" "$behind"
  else
    printf '%-15s: missing\n' "$META_BRANCH"
  fi

  printf '\nActive manifest branches (%s on %s):\n' "$MANIFEST_FILE" "$META_BRANCH"
  local -a manifest_branches=()
  while IFS= read -r b; do
    [ -n "$b" ] && manifest_branches+=("$b")
  done < <(read_manifest)

  if [ "${#manifest_branches[@]}" -eq 0 ]; then
    printf '  (none)\n'
  else
    local b
    for b in "${manifest_branches[@]}"; do
      if ! branch_exists "$b"; then
        printf '  [MISSING] %s\n' "$b"
        continue
      fi
      local counts behind ahead merged_flag=""
      counts="$(git rev-list --left-right --count "$META_BRANCH...$b")"
      behind="$(printf '%s' "$counts" | awk '{print $1}')"
      ahead="$(printf '%s' "$counts" | awk '{print $2}')"
      if branch_exists "$INTEGRATION_BRANCH" && git merge-base --is-ancestor "$b" "$INTEGRATION_BRANCH"; then
        merged_flag="merged in $INTEGRATION_BRANCH"
      else
        merged_flag="NOT in $INTEGRATION_BRANCH"
      fi
      printf '  %-28s +%s ahead, %s behind %s (%s)\n' "$b" "$ahead" "$behind" "$META_BRANCH" "$merged_flag"
    done
  fi

  # Report any fork/* branches not listed in the manifest
  local -a unlisted=()
  local lb
  while IFS= read -r lb; do
    [ -z "$lb" ] && continue
    [ "$lb" = "$META_BRANCH" ] && continue
    local found=0
    local mb
    for mb in "${manifest_branches[@]}"; do
      if [ "$lb" = "$mb" ]; then
        found=1
        break
      fi
    done
    if [ "$found" -eq 0 ]; then
      unlisted+=("$lb")
    fi
  done < <(git for-each-ref --format='%(refname:short)' 'refs/heads/fork/')

  if [ "${#unlisted[@]}" -gt 0 ]; then
    printf '\nInactive / unlisted fork/* branches:\n'
    for lb in "${unlisted[@]}"; do
      printf '  - %s\n' "$lb"
    done
  fi
}

cmd_new() {
  local name="${1:-}"
  [ -n "$name" ] || die "--new requires a feature name (e.g. git fork-sync --new map-popup)."
  assert_clean_worktree
  branch_exists "$META_BRANCH" || die "Meta branch '$META_BRANCH' does not exist."

  local branch="$name"
  case "$branch" in
    fork/*) ;;
    *) branch="fork/$branch" ;;
  esac
  if branch_exists "$branch"; then
    die "Branch '$branch' already exists."
  fi

  info "Creating '$branch' from '$META_BRANCH'"
  git checkout -b "$branch" "$META_BRANCH"
  printf '\nNext steps:\n'
  printf '  1. Implement your feature with clean, atomic commits on %s.\n' "$branch"
  printf '  2. Add "%s" to %s on %s.\n' "$branch" "$MANIFEST_FILE" "$META_BRANCH"
  printf '  3. Run `git fork-sync --rebuild-only` to include it in %s.\n' "$INTEGRATION_BRANCH"
}

cmd_pr() {
  local branch="${1:-}"
  [ -n "$branch" ] || die "--pr requires a topic branch name (e.g. git fork-sync --pr fork/map-popup)."
  assert_clean_worktree
  branch_exists "$branch" || die "Branch '$branch' does not exist."
  branch_exists "$UPSTREAM_BRANCH" || die "Upstream branch '$UPSTREAM_BRANCH' does not exist."
  branch_exists "$META_BRANCH" || die "Meta branch '$META_BRANCH' does not exist."

  local short="${branch#fork/}"
  local pr_branch="pr/$short"
  local base
  base="$(git merge-base "$META_BRANCH" "$branch")"
  [ -n "$base" ] || die "Could not determine merge-base between '$META_BRANCH' and '$branch'."

  info "Building clean upstream PR branch '$pr_branch' from '$branch' (excluding '$META_BRANCH')"
  git checkout -B "$pr_branch" "$branch"
  if ! git rebase --onto "$UPSTREAM_BRANCH" "$base" "$pr_branch"; then
    printf '\nConflict while stripping %s commits for PR branch %s.\n' "$META_BRANCH" "$pr_branch"
    printf 'Resolve conflicts and run `git rebase --continue`.\n'
    exit 1
  fi

  printf '\nClean PR branch ready: %s\n' "$pr_branch"
  printf 'Verify diff against %s:\n' "$UPSTREAM_BRANCH"
  printf '  git log --oneline %s..%s\n' "$UPSTREAM_BRANCH" "$pr_branch"
  printf 'Push when ready:\n'
  printf '  git push -u %s %s\n' "$FORK_REMOTE" "$pr_branch"
}

cmd_abort() {
  if git_op_in_progress; then
    die "A git rebase/merge is still active. Run 'git rebase --abort' or 'git merge --abort' first, then re-run 'git fork-sync --abort'."
  fi
  if [ -f "$STATE_FILE" ]; then
    rm -f "$STATE_FILE"
    info "Cleared saved fork-sync state."
  else
    info "No saved fork-sync state to clear."
  fi
}

do_push() {
  local -a manifest_branches=("$@")
  info "Pushing '$UPSTREAM_BRANCH' to '$FORK_REMOTE' (fast-forward)"
  git push "$FORK_REMOTE" "$UPSTREAM_BRANCH"

  local -a force_branches=("$META_BRANCH")
  local b
  for b in "${manifest_branches[@]}"; do
    force_branches+=("$b")
  done
  force_branches+=("$INTEGRATION_BRANCH")

  info "Pushing fork branches to '$FORK_REMOTE' (--force-with-lease): ${force_branches[*]}"
  git push --force-with-lease "$FORK_REMOTE" "${force_branches[@]}"
}

run_sync() {
  assert_clean_worktree
  branch_exists "$UPSTREAM_BRANCH" || die "Local upstream mirror branch '$UPSTREAM_BRANCH' does not exist."
  branch_exists "$META_BRANCH" || die "Meta branch '$META_BRANCH' does not exist."

  if [ "$MODE" = "continue" ]; then
    SAVED_PUSH=0
    load_state
    if [ "$PUSH_FLAG_EXPLICIT" -eq 0 ]; then
      DO_PUSH="$SAVED_PUSH"
    fi
    DO_FETCH=0
    info "Resuming fork-sync from phase '$PHASE' (OLD_META=${OLD_META:0:8})"
  else
    if [ -f "$STATE_FILE" ]; then
      die "Previous fork-sync is still in progress ($STATE_FILE). Run 'git fork-sync --continue' or 'git fork-sync --abort'."
    fi
    OLD_META="$(git rev-parse "$META_BRANCH")"
    if [ "$REBUILD_ONLY" -eq 1 ]; then
      PHASE="merge-init"
    else
      PHASE="fetch-and-master"
    fi
    save_state
  fi

  # Phase 1: fetch upstream and fast-forward master
  if [ "$PHASE" = "fetch-and-master" ]; then
    if [ "$DO_FETCH" -eq 1 ]; then
      info "Fetching '$UPSTREAM_REMOTE'..."
      git fetch "$UPSTREAM_REMOTE" --prune
    fi

    if git show-ref --verify --quiet "refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"; then
      info "Fast-forwarding '$UPSTREAM_BRANCH' to '$UPSTREAM_REMOTE/$UPSTREAM_BRANCH'"
      git checkout "$UPSTREAM_BRANCH"
      git merge --ff-only "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
    else
      die "Remote ref '$UPSTREAM_REMOTE/$UPSTREAM_BRANCH' not found. Run without --no-fetch or check your remote."
    fi

    PHASE="rebase-meta"
    save_state
  fi

  # Phase 2: rebase fork/meta onto master
  if [ "$PHASE" = "rebase-meta" ]; then
    if git merge-base --is-ancestor "$UPSTREAM_BRANCH" "$META_BRANCH"; then
      info "'$META_BRANCH' is already based on '$UPSTREAM_BRANCH'"
    else
      info "Rebasing '$META_BRANCH' onto '$UPSTREAM_BRANCH'"
      git checkout "$META_BRANCH"
      if ! git rebase "$UPSTREAM_BRANCH"; then
        printf '\nConflict while rebasing %s onto %s.\n' "$META_BRANCH" "$UPSTREAM_BRANCH"
        printf '1. Resolve conflicts and stage files (git add ...)\n'
        printf '2. Run: git rebase --continue\n'
        printf '3. Resume: git fork-sync --continue\n'
        exit 1
      fi
    fi

    PHASE="rebase-topics"
    save_state
  fi

  # Read canonical active branches from fork/meta
  local -a manifest_branches=()
  local b
  while IFS= read -r b; do
    [ -n "$b" ] && manifest_branches+=("$b")
  done < <(read_manifest)

  # Fail fast if any manifest branch is missing
  for b in "${manifest_branches[@]}"; do
    branch_exists "$b" || die "Branch '$b' listed in '$MANIFEST_FILE' does not exist locally."
  done

  # Phase 3: rebase each topic branch onto fork/meta using --onto
  if [ "$PHASE" = "rebase-topics" ]; then
    if [ "${#manifest_branches[@]}" -eq 0 ]; then
      info "No active topic branches in '$MANIFEST_FILE'"
    else
      for b in "${manifest_branches[@]}"; do
        if git merge-base --is-ancestor "$META_BRANCH" "$b"; then
          printf '  [ok]     %s (already based on %s)\n' "$b" "$META_BRANCH"
          continue
        fi
        local base
        base="$(git merge-base "$OLD_META" "$b")"
        [ -n "$base" ] || die "Could not find merge-base between OLD_META ($OLD_META) and '$b'."
        info "Rebasing '$b' onto '$META_BRANCH' (old base ${base:0:8})"
        if ! git rebase --onto "$META_BRANCH" "$base" "$b"; then
          printf '\nConflict while rebasing %s onto %s.\n' "$b" "$META_BRANCH"
          printf '1. Resolve conflicts and stage files (git add ...)\n'
          printf '2. Run: git rebase --continue\n'
          printf '3. Resume: git fork-sync --continue\n'
          exit 1
        fi
      done
    fi

    PHASE="merge-init"
    save_state
  fi

  # Phase 4: reset custom to fork/meta
  if [ "$PHASE" = "merge-init" ]; then
    info "Rebuilding '$INTEGRATION_BRANCH' from '$META_BRANCH'"
    git checkout -B "$INTEGRATION_BRANCH" "$META_BRANCH"
    PHASE="merge-topics"
    save_state
  fi

  # Phase 5: merge each active topic branch into custom (--no-ff)
  if [ "$PHASE" = "merge-topics" ]; then
    git checkout "$INTEGRATION_BRANCH"
    for b in "${manifest_branches[@]}"; do
      if git merge-base --is-ancestor "$b" HEAD; then
        printf '  [ok]     %s (already included in %s)\n' "$b" "$INTEGRATION_BRANCH"
        continue
      fi
      info "Merging '$b' into '$INTEGRATION_BRANCH'"
      if ! git merge --no-ff --no-edit -m "Merge $b into $INTEGRATION_BRANCH" "$b"; then
        printf '\nConflict while merging %s into %s.\n' "$b" "$INTEGRATION_BRANCH"
        printf 'Tip: if git rerere auto-resolved it, verify with `git diff --cached`.\n'
        printf '1. Resolve any remaining conflicts and stage files (git add ...)\n'
        printf '2. Run: git merge --continue\n'
        printf '3. Resume: git fork-sync --continue\n'
        exit 1
      fi
    done
  fi

  rm -f "$STATE_FILE"
  info "Sync complete! Active branch: '$INTEGRATION_BRANCH'"

  if [ "$DO_PUSH" -eq 1 ]; then
    do_push "${manifest_branches[@]}"
  else
    printf '\nLocal branches updated. Run `git fork-sync --rebuild-only --push` (or push manually) when ready to update %s.\n' "$FORK_REMOTE"
  fi
}

# --- Main ---
load_config

MODE="sync"
DO_FETCH=1
REBUILD_ONLY=0
DO_PUSH=0
PUSH_FLAG_EXPLICIT=0
ARG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-fetch)
      DO_FETCH=0
      shift
      ;;
    --rebuild-only)
      REBUILD_ONLY=1
      DO_FETCH=0
      shift
      ;;
    --push)
      DO_PUSH=1
      PUSH_FLAG_EXPLICIT=1
      shift
      ;;
    --continue)
      MODE="continue"
      shift
      ;;
    --abort)
      MODE="abort"
      shift
      ;;
    --status)
      MODE="status"
      shift
      ;;
    --new)
      MODE="new"
      ARG="${2:-}"
      shift 2 || die "--new requires an argument."
      ;;
    --pr)
      MODE="pr"
      ARG="${2:-}"
      shift 2 || die "--pr requires a branch name."
      ;;
    -h|--help)
      MODE="help"
      shift
      ;;
    *)
      die "Unknown option: $1 (use --help for usage)"
      ;;
  esac
done

case "$MODE" in
  help) usage ;;
  status) cmd_status ;;
  new) cmd_new "$ARG" ;;
  pr) cmd_pr "$ARG" ;;
  abort) cmd_abort ;;
  sync|continue) run_sync ;;
esac
