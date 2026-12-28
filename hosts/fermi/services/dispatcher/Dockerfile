# =============================================================================
# Model Dispatcher Service — Multi-Stage Build
# -----------------------------------------------------------------------------
# Stage 1 (builder): install Python dependencies into a virtualenv.
# Stage 2 (runtime): minimal image with only runtime deps + non-root user.
# This keeps the final image small and secure for production deployment on Fermi.
# =============================================================================

FROM python:3.11-slim AS builder

WORKDIR /build
COPY pyproject.toml ./
RUN pip install --user --no-cache-dir -e .

FROM python:3.11-slim

# Create non-root user for security (dispatcher does not need root)
RUN groupadd -r appgroup && useradd -r -g appgroup appuser

WORKDIR /app
COPY --from=builder /root/.local /home/appuser/.local
ENV PATH=/home/appuser/.local/bin:$PATH

# Copy application code
COPY dispatcher_service.py ./

# Telemetry log directory — shared volume mount so Vector on the Spark host can
# read JSON telemetry events and ship them to MinIO's telemetry-mcap bucket.
RUN mkdir -p /var/log/telemetry && chown appuser:appgroup /var/log/telemetry

USER appuser

EXPOSE 5050

# Healthcheck: verify the Flask webhook endpoint is responding on /healthz
HEALTHCHECK --interval=30s --timeout=10s --retries=3 \
    CMD python -c "import requests,sys; sys.exit(0 if requests.get('http://localhost:5050/healthz', timeout=5).status_code==200 else 1)"

CMD ["python", "/app/dispatcher_service.py"]