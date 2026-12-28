#!/usr/bin/env bash
# git-worktree.sh — per-thread worktree hygiene for robotics-lab-infrastructure.
#
# A git checkout can hold only one branch at a time. When multiple agent
# threads (VS Code/Copilot sessions, OpenHands) share the main checkout they
# collide: one thread's checkout/stash yanks the branch out from under
# another's uncommitted work. Policy: every thread works in its own worktree,
# and removes it as soon as its branch is pushed.
#
# Usage:
#   git-worktree.sh create <topic-branch>   # worktree off origin/main, new branch
#   git-worktree.sh cleanup  <topic-branch> # remove worktree + local branch (post-push)
#   git-worktree.sh prune                   # sweep stale worktrees (clean + gone upstream)
#   git-worktree.sh list                    # worktrees: branch, push state, dirty flag
#
# Env:
#   WORKTREE_ROOT  override the sibling worktree root
#                  (default: ../<repo-name>.worktrees next to the main checkout)
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
REPO_NAME="$(basename "$REPO_ROOT")"
WORKTREE_ROOT="${WORKTREE_ROOT:-$(dirname "$REPO_ROOT")/${REPO_NAME}.worktrees}"

die() { echo "error: $*" >&2; exit 1; }

slug() { echo "$1" | tr '/' '-'; }

wt_path() { echo "${WORKTREE_ROOT}/$(slug "$1")"; }

# Fail if the topic branch is checked out anywhere (main checkout or a worktree).
branch_in_use() {
  local branch="$1"
  git -C "$REPO_ROOT" worktree list --porcelain \
    | awk -v b="refs/heads/$branch" '$1 == "branch" && $2 == b { print; exit }'
}

cmd_create() {
  local branch="${1:?usage: git-worktree.sh create <topic-branch>}"
  local wt
  wt="$(wt_path "$branch")"

  if [ -n "$(branch_in_use "$branch")" ]; then
    die "branch '$branch' is already checked out; clean it up or pick another name"
  fi
  if [ -e "$wt" ]; then
    die "worktree path already exists: $wt (remove it or pick another branch name)"
  fi

  git -C "$REPO_ROOT" fetch origin main --quiet
  if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$branch"; then
    # Existing local branch: reuse it (e.g. re-creating after a cleanup gap).
    git -C "$REPO_ROOT" worktree add "$wt" "$branch"
  else
    git -C "$REPO_ROOT" worktree add "$wt" -b "$branch" origin/main
  fi
  echo
  echo "Worktree ready: $wt"
  echo "Work there, then: git push -u origin $branch && git-worktree.sh cleanup $branch"
}

cmd_cleanup() {
  local branch="${1:?usage: git-worktree.sh cleanup <topic-branch>}"
  local wt
  wt="$(wt_path "$branch")"

  # Refuse to destroy unpushed work.
  if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "origin/$branch" >/dev/null; then
    die "origin/$branch does not exist — push the branch first (cleanup would orphan commits)"
  fi
  local local_sha remote_sha
  local_sha="$(git -C "$REPO_ROOT" rev-parse "$branch")"
  remote_sha="$(git -C "$REPO_ROOT" rev-parse "origin/$branch")"
  if [ "$local_sha" != "$remote_sha" ]; then
    # Local ahead of origin (origin is an ancestor) would orphan commits.
    # Local diverged is equally unsafe. Only exact match proceeds.
    die "local $branch ($local_sha) != origin/$branch ($remote_sha) — push or reconcile first"
  fi
  if [ -d "$wt" ] && [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    die "worktree $wt has uncommitted changes — commit + push or discard them first"
  fi

  if grep -q "^worktree $wt$" <<< "$(git -C "$REPO_ROOT" worktree list --porcelain)"; then
    git -C "$REPO_ROOT" worktree remove "$wt"
    echo "Removed worktree: $wt"
  else
    echo "Worktree $wt not present (already removed?)"
  fi
  git -C "$REPO_ROOT" branch -D "$branch" >/dev/null
  echo "Deleted local branch: $branch (remote copy on origin is untouched)"
}

cmd_prune() {
  git -C "$REPO_ROOT" worktree prune
  local removed=0
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) wt="${line#worktree }" ;;
      "branch refs/heads/"*)
        branch="${line#branch refs/heads/}"
        [ "$wt" = "$REPO_ROOT" ] && continue
        # Stale = branch is gone on origin AND the worktree is clean.
        if git -C "$REPO_ROOT" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null; then
          continue
        fi
        if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
          echo "SKIP (dirty, branch gone upstream): $wt [$branch]"
          continue
        fi
        echo "PRUNING: $wt [$branch] (branch gone on origin)"
        git -C "$REPO_ROOT" worktree remove --force "$wt"
        git -C "$REPO_ROOT" branch -D "$branch" >/dev/null || true
        removed=$((removed + 1))
        ;;
    esac
  done < <(git -C "$REPO_ROOT" worktree list --porcelain)
  echo "Pruned $removed stale worktree(s)."
}

cmd_list() {
  # git --no-pager so external difftools/pagers can't eat the porcelain output.
  # Parse with awk field splitting (no substr offsets) to stay robust.
  git -C "$REPO_ROOT" --no-pager worktree list --porcelain | awk -v main="$REPO_ROOT" '
    function flush(   dirty, tag, cmd) {
      if (wt == "") return
      dirty = ""
      cmd = "git -C \x27" wt "\x27 status --porcelain 2>/dev/null"
      cmd | getline d
      close(cmd)
      if (d != "") dirty = " [dirty]"
      tag = (wt == main) ? "  <- main checkout" : ""
      printf "%s  %-40s%s%s\n", wt, br, dirty, tag
      wt = ""
    }
    $1 == "worktree" { if (wt != "") flush(); wt = $2; br = "?" }
    $1 == "branch" { br = $2; sub(/^refs\/heads\//, "", br) }
    $1 == "detached" { br = "(detached)" }
    /^$/ { flush() }
    END { flush() }'
}

case "${1:-}" in
  create)  shift; cmd_create "$@" ;;
  cleanup) shift; cmd_cleanup "$@" ;;
  prune)   shift; cmd_prune "$@" ;;
  list)    shift; cmd_list "$@" ;;
  *) echo "usage: git-worktree.sh {create|cleanup|prune|list} [branch]" >&2; exit 2 ;;
esac