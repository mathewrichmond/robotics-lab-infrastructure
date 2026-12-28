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
branch → commit → PR → CI green → review + approve → merge → (promote → verify)
```

- **Branch naming:** short, descriptive, kebab-case — e.g.
  `fix/upsnap-device-perms`, `feat/mcp-batch-tool`.

## CI check names vs workflow files

Branch protection requires five status-check contexts that are JOB names, not
workflow-file names — they can drift when workflows are renamed:

| Required check | Where it runs |
|---|---|
| `mcp-tests` | `ci-pr-validate.yml` (every PR) |
| `validate` | `ci-pr-validate.yml` (every PR) |
| `validate-composes`, `validate-scripts`, `validate-labctl` | `lifecycle-validate.yml` (every PR; path-filtered on push to `main`) |

If a workflow is renamed or a job renamed, update the branch-protection
contexts in the SAME change:

```sh
gh api -X PUT repos/<owner>/<repo>/branches/main/protection \
  -f required_status_checks='["strict",...]' ...
```

A required context that no workflow ever reports blocks every PR (GitHub
waits forever — "Expected — Waiting for status to be reported"), so when
renaming a workflow or job, re-point the protection contexts in the SAME
change.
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
GitHub Release with auto-generated notes. Conventions and the MCP version
flow: [docs/github-release-process.md](docs/github-release-process.md).

## Repo layout (quick map)

| Path | What lives there |
|---|---|
| `hosts/<node>/` | Per-node Docker compose stacks and service configs |
| `scripts/` | Lab tooling — `ci-*.sh` are the promotion/rollback pipeline |
| `.github/workflows/` | CI gates, image builds, Promote (the only deploy path), Release |
| `mcp/` | Lab gateway MCP server (versioned in `mcp/pyproject.toml`) |
| `provisioning/ansible/` | Node bootstrapping and identity (SSSD/Authentik) |
| `deployments/pegs.env` | Per-node deploy mode (`main` or a sha pin) — inert metadata |
| `docs/` | Runbooks and design docs — start with `ci-dag-deployment.md` |

## Secrets

Never commit credentials. Env files (`*.env`) and `secrets/` are gitignored
for a reason; real values live in Vault (shannon) and per-host
`/var/lab/gitops/*.env` files. See `SECURITY.md` for vulnerability reporting.
