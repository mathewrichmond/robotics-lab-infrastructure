## What & why

<!-- One-paragraph summary of the change and the motivation. Link the issue it closes: "Closes #123". -->

## Type of change

- [ ] Docs-only (no deploy — merging is the finish line)
- [ ] Code/config change requiring promotion to a node (see below)

## Definition of done checklist

Per `.claude/skills/lab-dev-workflow`: **merging this PR deploys nothing.** A change is done only
when it is live and verified on the target node, or provably a no-deploy change.

- [ ] CI checks green (`ci-pr-validate.yml` always runs; `lifecycle-validate.yml` when composes/`labctl.sh`/ansible change)
- [ ] No direct commits to `main` — this is a topic branch
- [ ] Conventional commit style (`feat(...)`, `fix(ci)`, `docs(...)`, ...)
- [ ] If code/config: **promote** the affected node(s) via the Promote workflow or MCP `deploy_promote`
      (one node at a time; **shannon last** for fleet-wide changes)
- [ ] If code/config: **verify** the promote run is green and services are healthy
      (post-deploy probes / `portainer_containers` / `prometheus_targets`)
- [ ] If code/config: report which node(s) were promoted and the verification evidence
- [ ] If docs-only: state explicitly that no deploy is required

## Notes for reviewers

<!-- Anything unusual: blast radius, rollback plan (`scripts/ci-rollback.sh <node>`), sequencing. -->
