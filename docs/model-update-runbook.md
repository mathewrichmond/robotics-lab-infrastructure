# Model Update Runbook — vLLM inference nodes

> Canonical process for updating the LLM served by the lab's two vLLM nodes
> (**spark-902f** `192.168.0.163`, GB10/ARM64, primary) and
> (**oppy / "p620"** `192.168.0.17`, ThinkStation P620, RTX 5090 32 GB, secondary).
>
> Design goals (first major model update: **qwen4**, 2026-12-16):
> 1. **Tracked** — every phase is a commit on `main`; GitOps deploys it; the
>    status table below is the single source of truth.
> 2. **Pauseable** — each host has a user gate: nothing moves to the next
>    host or to the cutover until the operator says so.
> 3. **Rollbackable** — rollback at any gate is `git revert` of the model
>    commit on `main` (GitOps redeploys in ~60 s); the previous model's
>    weights + router alias are kept until soak completes.

---

## Rollout topology

```
Fermi NAS (192.168.0.148:/volume1/model-mgr)
   /volume1/model-mgr/weights/<model>/<version>   <- FP8/central weights (NFS)
        |  NFS mount /mnt/nas/model_weights (spark)
spark-902f (GB10)  /mnt/nas/model_weights -> /models (NFS, read-only)
oppy/p620 (5090)   /mnt/nas/model_weights -> /models (NFS, read-only)
                   /opt/oppy-models/weights/<model>/<version>  <- LOCAL NVMe (preferred)
```

Client default model lives in three places (all flipped at cutover):
- **LiteLLM router** (gateway): `hosts/shannon/services/litellm/config.yaml`
  model list + `models` aliases — `llm.robotics-lab.org`.
- **Open WebUI default** on spark (`ui.robotics-lab.org`): its configured
  default model ID (spans to the local vLLM via the router alias).
- **VS Code Copilot chat** via the `litellm-vscode-chat` extension: the
  `litellm-vscode-chat.servers` "LiteLLM" group (`http://192.168.0.15:4000/v1`)
  is the project default; the picker model must be the LiteLLM-provided
  `qwen4` (chatLanguageModels.json). A direct-vLLM server group (e.g.
  "oppy vLLM" → `http://192.168.0.17:8000/v1`) may remain configured as
  BREAK-GLASS ONLY (router down, or reasoning_effort remapper regression):
  it bypasses the router's model aliases, routing policy, and remapper, so
  it must not be the picker default. Stale entries here also bypass auth +
  latency routing — remove any vllm-copilot / retired-model registrations
  (e.g. the old `qwen3.8 on p620` vLLM-Copilot entry).

## Phase 0 — Baseline & pre-checks

- [ ] Repo clean on `main`, synced with GitHub (`git status`, `git pull`).
- [ ] Both nodes' current model passes the probe battery:
      `scripts/model-update/node-probe.sh <model>` on each node
      (models / health / chat / tool-call / metrics — 5/5 PASS).
- [ ] Router baseline probe (sentinel `ROUTER-OK`) from the gateway.
- [ ] Weights for the CURRENT model confirmed present on both hosts
      (NFS dirs + oppy local NVMe dir) — these stay for rollback.
- [ ] Disk headroom: Fermi export (77 T), oppy NVMe (713 G free as of 2026-12-16).
- [ ] Record baseline numbers (tokens/s, latency) — reuse
      `scripts/model-update/.test-sentinel.sh` output where present.

## Phase 1 — Download & verify weights

For each checkpoint:

- [ ] Choose the repo + quantization per host:
      - spark (GB10, 121 GB unified): **FP8** (GPU-resident 39.7 GB for
        qwen4-class; host RAM needs the N-gram table offload).
      - oppy (5090, 32 GB discrete): **NVFP4** checkpoint (the only
        qwen4-class format that fits 32 GB at long context).
- [ ] Download on the consuming host directly (both have internet egress;
      no lab HF token — anonymous rate limits apply, plan for hours):
      - FP8  → `hf download <repo>-FP8 --local-dir /mnt/nas/model_weights/weights/<model>/<version>`
        (writes straight to the Fermi NFS export — spark mounts it, no copy).
      - NVFP4 → `scripts/model-update/qwen4-dl-nvfp4.sh` on oppy
        (curl-based; oppy has no pip). Idempotent/resumable (`-C -`).
      - **If a host's egress is throttled** (e.g. oppy's overheating-switch
        path): download the checkpoint on the fast-egress host (spark) into
        the Fermi NFS export, then relay it to the consuming host over the
        100 GbE DAC with `scripts/model-update/qwen4-relay-nvfp4.sh` (tar
        stream spark→oppy, atomic swap into the serving path). Verify the
        relay is byte-exact (file count + byte total + 0 partials).
