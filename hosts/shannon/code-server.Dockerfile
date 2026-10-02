# ---------------------------------------------------------------------------
# lab-code-server — Coder's code-server (linuxserver packaging) + docker CLI.
#
# The docker CLI is added so the in-IDE terminal can drive the mounted Colima
# docker socket (docker ps / logs) and register remote SSH contexts for the
# other lab nodes:
#   docker context create spark --docker "host=ssh://labadmin@192.168.0.163"
#   docker context create fermi --docker "host=ssh://labadmin@192.168.0.148"
# No daemon is started in the container — the CLI talks to the mounted
# /var/run/docker.sock (local Colima daemon) or over SSH contexts.
# ---------------------------------------------------------------------------
FROM linuxserver/code-server:latest

RUN apt-get update \
 && apt-get install -y --no-install-recommends docker.io ca-certificates \
 && rm -rf /var/lib/apt/lists/*
