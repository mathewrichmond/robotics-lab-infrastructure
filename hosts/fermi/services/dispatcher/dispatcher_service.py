#!/usr/bin/env python3
"""
Model Dispatcher Service — Closed-Loop AI Pipeline (Hot-Reload Engine)

Listens on port 5050 for MLflow webhook events (`model_version_alias.created`).
For TensorRT models: downloads .engine from MinIO → writes Triton model layout
(`/triton_models/<name>/<version>/model.plan` + `config.pbtxt`) → calls Triton
HTTP API `/v2/repository/models/{name}/load`.

For HF safetensors LLMs: file-drops weights onto Spark's NFS model-mgr export
and pings Spark's vLLM server (operator force-recreates the container to load
the new version — vLLM has no hot-reload API).

For GGUF/LLM models: [RETIRED 2026-09-20] Spark's Ollama engine was removed;
GGUF artifacts are rejected with a clear error so the operator re-exports the
model in HF format.

Environment variables (see fermi/.env.template):
  MLFLOW_TRACKING_URI   — e.g., http://mlflow:5000
  MINIO_ENDPOINT        — e.g., http://192.168.0.148:9000
  MINIO_ROOT_USER       — S3 access key
  MINIO_ROOT_PASSWORD   — S3 secret key
  TRITON_NFS_PATH       — NFS mount path for Triton models (e.g., /volume1/model-mgr/weights)
  SPARK_VLLM_ENDPOINT   — e.g., http://192.168.0.163:8000 (health ping after file-drop)
  SPARK_OLLAMA_ENDPOINT — LEGACY, retired 2026-09-20; leave blank (GGUF path no-ops)
"""

import os
import json
import logging
import traceback
from datetime import datetime, timezone
import requests
from flask import Flask, request, jsonify

# --------------------------------------------------------------------------- #
# Configuration & Logging                                                     #
# --------------------------------------------------------------------------- #
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("model-dispatcher")

app = Flask(__name__)

# Load configuration from environment with sensible defaults
MLFLOW_TRACKING_URI = os.environ.get("MLFLOW_TRACKING_URI", "http://mlflow:5000")
MINIO_ENDPOINT = os.environ.get("MINIO_ENDPOINT", "http://192.168.0.148:9000")
MINIO_ROOT_USER = os.environ.get("MINIO_ROOT_USER", "labadmin")
MINIO_ROOT_PASSWORD = os.environ.get("MINIO_ROOT_PASSWORD", "")
TRITON_NFS_PATH = os.environ.get("TRITON_NFS_PATH", "/volume1/model-mgr/weights")
# LEGACY — Spark's Ollama engine was retired 2026-09-20 (vLLM is the sole LLM
# engine, HF safetensors only). Default is now blank so the GGUF path below
# no-ops with a clear error instead of hitting a dead endpoint.
SPARK_OLLAMA_ENDPOINT = os.environ.get("SPARK_OLLAMA_ENDPOINT", "")

# Triton HTTP API base URL — CROSS-HOST: Fermi (Synology) reaches Spark over the LAN; there is no shared Docker network between hosts, so the service name "triton" does NOT resolve here.
# NOTE: on spark-902f the triton service was re-homed off :8000–8002 to :9000–9002 (vLLM now owns 8000/9005), hence port 9000 below. Override via env if you change either side.
TRITON_HTTP_URL = os.environ.get("TRITON_HTTP_URL", "http://192.168.0.163:9000")

# --- Telemetry feedback loop -------------------------------------------------
# Emits structured JSON events to /var/log/telemetry/ so Vector can ship them.
TELEMETRY_DIR = os.environ.get("TELEMETRY_LOG_DIR", "/var/log/telemetry")


def emit_telemetry(event_type: str, **fields):
    """Write a single-line JSON telemetry event for the Vector shipper to pick up."""
    try:
        os.makedirs(TELEMETRY_DIR, exist_ok=True)
        record = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "event_type": event_type,
            "service": "model-dispatcher",
        }
        record.update(fields)
        log_path = os.path.join(TELEMETRY_DIR, f"{datetime.now().strftime('%Y-%m-%d')}.json")
        with open(log_path, "a") as fh:
            fh.write(json.dumps(record) + "\n")
    except Exception as te:
        logger.warning(f"Failed to emit telemetry for '{event_type}': {te}")