- [ ] **Verify before anything else**: file count, total size, no
      `.part`/failed files; record per-file checksums in the manifest
      section at the bottom of this doc.
- [ ] Pre-pull the serving image on both nodes (independent of weights):
      `docker pull vllm/vllm-openai:<image-tag>` — record the digest
      (see manifest) and pin it in compose the same day.

Gate: weights verified on both hosts. (Downloads may complete on schedule;
host testing can start as soon as THAT host's weights + image are ready.)

## Phase 2 — Host test (one host at a time, gated)

Per host, ONE commit merged to `main`, then **promote that host** (merging
deploys nothing — see [ci-dag-deployment.md](ci-dag-deployment.md)):

- [ ] Compose changes for that host only: image pin (digest),
      `VLLM_MODEL_NAME` (or extra-models entry), model-specific env
      (parsers, speculative config, KV dtype, gpu-mem-util, max-model-len),
      entrypoint additions (e.g. `VLLM_EXTRA_ARGS` pass-through).
- [ ] First start needs `VLLM_ENGINE_READY_TIMEOUT_S=3600` (FlashInfer
      JIT-compile can exceed the 600 s default — documented in the vLLM
      recipe "Known issues").
- [ ] `node-probe.sh <new-model>` → 5/5 PASS.
- [ ] Comparison battery vs baseline: latency (short/long context),
      tool-calling, reasoning, long-context quality. **Record numbers.**
- [ ] **OPERATOR GATE — pause here.** Operator reviews results; only then
      the next host proceeds. A failed gate = `git revert` this commit on
      `main`; GitOps redeploys the previous model in ~60 s.

## Phase 3 — Cutover (operator gate)

All hosts green:

- [ ] Router: add/flip the alias + default model in
      `hosts/shannon/services/litellm/config.yaml` (keep the old model's
      alias for rollback).
- [ ] Open WebUI: default model → new model ID.
- [ ] Re-run the router probe (sentinel `ROUTER-OK`) end-to-end.
- [ ] **OPERATOR GATE.** Then: 48 h soak with the old model still served
      alongside (multi-model entrypoint keeps both loaded — no extra
      process, shared engine). After soak: drop the old alias (commit),
      optionally delete the old weights from NFS/NVMe.

## Phase 4 — Close-out

- [ ] Update this doc's status table + `docs/scaling-inference-nodes.md`.
- [ ] Repo memory note (verified values: image digest, env, probes).
- [ ] Retire the old weights only after soak + a successful revert-drill
      (revert commit must still deploy the old model).

---

## Status — qwen4 rollout (first major model update, opened 2026-12-16)

| Phase | Step | Status |
|---|---|---|
| 0 | Baseline probes (spark, oppy, router) | ✅ 5/5 PASS both nodes (2026-12-16) |
| 1 | Download FP8 → Fermi NFS `qwen4/fp8-v2026-12` | ✅ done 2026-12-16 (spark egress, `hf download`; 54 files / 60.2 GB, 0 incomplete) |
| 1 | Download NVFP4 → oppy NVMe `qwen4/nvfp4-v2026-12` | ✅ done 2026-12-16 (spark egress → Fermi NFS, relayed to oppy NVMe over 100 GbE DAC; 84 files / 46.9 GB, byte-exact) |
| 1 | Pre-pull `vllm/vllm-openai:qwen4` (both nodes) | ✅ spark (arm64, image `b20a53a612d5`, 26.7 GB); ✅ oppy (amd64, image `63a160daa7b2`, 35 GB) — both nodes' `RepoDigests` match the current tag list digest `63a160da…` (tag re-pushed upstream 2026-12-16; see image notes) |
| 2 | spark → qwen4 (FP8, `kv-cache-dtype fp8`, gate) | ✅ GATE PASSED 2026-12-17 — spark serves `qwen4` (fp8-v2026-12): probe battery 5/5 (2026-12-16, from the gateway), MTP spec-decode ~52% acceptance, ~22 tok/s, zero errored requests. (Transient mis-scoped rollback to qwen3.8 on 2026-12-17, reverted same day — see commit history; spark re-deployed to qwen4.) |
| 2 | oppy → qwen4 (NVFP4, `modelopt` loader, gate) | ✅ GATE PASSED 2026-12-17 — oppy serves `qwen4` NVFP4 (nvfp4-v2026-12): probe battery 4/4 (metrics blip transient; `/metrics` 200 on recheck), decode ~640 tok/s vs spark's ~35–45, cold start ~6 min, host RSS ~6 GiB. Two findings baked into compose: PLE table needs engram `disk_offload` (single 19.07 GiB pin exceeds this box's 16–18 GiB `cuMemHostAlloc` ceiling) and `--max-model-len` is pinned to **98304** (omitting it does NOT auto-fit; 256K never fit this card for qwen4). Commits 2779120 → 09393a4; full postmortem: [qwen4-oppy-fit-and-kv-compat.md](qwen4-oppy-fit-and-kv-compat.md) §6 |
| 3 | Router + WebUI cutover (gate) | ✅ 2026-12-17 — router `qwen4` lane now pools **both** nodes (oppy NVFP4 PREFERRED + spark FP8); dead `qwen3.8` lane retired in the same config change. Live gateway config syncs via `router-sync.sh` on shannon (or the 15-min LaunchDaemon) |
| 4 | Soak + close-out | 🚧 started 2026-12-17 — bounded stability watch running post-cutover; soak continues |

