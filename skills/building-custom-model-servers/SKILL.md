---
name: building-custom-model-servers
description: "Use when packaging a Hugging Face or custom ML model as an OICM-compatible custom model server Docker image — especially non-generative models that vLLM/SGLang cannot serve (embeddings, classifiers, decision models, anything with a plain Python inference API), when creating startup.sh / CUDA / multi-arch CPU Dockerfiles against the OICM contract, or when validating an OICM server for port 8080, UID 10000, $PVC_PATH, MODEL_ID, $EXTRA_ARGS, or /health problems, when deciding what can be customized (startup script, health check endpoint, deployment-form arguments, STARTUP_COMMAND), or when onboarding/registering a built image to the OICM model server catalogue (oicm-model-server.sh, model-server.env, config.json server_arguments). Triggers: container exits before binding, health probe kills pod during slow model load, unbound variable in startup.sh, FastAPI param treated as query arg, torch wheel missing for cu130 or aarch64, server not visible in the OICM deployment form, deployment-form arguments ignored, deployment never becomes ready, requests fail right after the pod turns ready."
---

# Building Custom Model Servers (OICM)

## Overview

Package any HF/custom model as an OICM-compatible server: a small FastAPI app +
`startup.sh` + one Dockerfile per hardware target, validated against the platform
contract before push, then **onboarded** (registered) to OICM so it appears in the
deployment form. Lifecycle: build → validate → push → onboard → deploy. The reference repo examples cover LLMs and vLLM/SGLang;
**everything else needs a custom `server.py`** following the same contract.

## The contract (every item is hard)

| OICM requirement | Implementation |
|---|---|
| Listen on port `8080` | fixed in `startup.sh` → server entry, never configurable |
| Non-root UID `10000` | `useradd --uid 10000 runner`, `USER runner`, `passwd -l root` |
| Model from `$PVC_PATH` | resolve in `startup.sh` (logic below), never bake into image |
| `MODEL_ID` on `/v1/models` | read env at runtime; echo it in every inference response |
| Health probe (`/health` by default) | GET on port 8080, 200 only when the model can serve (see Health section) |
| Deploy-form args | append `$EXTRA_ARGS` to the server command; `$NUM_GPUS` → tensor parallel |

## What the developer may change

Everything outside the contract is free. Full guide with examples:
https://github.com/openinnovationai/custom-model-server-guide/blob/main/CUSTOMIZING.md

| Knob | Where | Notes |
|---|---|---|
| Startup logic | `startup.sh` (the image `ENTRYPOINT`) | Free: fixed flags, env vars, chat templates, picking a GGUF file, custom Python server. Must find the model, bind `0.0.0.0:8080`, append `$EXTRA_ARGS`, `exec` the server. Put fixed flags **before** `$EXTRA_ARGS` so user values win. |
| Health check path | `HEALTH_CHECK_ENDPOINT` in `model-server.env` | Default `/health`. Regex `^/[a-zA-Z0-9/_-]+$`: no `?`, no dots. e.g. `/health`, `/health-check` (Ray Serve), `/v1/models`. |
| Deployment-form args | `config.json` `server_arguments` | Become flags in `$EXTRA_ARGS` (see Onboarding). |
| Tasks / routes / devices / metrics | `TASK_TYPES`, `tasks_base_url`, `DEVICES`, `ENABLE_METRICS` | |
| `STARTUP_COMMAND` | `model-server.env` | Stored and validated (must contain `$MODEL_DOWNLOAD_FOLDER`, `$MODEL_ID`, `$NUM_GPUS`, `$EXTRA_ARGS`) but **deployments ignore it today**: the pod runs the image `ENTRYPOINT`. Leave it unset; put logic in `startup.sh`. |

Env vars every deployment gets: `MODEL_ID`, `PVC_PATH` (`/pvc-home` or
`/data-volume`), `USE_DATA_VOLUME`, `INIT_CONTAINER_USE_PVC`, `MODEL_DOWNLOAD_PATH`,
`NUM_GPUS` (empty/0 on CPU), `NUM_NODES`, `EXTRA_ARGS`, `HF_HOME`, `HF_HUB_OFFLINE`.

## Decide: engine vs custom server

```dot
digraph { node [shape=box];
  "Model is a generative LLM / multimodal LLM?" [shape=diamond];
  yes [label="vLLM / SGLang"]; "yes" -> "Copy guide examples; server entrypoint is the engine's OpenAI API";
  no [label="custom"]; "no" -> "Write server.py: /health + /v1/models + model's native protocol as POST route";
}
```
Wheels/images differ per target, so classify first:

