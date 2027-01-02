# Contributing

This repository is the declarative infrastructure of the robotics lab: Docker
compose stacks, Ansible provisioning, CI/CD workflows, shell tooling, and a
Python MCP gateway server (`mcp/`).

## Ground rules

1. **Never commit directly to `main`.** `main` is protected: all changes land
   through a pull request. Topic branches only.
2. **Every PR must pass CI.** Required checks: `mcp-tests` + `validate`
   (always run) and `validate-composes`, `validate-scripts`, `validate-labctl`
   (when composes/`labctl.sh`/ansible change). Branches must be up to date
   with `main` before merge.
3. **One approving review is required** (from someone other than the PR
   author). The maintainer (`@mathewrichmond`) reviews and merges.
4. **Merging is not "done" for deploy-affecting changes.** Code on `main`
   deploys nothing — the change must be **promoted** to the target node(s) and
   **verified** live. The PR template's definition-of-done checklist covers
   this; see also `.claude/skills/lab-dev-workflow` and
   [docs/ci-dag-deployment.md](docs/ci-dag-deployment.md).

## Workflow

```
worktree → branch → commit → push → PR → CI green → review + approve → merge → (promote → verify)
```

- **Worktrees (required for agents, recommended for humans):** a checkout
  holds one branch at a time, so parallel contributor threads (VS Code/Copilot
  agent sessions, OpenHands) sharing the main checkout collide. Each thread
  works in its own worktree via `scripts/git-worktree.sh` and removes it as
  soon as the branch is pushed. Full policy, lifecycle, and per-interface
  rules: [docs/ci-worktree-hygiene.md](docs/ci-worktree-hygiene.md).
- **Branch naming:** short, descriptive, kebab-case — e.g.
  `fix/upsnap-device-perms`, `feat/mcp-batch-tool`.

## Branch protection & review policy

`main` is protected: **no direct pushes, no deletions, force-pushes**,
everything lands via PR with **strict required status checks**. The required
contexts are JOB names (not workflow-file names) — they can drift when
workflows are renamed:

| Required check | Where it runs |
|---|---|
| `mcp-tests` | `ci-pr-validate.yml` (every PR) |
| `validate` | `ci-pr-validate.yml` (every PR) |

`validate-composes`, `validate-scripts`, `validate-labctl` in
`lifecycle-validate.yml` run on every PR too (path-filtered), but are NOT
required contexts — they only fire when composes/`labctl.sh`/ansible paths
change, and a required context whose workflow skips would block every PR.

Review policy: **0 required approving reviews** with strict status checks.
GitHub cannot express "author may self-merge, contributors need maintainer
approval" — authors can't approve their own PRs and admins can't bypass
required reviews. So the review gate is 0 and the maintainer (repo owner)
reviews contributor PRs as a **process** rule before merging; the enforced
gate is branch → PR → green CI. If outside collaborators are ever added as
write users, revisit this (e.g., CODEOWNERS + 1 review required).

If a workflow or job is renamed, re-point the protection contexts in the
SAME change (a required context no workflow reports blocks every PR — GitHub
waits forever on "Expected — Waiting for status to be reported"):

```sh
cat > /tmp/prot.json <<'JSON'
{"required_status_checks": {"strict": true, "contexts": ["mcp-tests", "validate"]},
 "enforce_admins": false,
 "required_pull_request_reviews": {"dismiss_stale_reviews": true,
   "require_code_owner_reviews": false, "required_approving_review_count": 0},
 "restrictions": null}
JSON
gh api -X PUT repos/<owner>/<repo>/branches/main/protection --input /tmp/prot.json
```

- **Commits:** conventional style — `feat(scope): ...`, `fix(ci): ...`,
  `docs: ...`, `security: ...`.
- **Issues:** use the templates (bug report, feature request, deploy
  incident). Blank issues are disabled. Questions go to
  [Discussions](https://github.com/mathewrichmond/robotics-lab-infrastructure/discussions).
  Security vulnerabilities go through private
  [security advisories](SECURITY.md), never public issues.
- **PRs:** fill in the template checklist. Docs-only PRs say so explicitly;
  code/config PRs track the promote + verify steps.

## Releases

Releases are cut off `main` by tag: push a `vX.Y.Z` annotated tag (or use
**Actions → Release → Run workflow**) and the Release workflow creates a
GitHub Release with auto-generated notes. Cutting a release does NOT deploy
anything — rolling a tagged release out to hosts is the deliberate
**Release deploy** pipeline (`release-deploy.yml`, `scripts/ci-release-deploy.sh`,
MCP `deploy_release`); re-run it with an older tag to roll back. Conventions,
the MCP version flow, and the deploy contract:
[docs/github-release-process.md](docs/github-release-process.md).

## Repo layout (quick map)

| Path | What lives there |
|---|---|
| `hosts/<node>/` | Per-node Docker compose stacks and service configs |
| `scripts/` | Lab tooling — `ci-*.sh` are the promotion/rollback pipeline; `git-worktree.sh` manages per-thread worktrees |
| `.github/workflows/` | CI gates, image builds, Promote (the only deploy path), Release |
| `mcp/` | Lab gateway MCP server (versioned in `mcp/pyproject.toml`) |
| `provisioning/ansible/` | Node bootstrapping and identity (SSSD/Authentik) |
| `deployments/pegs.env` | Per-node deploy mode (`main` or a sha pin) — inert metadata |
| `docs/` | Runbooks and design docs — start with `ci-dag-deployment.md` |

## Secrets

Never commit credentials. Env files (`*.env`) and `secrets/` are gitignored
for a reason; real values live in Vault (shannon) and per-host
`/var/lab/gitops/*.env` files. See `SECURITY.md` for vulnerability reporting.