### Weight manifest (fill in as downloads complete)

| Checkpoint | Repo | Host path | Files | Size | Checksums |
|---|---|---|---|---|---|
| qwen4 FP8 | `Qwen/Qwen4-35B-A3B-FP8` | `/mnt/nas/model_weights/weights/qwen4/fp8-v2026-12` (spark NFS = Fermi export) | 54 (33 shards + 5 `tokenizer-compat/`) | 60.2 GB (60,201,813,176 B) | `sha256(config.json)=fd8c8182b75563f5`; 0 incomplete / 0 `.part`. Dir also holds an ignorable `.cache/huggingface/` artifact tree from `hf download`. |
| qwen4 NVFP4 | `nvidia/Qwen4-35B-A3B-NVFP4` | `/opt/oppy-models/weights/qwen4/nvfp4-v2026-12` (oppy NVMe; source on Fermi NFS) | 84 | 46.9 GB (46,920,561,403 B) | `sha256(config.json)=1066b73057d266cc`; **byte-exact** NFS→NVMe relay (84/84 files, identical byte total, 0 partials). |

### Serving image (recorded 2026-12-16)

`vllm/vllm-openai:qwen4` — multi-arch (digests recorded 2026-12-16):

- arm64 (spark):  `sha256:d835af2c76ac370346ada7d8e8e61152fbf0a401b03f7732be3039fb49951d67` (image `b20a53a612d5`, present on spark)
- amd64 (oppy):   `sha256:5db74326d369be645e368454e81e0fd46e5bc0b383996254838bd776ebcd88ae` (as first recorded)
- **2026-12-16 (later): upstream re-pushed the tag** — the per-platform digests
  recorded that morning (`d835af2c…` arm64 / `5db74326…` amd64) are gone. The
  `qwen4` tag's manifest LIST is now `sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286`; both nodes' local `RepoDigests` match it (spark arm64 → image `b20a53a612d5` 26.7 GB; oppy amd64 → image `63a160daa7b2` 35 GB). Compose pins use `vllm/vllm-openai:qwen4@sha256:63a160da…` (the list digest; each host resolves its own platform manifest, so no re-pull is needed on either node).

### qwen4 engine notes (from the official vLLM recipe, 2026-12-16)

- Architecture: hybrid linear+sparse attention, native 1M context, MTP
  spec-decoding (3 draft tokens), N-gram table (~20 GB) offloaded to host RAM.
- Common flags: `--trust-remote-code --enable-prefix-caching
  --disable-flashinfer-autotune --enable-auto-tool-choice
  --tool-call-parser qwen4 --reasoning-parser qwen4
  --speculative-config '{"method":"mtp","num_speculative_tokens":3,
  "index_share_for_mtp_iteration":true}'` + env `VLLM_USE_RUST_FRONTEND=1`.
