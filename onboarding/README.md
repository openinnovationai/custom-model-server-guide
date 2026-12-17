# Onboarding a Custom Model Server to OICM

Building the image is half the job. OICM only offers a model server in its
deployment form once it is **registered** in the platform's model server
catalogue. `oicm-model-server.sh` does that registration through the OICM API,
and also lists, enables, disables and deletes registered servers.

## Prerequisites

- `bash` (3.2+, the macOS default works), `curl`, `jq`
- An OICM **application admin** account
- The image pushed to a registry the OICM cluster can pull from

## Quick start

```bash
cd onboarding

# 1. Credentials (once). onboarding/.env is git-ignored.
cp .env.example .env
#    set OICM_HOST, AUTH_BASE_URL, APPLICATION_ADMIN_USERNAME, APPLICATION_ADMIN_PASSWORD

# 2. Describe your server: copy the closest example and edit it
cp -r examples/vllm my-server
#    edit my-server/model-server.env (name, tag, images) and my-server/config.json

# 3. Validate locally (no network, prints the exact payload)
./oicm-model-server.sh validate -f my-server/model-server.env

# 4. Register it
./oicm-model-server.sh onboard -f my-server/model-server.env

# 5. Check it is there
./oicm-model-server.sh list
```

The server now appears in OICM when creating a model deployment.

## Commands

| Command | What it does |
| --- | --- |
| `onboard -f FILE` | Validate the definition, then `POST /api/v1/model_servers`. Refuses to register a name + tag that already exists. |
| `validate -f FILE` | Validate and print the payload. Sends nothing (same as `onboard --dry-run`). |
| `list` | Table of registered servers: ID, name, tag, enabled. |
| `get ID` | Full JSON of one server. |
| `enable ID` / `disable ID` | Show or hide a server in the deployment form. Existing deployments are untouched. |
| `delete ID` | Remove a server from the catalogue. |

Options: `-e FILE` alternative credentials file, `-y` skip confirmation (CI),
`-k` skip TLS verification for self-signed clusters, `-n` dry run.

Credentials can also come from the environment; exported variables win over
the `.env` file, which keeps passwords out of files in CI:

```bash
export OICM_HOST=https://oicm.example.com AUTH_BASE_URL=https://auth.example.com
export APPLICATION_ADMIN_USERNAME=admin APPLICATION_ADMIN_PASSWORD="$SECRET"
./oicm-model-server.sh onboard -f my-server/model-server.env -y
```

## The definition: `model-server.env`

