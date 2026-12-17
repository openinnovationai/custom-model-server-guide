# OICM Custom Model Server Guide 🐳

Guide to building Custom Model Server for the OICM platform.

## Hard Requirements

- Server should run on port `8080`
- Should be non-root user with `UID 10000`
- Model should be consumed from the path: `"$PVC_PATH"`. Should  follow the provided script: `startup.sh`
- Model ID for the OpenAI compatible endpoint should be taken as `MODEL_ID` environment variable.
- Should have a health check endpoint that returns 200 only once the model is ready to serve. Defaults to `/health`, configurable at onboarding.
- Should append `$EXTRA_ARGS` (server arguments chosen in the OICM deployment form) to the server command, and use `$NUM_GPUS` for tensor parallelism where relevant.

Everything else (base image, startup script, health check path, deployment-form arguments) is yours to change: see **[CUSTOMIZING.md](CUSTOMIZING.md)** for what you can change, how OICM uses it, and examples.

## Workflow

1. **Build** the image against the requirements below ([examples](examples/)).
2. **Push** it to a registry the OICM cluster can pull from.
3. **Onboard** it to OICM with [`onboarding/oicm-model-server.sh`](onboarding/) so it shows up when deploying a model:

```bash
cd onboarding
cp .env.example .env                       # OICM host + admin credentials
./oicm-model-server.sh validate -f examples/vllm/model-server.env
./oicm-model-server.sh onboard  -f examples/vllm/model-server.env
./oicm-model-server.sh list
```

See [onboarding/README.md](onboarding/README.md) for the definition format, server/inference argument schema, and the vLLM, SGLang and custom (non-LLM) examples.


## Example: 

### Dockerfile

```dockerfile
FROM vllm/vllm-openai:v0.19.0

EXPOSE 8080

USER root

RUN <<eot

    set -ex

    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git gcc curl
    rm -rf /var/lib/apt/lists/*

    # Install audio capabilities
    pip install vllm[audio]==${VLLM_VERSION} --no-cache-dir

    # Security: add user runner
    useradd --uid 10000 runner

    mkdir /home/runner && chown runner /home/runner
    mkdir -p /app && chown runner /app

    # Security: disable root login
    passwd -l root

eot

USER runner
ENV HOME /home/runner
ENV PATH "$HOME/.local/bin:$PATH"

COPY --chown=runner startup.sh /app/startup.sh
RUN chmod +x /app/startup.sh

WORKDIR /app

ENTRYPOINT ["/app/startup.sh"]
```

### Startup Script

The `startup.sh` script bootstraps the model server and launches the OpenAI-compatible API server. Copy it into your image as shown in the Dockerfile example above. You can change it freely as long as it keeps the hard requirements: see [CUSTOMIZING.md](CUSTOMIZING.md#1-the-startup-script-startupsh) for examples.

**Environment Variables:**

| Variable          | Required | Description                                                                                                                          |
| ----------------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `MODEL_ID`        | ✅ Yes    | Model name exposed on the OpenAI-compatible endpoint (`/v1/models`, etc.)                                                            |
| `PVC_PATH`        | ✅ Yes    | Path to the mounted volume containing model weights. Injected by the platform.                                                       |
| `USE_DATA_VOLUME` | No       | When `True`, the model is loaded directly from `$PVC_PATH`. Otherwise, the model is expected at `$PVC_PATH/app/download/base_model`. |
| `EXTRA_ARGS`      | No       | Server arguments the user set in the OICM deployment form, as CLI flags. Their definitions come from the onboarding `config.json`.  |
| `NUM_GPUS`        | No       | Number of GPUs allocated to the deployment (use for `--tensor-parallel-size`).                                                       |


**Example**:

```bash
#!/bin/bash
# --port 8080            fixed port for the server
# --model "$PVC_PATH"     fixed path for the model (see examples/vLLM/startup.sh for the full path logic)
# $EXTRA_ARGS             server arguments configured in OICM at deploy time
python3 -m vllm.entrypoints.openai.api_server \
  --host=0.0.0.0 \
  --port=8080 \
  --model="$PVC_PATH" \
  --served-model-name="$MODEL_ID" \
  $EXTRA_ARGS
```

## Onboarding to OICM

Once the image is pushed, register it with OICM: see **[onboarding/README.md](onboarding/README.md)**.

```
onboarding/
├── oicm-model-server.sh          # onboard | validate | list | get | enable | disable | delete
├── .env.example                  # OICM credentials template
└── examples/
    ├── vllm/                     # model-server.env + config.json for examples/vLLM
    ├── sglang/                   # model-server.env + config.json for examples/SGLang
    └── custom-text-classifier/   # non-LLM FastAPI server, GPU + CPU images
```

## Claude Code skill

[`skills/building-custom-model-servers`](skills/building-custom-model-servers/SKILL.md) teaches Claude Code to build, validate and onboard a server following this guide. Copy it to `~/.claude/skills/` to use it.