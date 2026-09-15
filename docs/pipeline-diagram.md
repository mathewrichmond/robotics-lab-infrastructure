# Closed-Loop AI Pipeline & Service Registry

**Last verified against code on 2026-07-26**
<!-- Sources checked: hosts/fermi/docker-compose.yml, hosts/spark-902f/docker-compose.yml -->

The lab operates a continuous training → serving → execution → feedback loop across Fermi (training/storage) and Spark (inference/compute). For the full service port mapping with exposure classification, see [`service-registry.md`](./service-registry.md).

## Pipeline Flow Diagram

```mermaid
flowchart LR
    subgraph "Training Phase"
        A[Robot Edge Failures] --> B[Telemetry JSON Logs<br/>loss_score > 0.35]
        B --> C[Vector Shipper<br/>port 514]
        C --> D[MinIO S3<br/>telemetry-mcap bucket<br/>+ gzip compression]
    end

    subgraph "Fermi NAS"
        D --> E[Training Pool<br/>s3://datasets/]
        E --> F[MLflow Training Job<br/>port 5000]
        F --> G[Model Exported + Tagged<br/>model_version_alias.created webhook]
        G --> H[Model Dispatcher<br/>port 5050]
    end

    subgraph "Serving Phase"
        H -- TensorRT .engine --> I[Triton Inference Server<br/>ports 9000/9001/9002 (opt-in profile)<br/>explicit hot-reload via /v2/repository/models/{name}/load]
        H -- HF safetensors --> V[vLLM standalone server<br/>port 8000 + metrics 9005<br/>OpenAI-compatible API for VS Code/Cline/OpenHands]
        H -- GGUF Modelfile --> J[Ollama on Spark<br/>port 11434]
    end

    subgraph "Execution Phase"
        I --> K[Robots Execute<br/>Spatial/Planner Inference]
        J --> L[Agents Execute<br/>LLM Tasks]
        V --> L
        K --> A
        L --> M[Telemetry Feedback]
        M --> B
    end

    style H fill:#4a90d9,color:#fff
    style I fill:#50c878,color:#fff
    style C fill:#e67e22,color:#fff
```