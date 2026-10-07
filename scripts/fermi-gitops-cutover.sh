#!/bin/sh
# =============================================================================
# fermi-gitops-cutover.sh — fermi GitOps cutover (run ONCE, as root on fermi):
#   sudo /home/LabAdmin/fermi-gitops-cutover.sh
# -----------------------------------------------------------------------------
# Steps (idempotent):
#   0. snapshot running projects
#   1. bring up the edge-agent project (fermi-agent) — D4 deploy vehicle
#   2. seed /var/lab/gitops/fermi.env from hosts/fermi/.env + D3 alias keys
#      (AWS_SECRET_ACCESS_KEY = MinIO root pw; PGPASSWORD = postgres pw)
#   3. ensure the local workload images exist (GitOps cannot build):
#      fermi-mlflow, fermi-model-dispatcher (built from the clone's contexts),
#      then push them + the minio image to the lab registry
#      (192.168.0.15:5000/lab/*) so the GitOps compose pull can serve them
#   4. stop every OLD workload project (all projects except fermi-agent)
#   5. report final state. NEXT STEP is on shannon (no sudo):
#      bash scripts/gitops-setup.sh fermi   -> arms the fermi-stack workflow;
#      the 60 s auto-update deploys project `fermi-stack` on this host.
# NOTE: step 4 briefly takes down the fermi services (postgres/pgadmin/mariadb/
# minio/mlflow/dispatcher/netdata) for the duration of the first deploy (~1 min).
# =============================================================================
set -eu

CLONE=/home/LabAdmin/robotics-lab-infrastructure
FDIR="$CLONE/hosts/fermi"
cd "$FDIR"

echo "== [0/5] snapshot running projects"
docker ps -a --format '{{.Names}} | {{.Status}} | project={{index .Config.Labels "com.docker.compose.project"}}' | sort

echo "== [1/5] bring up edge-agent project (fermi-agent)"
docker compose -f agent-compose.yml up -d
sleep 10
docker ps --filter name=fermi-portainer-edge-agent --format '{{.Names}} {{.Status}}'

echo "== [2/5] seed /var/lab/gitops/fermi.env (D3 canonical env, 600)"
mkdir -p /var/lab/gitops
cp "$FDIR/.env" /var/lab/gitops/fermi.env
if ! grep -q '^AWS_SECRET_ACCESS_KEY=' /var/lab/gitops/fermi.env; then
    m=$(grep '^MINIO_ROOT_PASSWORD=' "$FDIR/.env" | cut -d= -f2- | tr -d '"')
    [ -n "$m" ] || { echo "ABORT: MINIO_ROOT_PASSWORD not found in $FDIR/.env"; exit 1; }
    printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$m" >> /var/lab/gitops/fermi.env
fi
if ! grep -q '^PGPASSWORD=' /var/lab/gitops/fermi.env; then
    p=$(grep '^POSTGRES_PASSWORD=' "$FDIR/.env" | cut -d= -f2- | tr -d '"')
    [ -n "$p" ] || { echo "ABORT: POSTGRES_PASSWORD not found in $FDIR/.env"; exit 1; }
    printf 'PGPASSWORD=%s\n' "$p" >> /var/lab/gitops/fermi.env
fi
chmod 600 /var/lab/gitops/fermi.env
echo "seeded $(wc -l < /var/lab/gitops/fermi.env) lines"

echo "== [3/5] ensure workload images exist (build if missing), push to lab registry"
# NOTE: docker build (NOT `docker compose build`): the GitOps compose carries
# no `build:` keys on purpose (a GitOps deploy must not invoke BuildKit).
if ! docker images -q fermi-mlflow | grep -q .; then
    echo "building fermi-mlflow ..."
    docker build -f "$FDIR/services/mlflow/Dockerfile" -t fermi-mlflow "$FDIR/services/mlflow"
fi
if ! docker images -q fermi-model-dispatcher | grep -q .; then
    echo "building fermi-model-dispatcher ..."
    docker build -f "$FDIR/services/dispatcher/Dockerfile" -t fermi-model-dispatcher "$FDIR/services/dispatcher"
fi
# The GitOps compose refs all point at the lab registry (192.168.0.15:5000,
# gateway; node daemons carry insecure-registries for it — see
# fermi-registry-insecure.sh / /etc/docker/daemon.json), so the images must be
# there for the `compose pull` that every GitOps redeploy performs.
for img in fermi-mlflow fermi-model-dispatcher; do
    docker tag "$img" "192.168.0.15:5000/lab/$img:latest"
    docker push "192.168.0.15:5000/lab/$img:latest"
done
# minio: pinned as 192.168.0.15:5000/lab/minio in the compose (quay.io/minio
# no longer serves it). Refresh the registry copy from the local image when
# present; otherwise fall back to the registry copy itself.
if docker images -q quay.io/minio/minio | grep -q .; then
    docker tag quay.io/minio/minio:latest 192.168.0.15:5000/lab/minio:latest
    docker push 192.168.0.15:5000/lab/minio:latest
elif ! docker pull 192.168.0.15:5000/lab/minio:latest; then
    echo "ABORT: no minio image on host and no lab/minio in the registry yet"
    exit 1
fi
docker images | grep -E 'fermi-(mlflow|model-dispatcher)|192.168.0.15:5000' || echo "WARN: fermi-* images missing"

echo "== [4/5] stop OLD workload project(s) (all except fermi-agent)"
for p in $(docker ps -a --format '{{index .Config.Labels "com.docker.compose.project"}}' | sort -u); do
    [ "$p" = "fermi-agent" ] && continue
    echo "-- stopping project '$p'"
    for cid in $(docker ps -aq --filter "label=com.docker.compose.project=$p"); do
        docker rm -f "$cid"
    done
    for net in $(docker network ls -q --filter "label=com.docker.compose.project=$p"); do
        docker network rm "$net" 2>/dev/null || true
    done
done

echo "== [5/5] final state"
docker ps -a --format '{{.Names}} | {{.Status}} | project={{index .Config.Labels "com.docker.compose.project"}}' | sort
echo "NEXT (on shannon):  bash scripts/gitops-setup.sh fermi   # arms fermi-stack workflow"