# --------------------------------------------------------------------------- #
# MinIO / S3 Client                                                           #
# --------------------------------------------------------------------------- #
def get_s3_client():
    """Create a boto3-compatible S3 client for MinIO."""
    import boto3

    session = boto3.Session(
        aws_access_key_id=MINIO_ROOT_USER,
        aws_secret_access_key=MINIO_ROOT_PASSWORD,
    )
    return session.client(
        "s3",
        endpoint_url=MINIO_ENDPOINT,
        region_name="us-east-1",  # MinIO default region
        config=boto3.session.Config(signature_version="s3v4"),
    )


def download_model_artifact(model_uri: str) -> bytes:
    """Download a model artifact from the MLflow/MinIO s3://models/ bucket."""
    logger.info(f"Downloading model artifact from {model_uri}")

    # Parse s3://models/<path> URI
    if not model_uri.startswith("s3://"):
        raise ValueError(f"Expected s3:// URI, got: {model_uri}")

    path = model_uri[5:]  # Strip "s3://" prefix
    bucket_name = "models"
    key = path.lstrip("/")

    s3 = get_s3_client()
    response = s3.get_object(Bucket=bucket_name, Key=key)
    data = response["Body"].read()

    logger.info(f"Downloaded {len(data)} bytes from s3://{bucket_name}/{key}")
    return data


# --------------------------------------------------------------------------- #
# Triton Inference Server Hot-Reload                                          #
# --------------------------------------------------------------------------- #
def build_tensorrt_config(model_name: str, input_spec=None, output_spec=None) -> str:
    """
    Build a Triton config.pbtxt for an explicit-mode TensorRT plan model.

    Per-tensor spec shape (all keys optional): {"name": str, "data_type": "TYPE_FP32", "dims": [..]}.
    Defaults keep today's behavior so existing deployments are unaffected; real spatial_planner
    graphs should pass their actual tensor names/shapes via the MLflow event payload.
    Note: dims here describe per-request layout — set max_batch_size accordingly if batching is needed.
    """
    input_spec = {**{"name": "input_tensor", "data_type": "TYPE_FP32", "dims": [3, 224, 224]}, **(input_spec or {})}
    output_spec = {**{"name": "output_tensor", "data_type": "TYPE_FP32", "dims": [1000]}, **(output_spec or {})}

    def _tensor_block(spec) -> str:
        return (
            f"  {{\n"
            f'    name: "{spec["name"]}"\n'
            f'    data_type: {spec["data_type"]}\n'
            f'    dims: [ {", ".join(str(d) for d in spec["dims"])} ]\n'
            f"  }}"
        )

    return (
        f'name: "{model_name}"\n'
        'platform: "tensorrt_plan"\n'
        "max_batch_size: 1\n"
        "input [\n" + _tensor_block(input_spec) + "\n]\n"
        "output [\n" + _tensor_block(output_spec) + "\n]\n"
    )


def reload_triton_model(model_name: str, model_version: int, engine_data: bytes, input_spec=None, output_spec=None):
    """
    Write a TensorRT .engine file to the shared NFS mount in Triton's expected
    layout, then call the Triton HTTP API to atomically load it.

    Layout written:
      /triton_models/<model_name>/<version>/model.plan   (the .engine bytes)
      /triton_models/<model_name>/<version>/config.pbtxt  (inference config)
    """
    model_dir = os.path.join(TRITON_NFS_PATH, model_name, str(model_version))

    # Create directory structure on the shared NFS volume
    plan_path = os.path.join(model_dir, "model.plan")
    os.makedirs(model_dir, exist_ok=True)

    with open(plan_path, "wb") as f:
        f.write(engine_data)
    logger.info(f"Wrote Triton model layout to {plan_path}")

    # Write config.pbtxt for explicit mode loading — tensor specs come from the MLflow event payload when provided; defaults preserve today's ImageNet-shaped behavior so existing deployments are unaffected.
    config_content = build_tensorrt_config(model_name, input_spec=input_spec, output_spec=output_spec)
    config_path = os.path.join(model_dir, "config.pbtxt")
    with open(config_path, "w") as f:
        f.write(config_content)

    # Call Triton HTTP API to hot-reload the model (atomic load via explicit mode)
    load_url = f"{TRITON_HTTP_URL}/v2/repository/models/{model_name}/load"
    response = requests.post(load_url, timeout=30)

    if response.status_code == 200:
        logger.info(f"Triton model '{model_name}' v{model_version} hot-reloaded successfully")
    else:
        logger.error(
            f"Triton load failed for '{model_name}': "
            f"{response.status_code} {response.text}"
        )
        raise RuntimeError(f"Triton API error: {response.status_code}")


