#!/usr/bin/env bash
# =============================================================================
# ci-build-images.sh — CI image build step (runs on the shannon self-hosted
# runner; invoked by .github/workflows/ci-deploy.yml and standalone).
# -----------------------------------------------------------------------------
# Builds every image a CI-managed compose references and pushes it to the lab
# registry (192.168.0.15:5000/lab/*). Two build classes:
#
#   1. LOCALLY BUILT — Dockerfile lives in the repo (mcp/, fermi services).
#      Built with docker build and pushed under lab/*.
#   2. MIRRORED — no Dockerfile; the image is pulled from its documented
#      upstream and re-tagged into the lab registry (D11: every GitOps image
#      ref must be LAN-served). Push only when the target tag is missing from
#      the registry, so normal runs are near-free.
#
# A change detector (ci/images.manifest) decides what to (re)build:
#   - local builds: rebuild when the manifest hash changed OR the registry tag
#     is missing (first run / registry reset)
#   - mirrors: push only when the registry tag is missing
# Manifest: ci/images.manifest — one record per line, "kind|name|context|
# dockerfile|tag|upstream" (see file header for column docs).
#
# Env overrides: LAB_REGISTRY (default 192.168.0.15:5000), DOCKER_CONTEXT
# (default: current docker context — the runner uses Colima).
# Exit: 0 = all images present in the registry, 1 = at least one build/push failed.
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MANIFEST="${MANIFEST:-$REPO_ROOT/ci/images.manifest}"
REGISTRY="${LAB_REGISTRY:-192.168.0.15:5000}"

log()  { echo "[ci-build] $*"; }
fail() { echo "::error::ci-build: $*" >&2; FAILED=1; FAILED_COUNT=$((FAILED_COUNT+1)); }

[[ -f "$MANIFEST" ]] || { echo "missing manifest $MANIFEST" >&2; exit 1; }

# --- registry probe helpers (plain HTTP; registry:2 needs no auth) ----------
registry_has_tag() { # <repo> <tag>
    local repo="$1" tag="$2" code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        "http://$REGISTRY/v2/$repo/manifests/$tag" \
        -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json')
    [[ "$code" == "200" ]]
}

FAILED=0
FAILED_COUNT=0
BUILT=0
SKIPPED=0

# Semver side-tag derivation: if the build context carries a pyproject.toml
# with a PEP 440 version (lab-mcp-server today; docs/mcp-release.md), the
# immutable version tag <context>-<version> is pushed alongside the moving
# manifest tag so every release is recoverable from the registry.
version_tag_for() { # <context-dir> -> version or empty
    local p="$REPO_ROOT/$1/pyproject.toml"
    [[ -f "$p" ]] || return 0
    # POSIX character class instead of \s: works on both GNU and BSD sed.
    grep -m1 '^version' "$p" | sed -n 's/.*= *"\([0-9][0-9.]*\)".*/\1/p'
}

# Hash of everything that feeds a local build (context tree + manifest line).
context_hash() { # <context-dir> -> sha256 of sorted file list + contents
    local ctx="$1"
    if [[ -d "$REPO_ROOT/$ctx" ]]; then
        (cd "$REPO_ROOT" && find "$ctx" -type f \
            -not -path '*/__pycache__/*' -not -path '*/.git/*' -not -name '*.pyc' \
            -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)
    else
        echo "MISSING-CONTEXT"
    fi
}

# State lives OUTSIDE the checkout: Actions creates a fresh workspace per job,
# so an in-repo state file would vanish every run and force full rebuilds.
STATE_FILE="${CI_STATE_FILE:-$HOME/.cache/lab-ci/images.build-state}"
load_state() {
    if [[ -f "$STATE_FILE" ]]; then cat "$STATE_FILE"; else :; fi
}
state_get() { # <key> -> stored hash or empty
    load_state | grep "^$1 " | cut -d' ' -f2- || true
}
save_state() { # <pairs...>: key hash lines
    mkdir -p "$(dirname "$STATE_FILE")"
    : > "$STATE_FILE.tmp"
    for kv in "$@"; do echo "$kv" >> "$STATE_FILE.tmp"; done
    mv "$STATE_FILE.tmp" "$STATE_FILE"
}

