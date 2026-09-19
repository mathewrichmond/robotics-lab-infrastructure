# lab-mcp-server — canonical MCP endpoint exposing shannon's gateway services over HTTP (port 9100).
FROM python:3.12-slim AS base

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /app

COPY pyproject.toml README.md mcp_server.py healthcheck.py ./
RUN pip install --no-cache-dir . && rm -rf build *.egg-info __pycache__

USER nobody
EXPOSE 9100

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD ["python", "/app/healthcheck.py"]

CMD ["lab-mcp-server"]