- **spark (GB10)**: `--kv-cache-dtype fp8` (NVFP4 KV needs a nightly build
  the `qwen4` image does not have on SM121), `--gpu-memory-utilization 0.75`
  (shared GPU/CPU memory).
- **oppy (5090)**: NVFP4 checkpoint + `modelopt` loader; watch the
  `--max-model-len auto` log line for the fitted window.
- First start: `VLLM_ENGINE_READY_TIMEOUT_S=3600`.
- Entrypoint gaps to close in Phase 2 commits: `--attention-config.indexer_kv_dtype fp8`,
  `--enable-prefix-caching`, `--disable-flashinfer-autotune` (add a
  `VLLM_EXTRA_ARGS` pass-through to both host entrypoints).

## Rollback (any gate)

```
# roll the node back to its previous peg (previous value in pegs.env history)
scripts/ci-rollback.sh spark --dry-run   # preview
scripts/ci-rollback.sh spark             # repin + redeploy + alert issue
# or target an exact sha: scripts/ci-rollback.sh spark --to <sha>
# verify: node-probe.sh <old-model> on the affected node
```

Weights are only deleted in Phase 4, so a revert always has bytes to load.

---

## Router auto-sync (optional automation)

`scripts/model-update/litellm-model-sync.py` keeps the gateway router's model
list in lockstep with what the vLLM nodes actually serve, so new models (and
rollbacks) show up in every router client — VS Code's LiteLLM extension,
OpenHands, Open WebUI — without a hand-edited `config.yaml` commit +
redeploy.

The router runs in **file-config, no-database mode** (`/health/readiness`
reports `db "Not connected"`), so its DB-backed model-management API
(`/model/new`, `/model/delete`) cannot persist deployments — the source of
truth is the config file `core_litellm` bind-mounts, reloaded on restart.
The sync therefore manages that file:

* reads each node's live `/v1/models` and maintains a generated
  `lab_router_sync` block (marked `# >>>`/`# <<<` comments, entries tagged
  `model_info.lab_router_sync: true`) inside the target config's
  `model_list:` — one deployment per (model, node) currently served.
* Hand-managed model names (e.g. `qwen3.8` and the
  `qwen4` rollout lane) are **authoritative**: the block never duplicates a
  model the operator already manages, so operator routing intent (oppy-
  preferred, dual-node pools, per-alias timeouts) always wins.
* An unreachable node can never shrink the model list: a down node's last
  known managed entries are kept until it answers again.
* The target file is rewritten atomically and `core_litellm` is restarted
  ONLY when the block actually changed — steady state is a no-op.
* `--status` is read-only; `--apply` executes (key-free — the sync only
  ever writes the config; the master key is used solely for the live
  model table). Stdlib-only Python 3.

shannon layout: the repo clone is `/Users/labadmin/robotics-lab-infrastructure`
(source of truth); `~/gateway-stack` is the Colima compose dir (NOT a git
repo) whose `services/litellm/config.yaml` `core_litellm` bind-mounts and
whose `.env` holds `LITELLM_MASTER_KEY`.

```sh
# on shannon (as labadmin): pull the repo, deploy the hand-managed config
# when it changed, regenerate the managed model block, restart the router
# container only if the file changed, print the resulting model list — and
# install the 15-min LaunchDaemon:
cd /Users/labadmin/robotics-lab-infrastructure && \
  INSTALL_SCHEDULE=1 ./scripts/model-update/router-sync.sh
# without the schedule, just omit INSTALL_SCHEDULE; read-only overview:
LITELLM_CONFIG_TARGET=~/gateway-stack/services/litellm/config.yaml \
python3 /Users/labadmin/robotics-lab-infrastructure/scripts/model-update/litellm-model-sync.py --status
```
The LaunchDaemon (`hosts/shannon/launchd/com.shannon.router-model-sync.plist`)
re-runs the live-model tracking every 15 min (never a git pull or the
hand-managed deploy — those stay explicit via `router-sync.sh`), writes the
managed block from the repo clone's script, and restarts the container only
on an actual block change; session-independent like the other system
daemons; logs in `~/gateway-stack/logs/router-model-sync.log`. It reads the
master key from `~/gateway-stack/.env` via `LITELLM_ENV_FILE`, so no key
lives in the plist.
