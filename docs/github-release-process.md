# Release

GitHub Releases are cut from `main` by [`.github/workflows/release.yml`](.github/workflows/release.yml).

## Cutting a release

1. Make sure the change you want released is merged to `main`.
2. Tag the commit on `main`:

   ```bash
   git checkout main && git pull
   git tag -a v0.2.1 -m "v0.2.1 — short summary"
   git push origin v0.2.1
   ```

   The tag name must be `vX.Y.Z` (semver). The workflow validates the tag is on
   `main`'s history before creating the release, so tags on feature branches do
   not produce releases.
3. The **Release** workflow fires on the tag push and creates a GitHub Release
   with auto-generated notes (from merged PR titles). Alternatively, run it
   manually: **Actions → Release → Run workflow**, entering the tag name.

## Versioning conventions

- **Repo-wide tags (`vX.Y.Z`)** mark a notable point in the lab infrastructure —
  anything on `main` when the tag is cut is "in" the release.
- **The MCP server** (`mcp/`) versions independently in
  [`mcp/pyproject.toml`](mcp/pyproject.toml). When you bump that version and
  merge, cut a matching repo tag (`v<mcp-version>`) so the release records the
  shipped MCP version — see [docs/mcp-release.md](docs/mcp-release.md) for the
  full MCP release + image-tag flow.
- Semver: patch for fixes, minor for new tools/behavior, major for breaking
  changes (tool renames/removals, auth model changes).

## Releases vs deployments

A GitHub Release is a **record**, not a deploy trigger. Putting code on a host
is always the deliberate promote pipeline
([docs/ci-dag-deployment.md](docs/ci-dag-deployment.md)). Cutting a release
does not promote anything.
