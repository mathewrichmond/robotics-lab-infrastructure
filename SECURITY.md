# Security Policy

## Reporting a Vulnerability

Please **do not** open a public issue for security vulnerabilities.

Report them privately via GitHub's [private vulnerability reporting](https://docs.github.com/en/code-security/security-advisories/repository-security-advisories-publishing-a-repository-security-advisory):

1. Open the **Security** tab of this repository.
2. Click **"Report a vulnerability"** to create a private draft advisory visible only to maintainers.

Alternatively, contact the maintainer directly through the lab's internal channels if you have access.

## Scope

This repository contains infrastructure-as-code: Docker compose stacks, Ansible provisioning,
shell tooling, and a Python MCP server (`mcp/`). Security-relevant areas include:

- Secrets handling (Vault, env files, Ansible vault pass) — never commit credentials; see the
  "GitOps Cryptographic & Environment State Protections" section of `.gitignore`.
- The MCP gateway server (`mcp/`) and its role-based auth model (`docs/mcp-auth-model.md`).
- Identity/SSO integration (Authentik, LDAP, SSSD) and the reverse-proxy layer.

## Supported Versions

This is a single-branch (main) infrastructure repository. Fixes are applied to `main` and rolled
out via the promotion pipeline (see `docs/ci-dag-deployment.md`).
