# What You Can Change

The [hard requirements](README.md#hard-requirements) are the only fixed parts.
Everything else (the base image, the startup script, the health check route, the
arguments users see in the deployment form) is yours to change. This page lists
each of these settings, explains how OICM uses it, and gives examples.

| Fixed by OICM | Yours to choose |
| --- | --- |
| Port `8080` | Base image, framework, language, dependencies |
| Runs as UID `10000` (non-root) | Everything `startup.sh` does before it starts the server |
| Model weights are mounted by the platform (see [paths](#where-the-model-is)) | How the model is loaded (folder, single file, several files) |
| `MODEL_ID`, `NUM_GPUS`, `EXTRA_ARGS` are passed as env vars | Whether and how you use them (e.g. `NUM_GPUS` → `--tensor-parallel-size`) |
| A readiness probe on **one** HTTP path | Which path that is (`HEALTH_CHECK_ENDPOINT`) |
| | The arguments in the deployment form (`config.json`) |
| | Tasks, inference routes, devices, metrics (`model-server.env`) |

---

## 1. The startup script (`startup.sh`)

OICM starts the container with the image's own `ENTRYPOINT`. In the examples
that is `/app/startup.sh`, so this script is where all your start logic goes.
You can rename it, rewrite it in Python, or replace it with a binary. It only
has to:

1. find the model (see [Where the model is](#where-the-model-is)),
2. start a server listening on `0.0.0.0:8080`,
3. append `$EXTRA_ARGS` to the server command, or the arguments users set in
   the form are silently ignored,
4. `exec` the server, so it runs as PID 1 and receives the `SIGTERM` that
   Kubernetes sends at shutdown.

Everything else is up to you. Some common changes:

### Always pass a flag that users should not change

Put it directly in the command. Only flags users should be able to tune go in
`config.json`.

```bash
exec python3 -m vllm.entrypoints.openai.api_server \
  --host=0.0.0.0 --port=8080 \
  --model="$MODEL_DOWNLOAD_FOLDER" \
  --served-model-name="$MODEL_ID" \
  --disable-log-requests \
  --max-log-len 200 \
  $TENSOR_PARALLEL_ARGS ${EXTRA_ARGS:-}
```

Put your fixed flags **before** `$EXTRA_ARGS`. Most CLIs keep the last value
they see, so a user's value then overrides your default.

### Set environment variables or prepare files before starting

The container runs as UID `10000`, and most of the filesystem is read-only to
that user. Point caches at `/tmp` or `$HOME`:

```bash
export HF_HUB_OFFLINE=1                 # never reach the internet at runtime
export TRITON_CACHE_DIR=/tmp/triton
export XDG_CACHE_HOME=/tmp/.cache
export VLLM_NO_USAGE_STATS=1

# Ship a chat template in the image and use it when the model has none
if [[ ! -f "$MODEL_DOWNLOAD_FOLDER/chat_template.jinja" ]]; then
    CHAT_TEMPLATE_ARGS="--chat-template /app/templates/default.jinja"
fi
```

### Load a single model file (GGUF, ONNX, ...)

The platform mounts a **folder**. When your server wants one file, find it:

```bash
GGUF_FILE=$(find "$MODEL_DOWNLOAD_FOLDER" -maxdepth 2 -name '*.gguf' | sort | head -n 1)
if [[ -z "$GGUF_FILE" ]]; then
    echo "No .gguf file in $MODEL_DOWNLOAD_FOLDER" >&2
    exit 1
fi

exec /app/llama-server --host 0.0.0.0 --port 8080 \
  --model "$GGUF_FILE" --alias "$MODEL_ID" \
  ${EXTRA_ARGS:-}
```

### Run your own (non-LLM) server

The server does not have to be vLLM or SGLang. Any process on port 8080 that
answers the health check works, for example a FastAPI app:

```bash
#!/bin/bash
# ... same model path block as examples/vLLM/startup.sh ...
export MODEL_PATH="$MODEL_DOWNLOAD_FOLDER"

# EXTRA_ARGS holds e.g. "--max-batch-size 64 --max-length 256"
# (from onboarding/examples/custom-text-classifier/config.json)
# shellcheck disable=SC2086
exec python3 -m my_server --host 0.0.0.0 --port 8080 ${EXTRA_ARGS:-}
```

Your server parses those flags itself (e.g. with `argparse`).

### Fail fast with a clear message

If the server cannot start, exit non-zero with a message on stderr. It shows up
in the deployment logs, and the pod restarts instead of sitting unready until
the deadline:

```bash
if [[ ! -f "$MODEL_DOWNLOAD_FOLDER/config.json" ]]; then
    echo "Model not found at $MODEL_DOWNLOAD_FOLDER (contents below)" >&2
    ls -la "$MODEL_DOWNLOAD_FOLDER" >&2
    exit 1
fi
```

### Where the model is

The platform sets these env vars in every deployment:

| Variable | Value |
| --- | --- |
| `MODEL_ID` | Name the model is served under (use it for `--served-model-name`) |
| `PVC_PATH` | Volume mount: `/pvc-home`, or `/data-volume` for Data Volume models |
| `USE_DATA_VOLUME` | `True` when the model comes from a Data Volume, which is mounted at `$PVC_PATH` |
| `INIT_CONTAINER_USE_PVC` | `True` when the model was downloaded onto the PVC |
| `MODEL_DOWNLOAD_PATH` | Folder the platform downloads the model into |
| `NUM_GPUS` | GPUs allocated to one replica (empty or `0` on CPU) |
| `NUM_NODES` | Nodes per replica (`1` unless multi-node is enabled) |
| `EXTRA_ARGS` | Arguments from the deployment form, as CLI flags (see [section 3](#3-the-deployment-form-configjson)) |
| `HF_HOME`, `HF_HUB_OFFLINE` | Hugging Face cache location; `1` on air-gapped clusters |

Keep the path logic from [`examples/vLLM/startup.sh`](examples/vLLM/startup.sh)
as it is, and change only the parts after it.

### Test it locally

Run the image the way the platform does before you onboard it:

```bash
docker run --rm --gpus all -p 8080:8080 --user 10000 \
  -v /path/to/model:/data-volume:ro \
  -e USE_DATA_VOLUME=True -e PVC_PATH=/data-volume \
  -e MODEL_ID=my-model -e NUM_GPUS=1 \
  -e EXTRA_ARGS="--max-model-len 8192" \
  registry.example.com/oicm/vllm:0.19.0

curl -i localhost:8080/health          # must return 200 once the model is loaded
curl localhost:8080/v1/models          # must list "my-model"
```

---

## 2. The health check endpoint

Set the path with `HEALTH_CHECK_ENDPOINT` in `model-server.env`. The default
is `/health`.

```bash
HEALTH_CHECK_ENDPOINT="/health"
```

### How OICM uses it

The path becomes the container's Kubernetes **readiness probe**:

| Setting | Value |
| --- | --- |
| Request | `GET http://<pod>:8080<HEALTH_CHECK_ENDPOINT>` (no auth header, no body) |
| First probe | 120 s after the container starts |
| Interval | every 30 s |
| Timeout | 3 s per request |
| Marked unready after | 5 failed probes in a row |
| Success | any HTTP status from 200 to 399 |

What this means for your server:

- **Return 200 only when the model can serve requests.** OICM routes traffic to
  a replica, and marks the deployment Running, only while the probe passes. If
  the route answers 200 before the weights are loaded, the first requests fail.
- **Keep it fast and cheap.** Do not run inference inside it. It must answer in
  under 3 s even when the server is busy.
- **No authentication** on this route.
- It is a readiness probe only, not a liveness probe: a failing check takes the
  replica out of rotation but does **not** restart it. The deployment is marked
  failed if it is not ready within the deployment deadline (60 minutes by
  default), so large models have that long to load.
- OICM's inference router also uses the same path to check replicas.

### Allowed values

The path must start with `/` and contain only letters, digits, `/`, `_` and
`-`. Query strings (`?`), dots and ports are rejected by `validate` and by the
API.

| Value | Valid |
| --- | --- |
| `/health` | ✅ |
| `/v1/models` | ✅ |
| `/health-check` | ✅ |
| `/api/v2/ready` | ✅ |
| `health` | ❌ no leading `/` |
| `/health?full=1` | ❌ query string |
| `/healthz.json` | ❌ dot |

### Examples by server

| Server | Path to use |
| --- | --- |
| vLLM, SGLang, TGI, TEI, llama.cpp, Infinity | `/health` (built in, 200 once the model is loaded) |
| Ray Serve apps | `/health-check` |
| A server whose only ready signal is the model list | `/v1/models` |
| Your own server | whatever route you implement; `/health` is the convention |

### Implementing it in your own server

Report ready only after the model is loaded:

```python
from fastapi import FastAPI, Response

app = FastAPI()
state = {"model": None}

@app.on_event("startup")
def load():
    state["model"] = load_model(os.environ["MODEL_PATH"])   # slow

@app.get("/health")
def health(response: Response):
    if state["model"] is None:
        response.status_code = 503        # not ready: no traffic yet
        return {"status": "loading"}
    return {"status": "ok", "model_id": os.environ.get("MODEL_ID")}
```

If you load the model in a background thread so the server answers right away,
this check is what stops traffic from arriving too early.

To serve the check on more than one path (for example `/health` and
`/health-check`), register both routes and onboard with either one.

---

## 3. The deployment form (`config.json`)

`config.json` defines the arguments users can set when they deploy a model on
your server. See [onboarding/README.md](onboarding/README.md#the-arguments-configjson)
for the full field list. How a field turns into a flag in `EXTRA_ARGS`:

| Field definition | User sets | Added to `EXTRA_ARGS` |
| --- | --- | --- |
| `"name": "max_model_len", "type": "number"` | `8192` | `--max-model-len 8192` |
| `"name": "trust_remote_code", "type": "boolean"` | on | `--trust-remote-code` |
| `"name": "trust_remote_code", "type": "boolean"` | off | nothing |
| any type | left empty / `null` | nothing (the server's own default applies) |

The flag comes from `name`, with `_` replaced by `-`. Use names that match your
server's CLI flags. Arguments not defined in `config.json` are dropped.

### Add a tunable flag

```json
{
  "name": "max_num_batched_tokens",
  "label": "max-num-batched-tokens",
  "required": false,
  "type": "number",
  "format": "integer",
  "min": 1,
  "default": null,
  "desc": "Maximum tokens processed in one scheduler step."
}
```

### Offer a fixed set of choices (dropdown)

```json
{
  "name": "kv_cache_dtype",
  "label": "kv-cache-dtype",
  "required": false,
  "type": "string",
  "default": null,
  "options": [null, "auto", "fp8", "fp8_e4m3", "fp8_e5m2"],
  "desc": "Data type for the KV cache."
}
```

### Make an argument mandatory

```json
{
  "name": "tokenizer_mode",
  "label": "tokenizer-mode",
  "required": true,
  "type": "string",
  "options": ["auto", "slow", "mistral"],
  "default": "auto",
  "desc": "Tokenizer implementation."
}
```

### Expose nothing

`{}` (or leaving `MODEL_SERVER_ARGS_JSON` unset) gives an empty form. The
server then always runs with the flags in `startup.sh`.

Values cannot contain spaces: `startup.sh` splits `$EXTRA_ARGS` on whitespace.

---

## 4. Other settings in `model-server.env`

| Setting | Change it when |
| --- | --- |
| `TASK_TYPES` | Your server handles other tasks, e.g. `Text Embedding`, `Automatic Speech Recognition`. |
| `tasks_base_url` (in `config.json`) | Requests for a task go to another route, e.g. `/v1/embeddings` or `/v1/classify`. |
| `DEVICES` | You build images for AMD or CPU too: `nvidia=...:cu129,amd=...:rocm,cpu=...:cpu`. |
| `ENABLE_METRICS` | Set `false` if your server has no Prometheus `/metrics` endpoint. |
| `MULTINODE_INFERENCE_SUPPORT` | Set `true` only if `startup.sh` handles `NUM_NODES > 1`. |
| `LORA_TASKS` + `lora_config` | Your server can load LoRA adapters. |

### `STARTUP_COMMAND`

`STARTUP_COMMAND` is saved with the server and must contain
`$MODEL_DOWNLOAD_FOLDER`, `$MODEL_ID`, `$NUM_GPUS` and `$EXTRA_ARGS`, or
`validate` and the API reject it. **Deployments do not use it at the moment**:
they start the image's `ENTRYPOINT`. Leave it unset and put your start logic
in `startup.sh`, as described in [section 1](#1-the-startup-script-startupsh).

---

## Changing a server that is already onboarded

Registrations cannot be edited per name + tag. To change the image, the
startup script or the health check path:

1. build and push the image under a **new tag**,
2. bump `MODEL_SERVER_TAG` and update `HEALTH_CHECK_ENDPOINT` / `config.json`,
3. `./oicm-model-server.sh onboard -f my-server/model-server.env`,
4. `./oicm-model-server.sh disable <old-id>` so new deployments pick the new version.

Existing deployments keep running on the version they were created with.