# --------------------------------------------------------------------------- #
# vLLM Hot-Reload (HF safetensors LLM Models)                                 #
# --------------------------------------------------------------------------- #
def reload_vllm_model(model_name: str, model_version: int, hf_bytes: bytes):
    """
    Drop Hugging Face format weights into the shared NFS model repo at the versioned layout Spark's vLLM server reads from (/mnt/nas/model_weights/<model>/<version>/).

    NOTE — file-drop only by design: standalone vLLM has no hot-reload API; it loads weights once at startup. After this drop completes, an operator must restart the service on Spark to pick up the new version:
      sudo docker compose -f hosts/spark-902f/docker-compose.yml up -d --force-recreate vllm   (with VLLM_MODEL_NAME pointing at <name>/<version>)
    The optional SPARK_VLLM_ENDPOINT health check below verifies reachability but does NOT trigger a reload.
    """
    model_dir = os.path.join(TRITON_NFS_PATH, model_name, str(model_version))
    plan_path = os.path.join(model_dir, "model.safetensors")
    os.makedirs(model_dir, exist_ok=True)

    with open(plan_path, "wb") as f:
        f.write(hf_bytes)
    logger.info(f"Wrote vLLM weight layout to {plan_path}")

    # Reachability probe only (no reload semantics for standalone vLLM).
    try:
        response = requests.get(f"{SPARK_VLLM_ENDPOINT}/v1/models", timeout=5)
        if response.status_code == 200:
            logger.info("Spark vLLM endpoint reachable — operator must force-recreate the container to load the new version")
        else:
            logger.warning(f"Spark vLLM endpoint returned {response.status_code} during drop; will be available after restart with new weights")
    except requests.RequestException as exc:
        logger.warning(f"Could not reach Spark vLLM at {SPARK_VLLM_ENDPOINT}: {exc}")


# --------------------------------------------------------------------------- #
# GGUF Deployment (RETIRED 2026-09-20)                                        #
# --------------------------------------------------------------------------- #
def reload_ollama_model(model_name: str, gguf_data: bytes):
    """
    [LEGACY — no-op] Spark's Ollama engine was removed; vLLM (OpenAI-compatible,
    :8000) is the sole LLM engine and only consumes HF safetensors weights via
    the file-drop path (reload_vllm_model).

    GGUF artifacts are no longer deployable. We raise so the webhook returns 500
    and emits a webhook_error telemetry event — the operator re-trains/re-exports
    the model in HF format instead. (The legacy SPARK_OLLAMA_ENDPOINT env var is
    intentionally unused.)
    """
    logger.error(
        f"GGUF deployment for '{model_name}' is no longer supported: Spark's Ollama "
        f"engine was retired 2026-09-20 (vLLM is the sole LLM engine, HF weights "
        f"only). Re-export the model as HF safetensors so it routes through the "
        f"vLLM file-drop path."
    )
    raise RuntimeError(
        "ollama engine retired — re-export model as HF safetensors for vLLM"
    )


# --------------------------------------------------------------------------- #
# MLflow Webhook Handler                                                      #
# --------------------------------------------------------------------------- #
def parse_mlflow_event(payload: dict) -> tuple[str, str, int]:
    """
    Extract model name, artifact URI, and version from an MLflow webhook event.

    Expected event type: `model_version_alias.created` or similar.
    Returns (model_name, model_uri, model_version).
    """
    # Navigate the nested JSON structure sent by MLflow webhooks
    event = payload.get("event", "")
    data = payload.get("data", {})

    if "model_version" in data:
        mv = data["model_version"]
        model_name = mv.get("name", "")
        model_uri = mv.get("source", "") or mv.get("artifact_uri", "")
        version_str = mv.get("version", "1")
    else:
        # Fallback for flat payloads
        model_name = payload.get("model_name", data.get("name", ""))
        model_uri = payload.get("model_uri", data.get("source", ""))
        version_str = str(payload.get("version", data.get("version", "1")))

    try:
        model_version = int(version_str)
    except (ValueError, TypeError):
        model_version = 1

    return model_name, model_uri, model_version


