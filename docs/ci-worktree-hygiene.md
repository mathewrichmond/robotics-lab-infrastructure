# Git Worktree Hygiene — Agent Threads on Shared Checkouts

**Policy: every agent thread works in its own git worktree, and removes it as
soon as its branch is pushed.** This prevents the classic multi-agent failure:
several threads fighting over one checkout's single branch slot (one thread's
`git checkout`/stash/commit yanks the branch out from under another's
uncommitted work).

Helper script: [`scripts/git-worktree.sh`](../scripts/git-worktree.sh) —
`create`, `cleanup`, `prune`, `list`. Human contributors should follow the
same rules; the script works from any clone of this repo.

## Why worktrees, not branches-in-place

A checkout can hold only one branch. Topic *branches* alone don't isolate
threads when they share a checkout directory. A worktree gives each thread its
own working directory bound to the same `.git` object store, so threads can be
on different branches simultaneously with zero interference. Worktrees live in
a sibling directory **outside** the checkout (`../<repo>.worktrees/`) so
editors/VS Code don't index them as part of the main workspace.

## Lifecycle

```
create → edit + commit → push → PR → cleanup   (total window: one task)
```

1. **Create** (at task start):

   ```bash
   scripts/git-worktree.sh create feat/my-change
   # → ../robotics-lab-infrastructure.worktrees/feat-my-change  (branch off origin/main)
   ```

   Refuses if the branch is already checked out somewhere or the path exists.

2. **Work** inside the worktree directory only. Never `git checkout` a
   different branch in the main checkout for agent work.

3. **Push** from the worktree: `git push -u origin <branch>`, open the PR.

4. **Cleanup — immediately after the push** (the PR tracks the remote branch;
   nothing local is needed anymore):

   ```bash
   scripts/git-worktree.sh cleanup feat/my-change
   # removes the worktree + local branch; refuses if anything is unpushed/dirty
   ```

5. **Stale sweeps** — run `scripts/git-worktree.sh prune` at session start (or
   before creating a worktree) if you suspect leftovers from a crashed
   session. It only removes worktrees whose branch is gone on origin **and**
   whose tree is clean; dirty ones are reported and skipped.

## Recovery from a collision

If you find the main checkout on a branch you didn't choose:

```bash
scripts/git-worktree.sh list        # who holds what, dirty flags
git -C <main-checkout> status       # don't stash/reset someone else's work
```

Do **not** `git checkout main` in the main checkout while another thread has
uncommitted work there — ask the user. Once the colliding thread pushes, run
`cleanup` on its branch; for orphaned worktrees use `prune`.

## Per-interface rules

The three supported inference surfaces have different execution contexts:

| Interface | Worktree policy |
|---|---|
| **VS Code / Copilot (dev host, macOS/Linux)** | **Full worktree workflow.** At task start run `git-worktree.sh create <topic-branch>` and do all edits there; `cleanup` immediately after `git push -u origin <branch>`. The main checkout stays on `main` and is only used by the script itself. `prune` stale worktrees at session start if `list` shows leftovers. |
| **OpenHands (oppy container)** | **Do not create worktrees.** Its repo (`/home/user/lab-repo`) is a live bind mount of the dev-host clone: a worktree created inside the container would put its working tree on *oppy's* filesystem (inside the container's volume), split from the `.git` metadata on the dev host — broken and invisible to other threads. Instead: work directly on a topic branch in the bind, but (a) run `git worktree list` / `git status` first and never `checkout` over a branch another session holds, (b) commit and push in one tight edit→push window, (c) never leave the bind on a topic branch when done — return it to `main` if you started it, and never touch branches you didn't create. |
| **Open WebUI (chat)** | **N/A.** Chat/analysis only — it cannot edit, push, or deploy. Route code-change requests to VS Code/Copilot or OpenHands; do not attempt repo work here. |

> The OpenHands caveat exists because its clone (`/home/labadmin/src/...` on
> oppy, ansible-converged) and its bind-mounted twin are on different
> filesystems. Worktrees only make sense where one filesystem backs both the
> `.git` dir and the working tree — i.e. the dev host.

## Rules of thumb

- One thread = one worktree = one topic branch. No exceptions for "quick"
  edits in the shared checkout — that's exactly what causes collisions.
- The worktree's life is **edit → push**; anything longer means the branch
  needs rework, not that the worktree stays.
- Never delete a worktree with unpushed commits (`cleanup` guards this; don't
  `rm -rf` around it — use `git worktree remove` / `prune`).
- `*.worktrees/` is gitignored so a misconfigured root inside the checkout can
  never be staged.