| Target | Base image | torch install |
|---|---|---|
| GPU CUDA 13 (min 12.9) | `nvidia/cuda:13.0.0-runtime-ubuntu24.04` + apt `python3.12-venv` | `--index-url https://download.pytorch.org/whl/cu130` |
| CPU amd64+arm64 | `python:3.12-slim-bookworm` (multi-arch) | `--index-url https://download.pytorch.org/whl/cpu` — never default PyPI (pulls CUDA weights) |

**Before pinning torch**, verify the wheel exists for your python/platform:
`curl -s https://download.pytorch.org/whl/cu130/torch/ | grep -oE "torch-X.Y.Z\+cu130-cp312-[^\"<#]*x86_64"` (and `cpu`…`aarch64`). Wheels are also on the CPU image for arm64 — don't assume. GPU images build on linux/amd64 only.

## server.py design

- **Health**: OICM turns `HEALTH_CHECK_ENDPOINT` into a Kubernetes **readiness
  probe only** (no liveness): `GET :8080<path>`, first after 120 s, every 30 s,
  3 s timeout, unready after 5 failures, 200–399 = ready. Readiness gates traffic
  (and the inference router) but never restarts the pod; the deployment fails if
  not ready within the progress deadline (60 min default). So: bind the port
  immediately, load checkpoints in a **background thread**, return **503 until
  loaded** and 200 after, with a `loaded` list and `detail` error field. Keep it
  cheap (no inference, < 3 s under load) and unauthenticated. A lazy, locked
  loader is still useful so local callers that ignore readiness get correct
  answers.
- **Inference**: expose the model's native protocol (e.g. `POST /v1/systemone`) and a
  minimal `/v1/chat/completions` shim if OpenAI-shaped clients must work. Map the
  request `model` field: `MODEL_ID` → auto/route; unknown ids → ignore-and-route.
- Async endpoints must read the body with `await request.json()` and run blocking
  inference through `starlette.concurrency.run_in_threadpool` — never
  `asyncio.run(request.json())` inside endpoints (loop-bound streams).
- With `from __future__ import annotations`, FastAPI resolves annotations against
  **module globals** — import `Request` at module top level, not inside the `create_app`
  closure, or the param is silently treated as a query arg (`Field required`).
- Errors: invalid body → 400, model/tokenizer errors → 422, wrong id → 404, optional
  `LAYA`/API-key bearer → 401. Surface initialisation failures in `/health.detail`.

## startup.sh

Use `#!/bin/bash` with `set -euo pipefail` and copy the guide's path logic verbatim —
but guard **every** platform env with `${VAR:-}` (`INIT_CONTAINER_USE_PVC`,
`USE_DATA_VOLUME` might be unset; `set -u` otherwise kills the container at line 1).
Exit non-zero with a clear message when `MODEL_ID` is unset. Resolve:

- `USE_DATA_VOLUME=True` → `$PVC_PATH`
- else → `$PVC_PATH/app/download/base_model` (honor `MODEL_DOWNLOAD_FOLDER`, `INIT_CONTAINER_USE_PVC`)
- `exec python /app/server.py ${EXTRA_ARGS:-}` — `exec` so PID 1 handles signals;
  `EXTRA_ARGS` (unquoted, `# shellcheck disable=SC2086`) carries the server arguments
  the user picked in the OICM form. A custom `server.py` must parse them (`argparse`).
  The flag is built from each argument's **`name`** with `_` → `-` (not from `label`):
  numbers/strings → `--max-batch-size 64`, boolean true → `--flag`, false/null/empty
  → omitted, undefined names → dropped. Values cannot contain spaces.
- Engines: add `--tensor-parallel-size $NUM_GPUS` when `NUM_GPUS > 0`.

## Model-dir discovery

The PVC layout varies: full bundle snapshot, a standalone checkpoint dir, or a
subfolder one level down. Discover by probing for the model's signature files
(e.g. `rl_agent_config.json` + `model.safetensors`) at the root, in known subfolders,
then one level of children (prefer a `base_model`-named child if ambiguous). Fail with
a message naming what was expected and where it looked. An optional HF download
fallback (`LAYA_ALLOW_DOWNLOAD=1` + `LAYA_HF_REPO`) makes local runs work without a PVC;
it must never trigger when the platform mount exists.

## Validation gate (run before push — all of it)

1. `docker build --check -f <img>/Dockerfile .` — catches legacy `ENV k v` warnings.
2. Build CPU (`-t …`) locally; GPU image: `--check` only unless on a CUDA host.
3. `docker run … && docker exec <c> id` → must print `uid=10000`.
4. Health within ~seconds of start (wait-for-port loop, not a fixed `sleep`):
   `curl /health` → 200; `curl /v1/models` → `"id": $MODEL_ID`; unknown id → 404.
