#!/usr/bin/env python3
"""
Model Dispatcher Service — Closed-Loop AI Pipeline (Hot-Reload Engine)

Listens on port 5050 for MLflow webhook events (`model_version_alias.created`).
For TensorRT models: downloads .engine from MinIO → writes Triton model layout
(`/triton_models/<name>/<version>/model.plan` + `config.pbtxt`) → calls Triton
HTTP API `/v2/repository/models/{name}/load`.

For GGUF/LLM models: POSTs a dynamic Modelfile payload to Spark's Ollama
`/api/create` endpoint.

Environment variables (see fermi/.env.template):
  MLFLOW_TRACKING_URI   — e.g., http://mlflow:5000
  MINIO_ENDPOINT        — e.g., http://192.168.0.148:9000
  MINIO_ROOT_USER       — S3 access key
  MINIO_ROOT_PASSWORD   — S3 secret key
  TRITON_NFS_PATH       — NFS mount path for Triton models (e.g., /volume1/model-mgr/weights)
  SPARK_OLLAMA_ENDPOINT — e.g., http://spark-902f.local:11434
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
SPARK_OLLAMA_ENDPOINT = os.environ.get(
    "SPARK_OLLAMA_ENDPOINT", "http://spark-902f.local:11434"
)

# Triton HTTP API base URL — uses Docker network alias when both containers
# are on the same compose network (fermi.shannon.lab). Override via env for
# cross-host or proxied access.
TRITON_HTTP_URL = os.environ.get("TRITON_HTTP_URL", "http://triton:8000")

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
def reload_triton_model(model_name: str, model_version: int, engine_data: bytes):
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

    # Write config.pbtxt for explicit mode loading
    config_content = f"""name: "{model_name}"
platform: "tensorrt_plan"
max_batch_size: 1
input [
  {{
    name: "input_tensor"
    data_type: TYPE_FP32
    dims: [ 3, 224, 224 ]
  }}
]
output [
  {{
    name: "output_tensor"
    data_type: TYPE_FP32
    dims: [ 1000 ]
  }}
]
"""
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
# Ollama Hot-Reload (GGUF / LLM Models)                                       #
# --------------------------------------------------------------------------- #
def reload_ollama_model(model_name: str, gguf_data: bytes):
    """
    Create a new model in Ollama by POSTing a dynamic Modelfile payload.

    The GGUF artifact is written to the Spark node's Ollama cache directory
    via the /api/create endpoint with an inline FROM clause pointing to the
    uploaded file path.
    """
    # Write the GGUF bytes to a temporary location accessible by the dispatcher
    gguf_path = f"/tmp/{model_name}.gguf"
    with open(gguf_path, "wb") as f:
        f.write(gguf_data)

    modelfile_content = f"""FROM ./{os.path.basename(gguf_path)}
TEMPLATE \"\"\"{{ .Prompt }}\"\"\"
PARAMETER temperature 0.7
PARAMETER top_p 0.95
PARAMETER num_ctx 4096
"""

    payload = {
        "model": model_name,
        "modelfile": modelfile_content,
    }

    create_url = f"{SPARK_OLLAMA_ENDPOINT}/api/create"
    response = requests.post(create_url, json=payload, timeout=300)

    if response.status_code == 201:
        logger.info(f"Ollama model '{model_name}' created successfully")
    else:
        logger.error(
            f"Ollama create failed for '{model_name}': "
            f"{response.status_code} {response.text}"
        )
        raise RuntimeError(f"Ollama API error: {response.status_code}")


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


def determine_model_type(model_uri: str, model_name: str) -> str:
    """Determine whether the artifact is a TensorRT engine or GGUF/LLM."""
    if ".engine" in model_uri.lower() or "tensorrt" in model_uri.lower():
        return "triton"
    elif ".gguf" in model_uri.lower() or "llm" in model_name.lower():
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
            reload_triton_model(model_name, model_version, engine_data)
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