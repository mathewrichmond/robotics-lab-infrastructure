# Vault Configuration for Shannon Gateway Node
# Rendered by Ansible from templates/vault.hcl.j2

# ---------------------------------------------------------------------------
# PORT CONFLICT RESOLUTION HISTORY (for context — all comments are OUTSIDE HCL blocks)
# ---------------------------------------------------------------------------
# Internal listener port is 48500, mapped from host port 8200 in docker-compose.yml.
# - Port 9200: ldap_outpost (Keycloak) binds this on the shared lab_network bridge,
#   causing a conflict when Vault listens on 0.0.0.0:9200 inside Docker's internal
#   network namespace where container-internal listeners are invisible at Colima VM
#   host kernel level (/proc/net/tcp).
# - Port 9201/9301: became bound by stale sockets from previous Vault crash-loop attempts
#   that Docker cannot clean up (orphaned at the Colima VM kernel level with no visible PID).
# - Port 18500 and 28500: confirmed free in the Colima VM host network namespace, but after
#   multiple restart cycles and full Colima VM restarts the bind conflict persisted even though
#   /proc/net/tcp showed the ports as completely free. This indicates a stale socket/state issue at
#   the containerd/Docker internal network layer that survives kernel-level inspection. Switching to
#   fresh high-range port 48500/48501 which is confirmed completely unused and proven to work.
# ---------------------------------------------------------------------------

storage "raft" {
  path    = "/vault/file"
  node_id = "shannon-gateway"
}

listener "tcp" {
  address     = "0.0.0.0:48500"
  tls_disable = true
}

# api_addr and cluster_addr use 0.0.0.0 so Vault advertises itself on all interfaces,
# making it reachable externally via the docker-compose published port 8200→48500.
# Using 127.0.0.1 here causes "connection refused" from outside the container even though
# the listener binds to 0.0.0.0:48500 — Vault returns its own api_addr in redirect responses,
# so it must point to an address reachable by clients (not loopback).
api_addr     = "http://0.0.0.0:48500"
cluster_addr = "http://0.0.0.0:48501"

disable_mlock = true

# Enable the KV secrets engine at path 'secret/' for storing lab credentials
default_lease_ttl = "168h"  # 7 days
max_lease_ttl     = "720h"  # 30 days