# Spark's standalone vLLM server (OpenAI-compatible API). Cross-host: no shared Docker network between Fermi and Spark, hence LAN IP + port 8000. Blank = file-drop only (no reload signal sent).
SPARK_VLLM_ENDPOINT = os.environ.get("SPARK_VLLM_ENDPOINT", "http://192.168.0.163:8000")


def determine_model_type(model_uri: str, model_name: str) -> str:
    """Determine whether the artifact is a TensorRT engine, HF safetensors LLM (vLLM), or GGUF (rejected — Ollama retired 2026-09-20)."""
    uri_l = model_uri.lower()
    if ".engine" in uri_l or "tensorrt" in uri_l:
        return "triton"
    elif ".safetensors" in uri_l or "/hf/" in uri_l or "huggingface" in uri_l:
        # Hugging Face format weights → standalone vLLM server on Spark (NOT Ollama — it only consumes GGUF)
        return "vllm"
    elif ".gguf" in uri_l or "llm" in model_name.lower():
        return "ollama"
    else:
        # Default to Triton for spatial/planner models on this lab
        logger.warning(
            f"Could not determine model type from URI '{model_uri}', defaulting to triton"
        )
        return "triton"


@app.route("/webhook/mlflow", methods=["POST"])
def mlflow_webhook():
    """Handle incoming MLflow webhook events for model version changes."""
    try:
        payload = request.get_json(force=True)
        logger.info(f"Received MLflow webhook: {json.dumps(payload, indent=2)}")

        # Verify the event type is relevant (model_version_alias.created recommended)
        event_type = payload.get("event", "")
        if "model_version" not in json.dumps(payload):
            logger.warning(f"Ignoring non-model-version event: {event_type}")
            emit_telemetry(
                "webhook_ignored",
                reason="no_model_version_in_payload",
                raw_event=event_type,
            )
            return jsonify({"status": "ignored"}), 200

        model_name, model_uri, model_version = parse_mlflow_event(payload)
        logger.info(
            f"Processing deployment for '{model_name}' v{model_version} from {model_uri}"
        )

        # Route to appropriate inference engine based on model type
        model_type = determine_model_type(model_uri, model_name)

        emit_telemetry(
            "webhook_received",
            model_name=model_name,
            model_version=model_version,
            model_uri=model_uri,
            model_type=model_type,
        )

        # Download the artifact from MinIO s3://models/ bucket
        engine_data = download_model_artifact(model_uri)

        if model_type == "triton":
            # Tensor specs (input/output name/type/dims) may be carried on the MLflow event for real spatial_planner graphs; absent → ImageNet defaults preserved.
            data = payload.get("data", {}) or {}
            input_spec = data.get("tensor_input") or payload.get("tensor_input")
            output_spec = data.get("tensor_output") or payload.get("tensor_output")
            reload_triton_model(model_name, model_version, engine_data, input_spec=input_spec, output_spec=output_spec)
        elif model_type == "vllm":
            reload_vllm_model(model_name, model_version, engine_data)
        elif model_type == "ollama":
            reload_ollama_model(model_name, engine_data)
        else:
            raise ValueError(f"Unknown model type: {model_type}")

        logger.info(f"Successfully deployed '{model_name}' v{model_version} to {model_type}")
        emit_telemetry(
            "model_deployed",
            model_name=model_name,
            model_version=model_version,
            engine=model_type,
        )
        return jsonify({
            "status": "deployed",
            "model": model_name,
            "version": model_version,
            "engine": model_type,
        }), 200

    except Exception as e:
        logger.error(f"Webhook processing failed: {e}", exc_info=True)
        emit_telemetry(
            "webhook_error",
            error=str(e),
            traceback=traceback.format_exc(),
        )
        return jsonify({"status": "error", "message": str(e)}), 500


@app.route("/healthz", methods=["GET"])
def health_check():
    """Simple health check endpoint for Docker compose healthcheck."""
    return jsonify({"status": "healthy"}), 200


def main():
    """Entry point for the model dispatcher service."""
    port = int(os.environ.get("DISPATCHER_PORT", 5050))
    logger.info(f"Model Dispatcher starting on port {port}")
    emit_telemetry(
        "dispatcher_started",
        port=port,
        mlflow_tracking_uri=MLFLOW_TRACKING_URI,
        minio_endpoint=MINIO_ENDPOINT,
        triton_http_url=TRITON_HTTP_URL,
    )
    app.run(host="0.0.0.0", port=port)


if __name__ == "__main__":
    main()