# lab-mcp-server — release & deployment

How the lab MCP server (`mcp/`, container `lab_mcp` on shannon) goes from source change to running production. Keep this file current whenever the pipeline changes.

## Versioning

- The single source of truth for the version is `version = "x.y.z"` in [mcp/pyproject.toml](../mcp/pyproject.toml).
- The server embeds it into `serverInfo.version` (MCP `initialize` response), `GET /health` (`"version"`), and `GET /metrics` (`lab_mcp_info{version="..."}`). Resolution order: `LAB_MCP_VERSION` env override (tests) → installed package metadata → `0.0.0.dev` fallback.
- **Bump the version on every user-visible change.** Semver: patch for fixes, minor for new tools/behavior, major for breaking changes (tool renames/removals, auth model changes).

## Release flow (CI-managed)

1. **Change + tests** — edit `mcp/`, bump the version in `mcp/pyproject.toml`, run `pytest` locally (`pip install -e "mcp[test]"` from repo root, or `pytest` from `mcp/`).
2. **PR** — the `mcp-tests` job in [ci-pr-validate.yml](../.github/workflows/ci-pr-validate.yml) runs the full suite on every PR. Merge after checks pass.
3. **Image build** — the **promote run's** build job
   ([scripts/ci-build-images.sh](../scripts/ci-build-images.sh), shannon runner) sees the changed
   `mcp/` context hash, rebuilds, and pushes **two tags** to the lab registry:
   - `192.168.0.15:5000/lab/lab-mcp-server:v1` — the moving tag the compose references.
   - `192.168.0.15:5000/lab/lab-mcp-server:<version>` — the **immutable** release tag (pushed only when missing; versions are never re-pushed).
   The registry `v1` tag now records *which source built it*, and every released version is permanently recoverable.
4. **Deploy** — promote the **shannon** node (Actions → Promote with node=`shannon`, or
   `scripts/ci-promote.sh shannon` — shannon deploys LAST fleet-wide): the promote's
   redeploy step force-recreates `lab_mcp` from the registry image. Post-deploy
   probes (including `gateway-mcp-health` → `http://localhost:9100/health`) gate the
   run; a failure files a `ci-deployment` alert issue — roll back with
   `scripts/ci-rollback.sh shannon`. (Merging alone deploys nothing.)
5. **Verify** — `curl http://shannon.local:9100/health` shows the new version; `/metrics` shows `lab_mcp_info{version="x.y.z"}`; `whoami` over MCP works.

## GitHub release record

Repo-wide GitHub Releases are cut off `main` by tag (`vX.Y.Z`) via
[.github/workflows/release.yml](../.github/workflows/release.yml) — cutting
the release records it but deploys nothing; rolling it out to hosts is the
separate **Release deploy** pipeline (`release-deploy.yml` / MCP
`deploy_release`). After an MCP change ships (steps 1–5 above), cut a
matching tag `v<mcp-version>` on `main` so the release notes the shipped MCP
version. Full conventions: [docs/github-release-process.md](github-release-process.md).

## Pinned-version rollback

Because every build is also pushed as `<version>`, rollback is a compose edit:

```yaml
# hosts/shannon/docker-compose.yml → lab_mcp.image
image: 192.168.0.15:5000/lab/lab-mcp-server:0.2.0   # instead of :v1
```

Commit + merge the pin, then promote shannon; the redeploy recreates the
container on that exact immutable tag. Return to `:v1` to rejoin the moving
release channel.

## Manual/host deploy path (still supported)

[hosts/shannon/deploy-mcp.sh](../hosts/shannon/deploy-mcp.sh) is the break-glass path: syncs `mcp/` to the build context on shannon, builds, pushes `:v1`, and force-recreates just `lab_mcp` (plus smoke tests). Use it when CI is down or for rapid iteration; finish with a normal CI release so the immutable tag catches up (the semver tag is backfilled automatically on the next build where it's missing).

## Environment facts

- **Writes are enabled in production** (`MCP_ALLOW_WRITES=1` in `~/gateway-stack/.env` → `/var/lab/gitops/shannon.env`). Mutating tools still require role tier (operator/admin) **and** per-call `confirm=true`. See [mcp-auth-model.md](mcp-auth-model.md).
- Runtime config knobs: see the env table in [mcp/README.md](../mcp/README.md).
- Tests never touch lab services — all backends are mocked. Live verification is via `/health` + the post-deploy probes ([ci/probes.yml](../ci/probes.yml)).