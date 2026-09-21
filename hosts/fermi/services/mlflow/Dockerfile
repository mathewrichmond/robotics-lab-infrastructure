# Thin derived image over the pinned upstream MLflow release. The base image does NOT ship
# its optional database/S3 client drivers by default, so a bare `mlflow server --backend-store-uri=postgresql://...`
# invocation crashes at startup with "ModuleNotFoundError: No module named 'psycopg2'" (confirmed live on Fermi).
# We bake in both required extras up front rather than pip-installing at container start time — that approach would add
# network dependency to every restart/crash-loop cycle and is slower under Asustor's constrained egress.
FROM ghcr.io/mlflow/mlflow:v2.10.0

RUN pip install --no-cache-dir psycopg2-binary boto3