| Variable | Required | Description |
| --- | --- | --- |
| `MODEL_SERVER_NAME` | Yes | Display name in OICM. |
| `MODEL_SERVER_TAG` | Yes | Version, e.g. `0.19.0`. Letters, digits, `.`, `+`, `-` only. Name + tag must be unique. |
| `MODEL_SERVER_FAMILY` | No | One of `vLLM`, `SGLang`, `TGI`, `Llama CPP`, `Ray Serve`, `text-embeddings-inference`, `OI Serve`, `Infinity`, `OICM Default`. Use `OICM Default` for your own FastAPI style servers. |
| `TASK_TYPES` | Yes | Comma separated tasks the server handles, e.g. `Text Generation,Image-Text-to-Text`. Must use OICM's task names (the script lists the valid ones on error). |
| `DEVICES` | Yes | Comma separated `device=image` pairs. Devices: `nvidia`, `amd`, `cpu`. One image per device. |
| `HEALTH_CHECK_ENDPOINT` | No | Readiness probe path, default `/health`. Letters, digits, `/`, `_`, `-` only. See [how OICM probes it](../CUSTOMIZING.md#2-the-health-check-endpoint). |
| `MODEL_SERVER_ARGS_JSON` | No | Path to `config.json` (relative to the `.env` file). |
| `ENABLE_METRICS` | No | `true` if the server exposes Prometheus `/metrics` (vLLM and SGLang do). Default `true`. |
| `MULTINODE_INFERENCE_SUPPORT` | No | `true` only if your `startup.sh` handles multi-node (`NUM_NODES`, LWS). Default `false`. |
| `STARTUP_COMMAND` | No | Saved with the server; must contain `$MODEL_DOWNLOAD_FOLDER`, `$MODEL_ID`, `$NUM_GPUS` and `$EXTRA_ARGS`. Deployments currently run the image `ENTRYPOINT` and ignore it: leave unset and put start logic in `startup.sh` ([details](../CUSTOMIZING.md#startup_command)). |
| `LORA_TASKS` | No | Tasks that accept LoRA adapters (subset of `TASK_TYPES`). Needs `lora_config` in `config.json`. |
| `ENABLED` | No | Register as enabled. Default `true`. |

## The arguments: `config.json`

`config.json` defines the form OICM shows when someone deploys a model on your
server. Nothing in it is required; an empty `{}` registers a server with no
tunable arguments.

```json
{
  "server_arguments": [
    {
      "name": "max_model_len",
      "label": "max-model-len",
      "required": false,
      "type": "number",
      "format": "integer",
      "desc": "Model context length"
    }
  ],
  "inference_arguments": [
    { "inference_task": "Text Generation", "arguments": [ ... ] }
  ],
  "tasks_base_url": [
    { "inference_task": "Text Generation", "base_url": "/v1" }
  ]
}
```

- **`server_arguments`**: launch flags. The flag is built from `name` with
  `_` replaced by `-` (`max_model_len` → `--max-model-len`); `label` is what
  the form shows. Booleans set to true become a bare `--flag`; false or empty
  values are left out. Values the user sets are handed to the container as
  command-line flags in the **`EXTRA_ARGS`** environment variable, and the
  GPU count in **`NUM_GPUS`**. Your `startup.sh`
  must append `$EXTRA_ARGS` to the server command, as the
  [vLLM](../examples/vLLM/startup.sh) and [SGLang](../examples/SGLang/startup.sh)
  examples do, or these settings are silently ignored.
- **`inference_arguments`**: per-task request parameters (temperature,
  max tokens, ...) shown in the OICM playground.
- **`tasks_base_url`**: the path OICM's inference gateway routes each task to,
  e.g. `/v1` for OpenAI chat completions, `/v1/embeddings`, or your own
  `/v1/classify`. Every task here must also be in `TASK_TYPES`.

Argument fields: `name` (becomes the CLI flag), `label` (display name), `required`,
`type` (`boolean`, `string`, `number`, `dict`, `list`); optional `default`,
`desc`, `options` (dropdown values), and for numbers `format`
(`integer`/`float`) plus `min`/`max` (only allowed together with `format`).

Optional top-level keys passed through as-is: `lora_config` (e.g.
`--enable-lora --lora-modules {modules_config}`), `lora_modules_separator`,
`supported_auto_scaling_metrics`, `supported_models_architectures`,
`supported_kv_cache_versions`.

## Examples

| Example | Image | Shows |
| --- | --- | --- |
| [`examples/vllm`](examples/vllm) | [`examples/vLLM`](../examples/vLLM) | LLM + vision on vLLM, common vLLM flags, OpenAI sampling params |
| [`examples/sglang`](examples/sglang) | [`examples/SGLang`](../examples/SGLang) | Same on SGLang with SGLang flag names |
| [`examples/custom-text-classifier`](examples/custom-text-classifier) | your own FastAPI server | Non-LLM server: `OICM Default` family, GPU + CPU images, custom route `/v1/classify`, metrics off |

Replace `registry.example.com/...` with the image you pushed before onboarding.

## Updating a server

Registrations are immutable per name + tag. To ship a new image, push it under
a new tag, bump `MODEL_SERVER_TAG`, onboard, then `disable` the old version
(or `delete` it once no deployment uses it).

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `authentication failed: invalid_grant` | Wrong username/password, or `AUTH_BASE_URL` is not the platform's auth host. |
| `HTTP 401/403` on onboard | Account is not an application admin. |
| `HTTP 422` | Payload rejected by the API; run `validate` and compare with this page. |
| `SSL certificate problem` | Self-signed cluster: pass `-k` or set `OICM_INSECURE=true`. |
| Server registered but deployments stay pending | Cluster cannot pull the image (registry auth / air gap), or the image breaks the [contract](../README.md#hard-requirements). |
| Arguments set in the form have no effect | `startup.sh` does not append `$EXTRA_ARGS`, or the argument's `name` does not match the server's flag. |
| Deployment never becomes ready | `HEALTH_CHECK_ENDPOINT` is not a route your server answers with 200. See [CUSTOMIZING.md](../CUSTOMIZING.md#2-the-health-check-endpoint). |

More examples of what you can change (startup script, health check, form arguments): [CUSTOMIZING.md](../CUSTOMIZING.md).