NEW_STATE=()
while IFS='|' read -r kind name context dockerfile tag upstream; do
    # skip blanks/comments
    case "$kind" in ''|'#'*) continue ;; esac

    repo="lab/$name"
    ref="$REGISTRY/$repo:$tag"
    semver="$(version_tag_for "$context")"
    semver_ref=""
    [[ "$kind" == "local" && -n "$semver" ]] && semver_ref="$REGISTRY/$repo:$semver"
    built_ok=0

    if [[ "$kind" == "local" ]]; then
        # Pre-stage: copy shared scripts referenced by the Dockerfile into the
        # build context (context stays narrow so context_hash is not repo-wide).
        case "$name" in
            fermi-backup-exporter)
                cp "$REPO_ROOT/scripts/backup-freshness-exporter.py" \
                   "$REPO_ROOT/$context/backup-freshness-exporter.py" ;;
        esac
        h=$(context_hash "$context")
        prev=$(state_get "$name")
        if [[ "$prev" != "$h" ]] || ! registry_has_tag "$repo" "$tag"; then
            # Build/push the moving tag; semver side-tag pushed after (below).
            built_ok=0
            reason="build changed or tag missing"
            if [[ "$prev" != "$h" ]]; then reason="source changed"; fi
            log "BUILD $repo:$tag ($reason)"
            if docker build -t "$ref" -f "$REPO_ROOT/$dockerfile" "$REPO_ROOT/$context" && \
               docker push "$ref"; then
                BUILT=$((BUILT+1))
                NEW_STATE+=("$name $h")
                built_ok=1
            else
                fail "build/push failed for $repo:$tag"
            fi
        else
            log "SKIP  $repo:$tag (unchanged, tag present)"
            SKIPPED=$((SKIPPED+1))
            built_ok=1
        fi
        # Semver side-tag: push the immutable :<version> tag for this source.
        # Only when missing (versions are immutable); backfills an older build
        # after a version bump even when the moving tag was otherwise up to date.
        if [[ -n "$semver_ref" ]] && ! registry_has_tag "$repo" "$semver"; then
            if [[ "$built_ok" == "1" ]]; then
                log "TAG   $repo:$semver (immutable release tag)"
                if docker tag "$ref" "$semver_ref" && docker push "$semver_ref"; then
                    BUILT=$((BUILT+1))
                else
                    fail "semver tag push failed for $repo:$semver"
                fi
            fi
        fi
        # Remove any pre-staged context copy (keep the repo tree clean).
        rm -f "$REPO_ROOT/$context/backup-freshness-exporter.py"
    elif [[ "$kind" == "mirror" ]]; then
        if registry_has_tag "$repo" "$tag"; then
            log "SKIP  $repo:$tag (mirrored tag present)"
            SKIPPED=$((SKIPPED+1))
        else
            log "MIRROR $upstream -> $repo:$tag"
            if docker pull "$upstream" && docker tag "$upstream" "$ref" && docker push "$ref"; then
                BUILT=$((BUILT+1))
            else
                fail "mirror/push failed for $repo:$tag"
            fi
        fi
    else
        fail "unknown manifest kind '$kind' for $name"
    fi
done < "$MANIFEST"

if [[ ${#NEW_STATE[@]} -gt 0 ]]; then
    # merge new hashes into existing state (replace matching keys)
    ALL=( $(load_state) )
    for kv in "${NEW_STATE[@]}"; do
        k="${kv%% *}"; v="${kv#* }"
        replaced=0
        for i in "${!ALL[@]}"; do
            if [[ "${ALL[$i]%% *}" == "$k" ]]; then ALL[$i]="$kv"; replaced=1; break; fi
        done
        [[ $replaced -eq 0 ]] && ALL+=("$kv")
    done
    save_state "${ALL[@]}"
fi

log "done: built/pushed=$BUILT skipped=$SKIPPED failed=$FAILED_COUNT"
exit "$FAILED"