5. Real E2E inference with actual weights: pin both env modes
   (`USE_DATA_VOLUME=True` and default → `app/download/base_model`) via bind mounts.
6. Error paths: malformed questions → 422, missing field → 400, auth → 401.
7. Multi-arch: `docker buildx build --platform linux/amd64,linux/arm64 … --push`
   (multi-arch cannot `--load` locally; test amd64 via QEMU minimum).

## Onboarding to OICM

A pushed image is invisible to OICM until registered. Use the guide repo's
`onboarding/oicm-model-server.sh` (bash 3.2+, curl, jq; source:
https://github.com/openinnovationai/custom-model-server-guide/tree/main/onboarding).

1. Credentials: `cp onboarding/.env.example onboarding/.env` → `OICM_HOST`,
   `AUTH_BASE_URL`, `APPLICATION_ADMIN_USERNAME`, `APPLICATION_ADMIN_PASSWORD`
   (application admin; exported env vars override the file — use that in CI).
2. Copy the closest example dir (`examples/vllm`, `examples/sglang`,
   `examples/custom-text-classifier`) and edit two files:
   - `model-server.env`: `MODEL_SERVER_NAME`, `MODEL_SERVER_TAG` (`[A-Za-z0-9.+-]`,
     name+tag unique), `MODEL_SERVER_FAMILY` (`OICM Default` for custom servers),
     `TASK_TYPES` (OICM task names, comma-separated), `DEVICES`
     (`nvidia=img:tag,cpu=img:tag`; devices `nvidia|amd|cpu`), `HEALTH_CHECK_ENDPOINT`,
     `ENABLE_METRICS` (false unless `/metrics` exists), `MULTINODE_INFERENCE_SUPPORT`.
   - `config.json`: `server_arguments` (launch flags → `$EXTRA_ARGS`; fields `name`,
     `label`, `required`, `type` boolean|string|number|dict|list, opt. `default`,
     `desc`, `options`, `format`+`min`/`max`), `inference_arguments` (per-task request
     params), `tasks_base_url` (gateway route per task: `/v1`, `/v1/embeddings`, or the
     custom route such as `/v1/classify`). Every task listed must be in `TASK_TYPES`.
3. `./oicm-model-server.sh validate -f <dir>/model-server.env` — offline, prints payload.
4. `./oicm-model-server.sh onboard -f <dir>/model-server.env` (`-y` for CI, `-k`
   self-signed TLS). Then `list`; manage with `get|enable|disable|delete <ID>`.

New image version → new tag + new registration, then `disable` the old one.
Under the hood: Keycloak password grant on
`$AUTH_BASE_URL/realms/admin/protocol/openid-connect/token` (client `admin`), then
`POST $OICM_HOST/api/v1/model_servers`; `GET …/model_servers/summary`,
`PATCH …/{id}` `{"enabled": bool}`, `DELETE …/{id}`.

## Common mistakes

| Mistake | Fix |
|---|---|
| Container exits: `INIT_CONTAINER_USE_PVC: unbound variable` | `${VAR:-}` everywhere under `set -u` |
| `curl` fails right after `docker run` | startup race — poll until port answers |
| `/health` blocks until model loads; probe times out | bind immediately, preload in background thread, answer 503 meanwhile |
| requests fail right after the pod turns ready | health route returns 200 before weights are loaded; return 503 until ready |
| deployment never becomes ready | wrong `HEALTH_CHECK_ENDPOINT` (route 404s), or model load > progress deadline |
| `STARTUP_COMMAND` changes have no effect | deployments run the image `ENTRYPOINT`; change `startup.sh` and re-tag |
| FastAPI `Field required` on `request: Request` | import `Request` at module level (annotation eval is module-global) |
| 1.4GB CPU image suddenly 4GB+ | you installed torch from default PyPI; use the `cpu` wheel index |
| torch pin fails to resolve on arm64/cu130 | verify wheel exists first (curl the index) |
| `ENV HOME /home/runner` warnings | modern `ENV HOME=/home/runner` format |
| server args set in OICM have no effect | `startup.sh` drops `$EXTRA_ARGS`; append it to the server command |
| image built and pushed but not selectable in OICM | it was never onboarded; run `oicm-model-server.sh onboard` |
| onboard fails: already registered | name+tag are unique; bump `MODEL_SERVER_TAG` |
| onboard 422 / validate errors on task | task names must match OICM's list exactly (`Text Generation`, not `text-generation`) |
| deployment pending forever after onboarding | cluster can't pull the `DEVICES` image (registry auth, air gap, wrong tag) |
| image works locally, dies on platform | model baked into image instead of `$PVC_PATH`, or `MODEL_ID` unset — both are mounted/injected per deployment |
