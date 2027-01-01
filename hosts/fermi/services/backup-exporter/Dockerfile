# =============================================================================
# Backup Freshness Exporter — minimal python runtime image
# -----------------------------------------------------------------------------
# Runs scripts/backup-freshness-exporter.py (stdlib-only, no pip deps) serving
# lab_backup_* metrics on :19998 from the sink manifests bind-mounted at
# /volume1/lab-backups (see hosts/fermi/docker-compose.yml).
#
# Build context is the repo ROOT (manifest: context=.) so this Dockerfile can
# COPY scripts/backup-freshness-exporter.py directly. The baked copy is only
# a first-boot/testing fallback — the compose bind mount shadows it at
# runtime with the role-deployed copy (/var/backups/
# backup-freshness-exporter.py), so metrics changes never need a rebuild.
#
# Built by ci-build-images.sh (ci/images.manifest: local|fermi-backup-
# exporter) on shannon and pushed to the lab registry (D11: every GitOps
# image ref must be LAN-served; fermi cannot reach Docker Hub reliably).
# =============================================================================

FROM python:3.12-alpine

# Staged into the build context by ci-build-images.sh before `docker build`
# (source of truth: scripts/backup-freshness-exporter.py in the repo root).
COPY backup-freshness-exporter.py /var/backups/backup-freshness-exporter.py
RUN chmod 0755 /var/backups/backup-freshness-exporter.py

EXPOSE 19998

CMD ["python", "/var/backups/backup-freshness-exporter.py", "--serve"]