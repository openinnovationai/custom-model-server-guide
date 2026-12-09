#!/usr/bin/env bash
# =============================================================================
# oicm-model-server.sh: register and manage custom model servers on OICM
# =============================================================================
#
# Onboarding registers a custom model server image (built per this guide) in
# the OICM model server catalogue, so it can be picked when deploying a model.
#
# Usage:
#   ./oicm-model-server.sh <command> [options]
#
# Commands:
#   onboard  -f FILE   Validate a model server definition and register it
#   validate -f FILE   Validate a definition and print the payload (no request)
#   list               List registered model servers
#   get ID             Show one model server as JSON
#   enable ID          Enable a model server (visible in deployment forms)
#   disable ID         Disable a model server
#   delete ID          Delete a model server
#
# Options:
#   -f, --file FILE        Model server definition (.env style, see examples/)
#   -e, --env-file FILE    Credentials file (default: .env next to this script)
#   -n, --dry-run          onboard: print the payload, send nothing
#   -y, --yes              Do not ask for confirmation
#   -k, --insecure         Skip TLS verification (self-signed clusters)
#   -h, --help             Show this help
#
# Requires: bash, curl, jq
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Values accepted by the OICM API (mirrors the platform schema)
VALID_FAMILIES=(
    "vLLM" "SGLang" "TGI" "Llama CPP" "Ray Serve" "text-embeddings-inference"
    "OI Serve" "OICM Default" "Infinity"
)
VALID_DEVICES=("nvidia" "amd" "cpu")
VALID_TASKS=(
    "Generic"
    "Any-to-Any" "Audio-Text-to-Text" "Document Question Answering"
    "Visual Document Retrieval" "Image-Text-to-Text" "Video-Text-to-Text"
    "Visual Question Answering"
    "Text Embedding" "Fill-Mask" "Question Answering" "Sentence Similarity"
    "Summarization" "Table Question Answering" "Text Classification"
    "Text Generation" "Text Ranking" "Token Classification" "Translation"
    "Zero-Shot Classification"
    "Depth Estimation" "Image Classification" "Image Embedding"
    "Image Segmentation" "Image-to-Image" "Image-to-Text" "Image-to-Video"
    "Keypoint Detection" "Mask Generation" "Object Detection"
    "Video Classification" "Text-to-Image" "Text-to-Video"
    "Unconditional Image Generation" "Video-to-Video"
    "Zero-Shot Image Classification" "Zero-Shot Object Detection"
    "Text-to-3D" "Image-to-3D"
    "Audio Classification" "Audio-to-Audio" "Automatic Speech Recognition"
    "Text-to-Speech" "Diarization"
    "Tabular Classification" "Tabular Regression"
    "Reinforcement Learning" "Robotics"
)
ENDPOINT_RE='^/[a-zA-Z0-9/_-]+$'
TAG_RE='^[a-zA-Z0-9.+-]+$'

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

die() { echo "Error: $*" >&2; exit 1; }
info() { echo "$*" >&2; }

usage() {
    awk 'NR > 4 && /^# =+$/ { exit } NR > 5 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

in_list() {
    local needle="$1"; shift
    local item
    for item in "$@"; do [[ "$item" == "$needle" ]] && return 0; done
    return 1
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

is_true() {
    local v
    v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
    [[ "$v" == "true" || "$v" == "1" || "$v" == "yes" ]]
}

confirm() {
    [[ "$ASSUME_YES" == true ]] && return 0
    local answer
    read -r -p "$1 (y/n): " answer
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

new_uuid() {
    if command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr '[:upper:]' '[:lower:]'
    elif [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        python3 -c 'import uuid; print(uuid.uuid4())'
    fi
}

# Load credentials. Variables already exported in the shell win over the file.
load_credentials() {
    local file="$1" var
    local cred_vars="OICM_HOST AUTH_BASE_URL APPLICATION_ADMIN_USERNAME APPLICATION_ADMIN_PASSWORD OICM_INSECURE"
    for var in $cred_vars; do
        printf -v "PRESET_${var}" '%s' "${!var:-}"
    done
    if [[ -f "$file" ]]; then
        set -a
        # shellcheck disable=SC1090
        source "$file"
        set +a
    elif [[ "$CREDENTIALS_FILE_EXPLICIT" == true ]]; then
        die "credentials file not found: $file"
    fi
    local preset
    for var in $cred_vars; do
        preset="PRESET_${var}"
        if [[ -n "${!preset}" ]]; then printf -v "$var" '%s' "${!preset}"; fi
    done

    for var in OICM_HOST AUTH_BASE_URL APPLICATION_ADMIN_USERNAME APPLICATION_ADMIN_PASSWORD; do
        [[ -n "${!var:-}" ]] || die "$var is not set (export it or put it in $file, see .env.example)"
    done
    OICM_HOST="${OICM_HOST%/}"
    AUTH_BASE_URL="${AUTH_BASE_URL%/}"
    if is_true "${OICM_INSECURE:-false}"; then INSECURE=true; fi
}

curl_opts() {
    CURL_OPTS=(-sS --connect-timeout 15 --max-time 60)
    [[ "$INSECURE" == true ]] && CURL_OPTS+=(-k)
    return 0
}

authenticate() {
    info "Authenticating against $AUTH_BASE_URL ..."
    local response
    response=$(curl "${CURL_OPTS[@]}" -X POST \
        "${AUTH_BASE_URL}/realms/admin/protocol/openid-connect/token" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode "client_id=admin" \
        --data-urlencode "username=${APPLICATION_ADMIN_USERNAME}" \
        --data-urlencode "password=${APPLICATION_ADMIN_PASSWORD}" \
        --data-urlencode "grant_type=password" \
        --data-urlencode "scope=openid") || die "could not reach $AUTH_BASE_URL"
    ACCESS_TOKEN=$(jq -r '.access_token // empty' <<<"$response" 2>/dev/null || true)
    [[ -n "$ACCESS_TOKEN" ]] || die "authentication failed: $(jq -c '{error, error_description}' <<<"$response" 2>/dev/null || echo "$response")"
}

# api METHOD PATH [JSON_BODY] -> prints body; fails on non-2xx
api() {
    local method="$1" path="$2" body="${3:-}" response code
    local args=("${CURL_OPTS[@]}" -w $'\n%{http_code}' -X "$method"
        "${OICM_HOST}/api/v1/${path}"
        -H "Authorization: Bearer ${ACCESS_TOKEN}"
        -H "Content-Type: application/json")
    [[ -n "$body" ]] && args+=(--data-binary "$body")
    response=$(curl "${args[@]}") || die "request to ${OICM_HOST} failed"
    code="${response##*$'\n'}"
    response="${response%$'\n'*}"
    if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
        echo "HTTP $code from $method /api/v1/$path" >&2
        jq . <<<"$response" >&2 2>/dev/null || echo "$response" >&2
        exit 1
    fi
    printf '%s' "$response"
}

# -----------------------------------------------------------------------------
# Definition loading, validation and payload building
# -----------------------------------------------------------------------------

load_definition() {
    local file="$1"
    [[ -n "$file" ]] || die "missing -f FILE (model server definition)"
    [[ -f "$file" ]] || die "definition file not found: $file"
    DEF_DIR="$(cd "$(dirname "$file")" && pwd)"

    # Start from a clean slate so values never leak from the caller's shell
    unset MODEL_SERVER_NAME MODEL_SERVER_TAG MODEL_SERVER_FAMILY TASK_TYPES \
        HEALTH_CHECK_ENDPOINT DEVICES MODEL_SERVER_ARGS_JSON ENABLE_METRICS \
        MULTINODE_INFERENCE_SUPPORT STARTUP_COMMAND LORA_TASKS ENABLED
    # shellcheck disable=SC1090
    source "$file"
}

build_payload() {
    local errors=() var

    for var in MODEL_SERVER_NAME MODEL_SERVER_TAG TASK_TYPES DEVICES; do
        [[ -n "${!var:-}" ]] || errors+=("$var is required")
    done
    HEALTH_CHECK_ENDPOINT="${HEALTH_CHECK_ENDPOINT:-/health}"

    [[ -z "${MODEL_SERVER_TAG:-}" || "$MODEL_SERVER_TAG" =~ $TAG_RE ]] \
        || errors+=("MODEL_SERVER_TAG '$MODEL_SERVER_TAG' may only contain letters, digits, '.', '+', '-'")
    [[ "$HEALTH_CHECK_ENDPOINT" =~ $ENDPOINT_RE ]] \
        || errors+=("HEALTH_CHECK_ENDPOINT '$HEALTH_CHECK_ENDPOINT' must start with '/' (letters, digits, '/', '_', '-')")
    if [[ -n "${MODEL_SERVER_FAMILY:-}" ]] && ! in_list "$MODEL_SERVER_FAMILY" "${VALID_FAMILIES[@]}"; then
        errors+=("MODEL_SERVER_FAMILY '$MODEL_SERVER_FAMILY' is not one of: $(IFS=,; echo "${VALID_FAMILIES[*]}")")
    fi

    # Task types
    local tasks=() t
    IFS=',' read -r -a raw_tasks <<<"${TASK_TYPES:-}"
    for t in ${raw_tasks[@]+"${raw_tasks[@]}"}; do
        t="$(trim "$t")"; [[ -z "$t" ]] && continue
        in_list "$t" "${VALID_TASKS[@]}" || errors+=("unknown task type '$t'")
        tasks+=("$t")
    done
    [[ ${#tasks[@]} -gt 0 || -z "${TASK_TYPES:-}" ]] || errors+=("TASK_TYPES has no task types")
    local lora_tasks=()
    IFS=',' read -r -a raw_tasks <<<"${LORA_TASKS:-}"
    for t in ${raw_tasks[@]+"${raw_tasks[@]}"}; do
        t="$(trim "$t")"; [[ -z "$t" ]] && continue
        in_list "$t" ${tasks[@]+"${tasks[@]}"} || errors+=("LORA_TASKS entry '$t' is not in TASK_TYPES")
        lora_tasks+=("$t")
    done

    # Devices: "nvidia=image,cpu=image"
    local devices_json='{}' pair key val
    IFS=',' read -r -a pairs <<<"${DEVICES:-}"
    for pair in ${pairs[@]+"${pairs[@]}"}; do
        pair="$(trim "$pair")"; [[ -z "$pair" ]] && continue
        [[ "$pair" == *=* ]] || { errors+=("DEVICES entry '$pair' must be device=image"); continue; }
        key="$(trim "${pair%%=*}")"; val="$(trim "${pair#*=}")"
        [[ "$key" == nvidia-* ]] && key="nvidia"
        in_list "$key" "${VALID_DEVICES[@]}" || errors+=("device '$key' must be one of: ${VALID_DEVICES[*]}")
        [[ -n "$val" ]] || errors+=("device '$key' has no image")
        if [[ -n "$val" && ( "${val##*/}" != *:* || "$val" == *:latest ) ]]; then
            info "Warning: image '$val' has no pinned tag; prefer an immutable tag."
        fi
        devices_json=$(jq -c --arg k "$key" --arg v "$val" '. + {($k): $v}' <<<"$devices_json")
    done

    # Startup command override must keep the platform placeholders
    if [[ -n "${STARTUP_COMMAND:-}" ]]; then
        for var in '$MODEL_DOWNLOAD_FOLDER' '$MODEL_ID' '$NUM_GPUS' '$EXTRA_ARGS'; do
            [[ "$STARTUP_COMMAND" == *"$var"* ]] || errors+=("STARTUP_COMMAND must contain $var")
        done
    fi

    # Argument definitions file
    local args_json='{}' args_file="${MODEL_SERVER_ARGS_JSON:-}"
    if [[ -n "$args_file" ]]; then
        [[ "$args_file" == /* ]] || args_file="${DEF_DIR}/${args_file}"
        if [[ ! -f "$args_file" ]]; then
            errors+=("MODEL_SERVER_ARGS_JSON not found: $args_file")
        elif ! args_json=$(jq -c . "$args_file" 2>/dev/null); then
            errors+=("MODEL_SERVER_ARGS_JSON is not valid JSON: $args_file")
            args_json='{}'
        else
            local bad
            bad=$(jq -r '
                [(.server_arguments // [])[], (.inference_arguments // [])[].arguments[]]
                | map(select((.name|type)!="string" or (.label|type)!="string"
                    or (.required|type)!="boolean"
                    or (.type|IN("boolean","string","number","dict","list")|not)
                    or ((.min!=null or .max!=null) and .format==null)))
                | .[] | "argument \(.name // "?"): needs name, label, required(bool), type(boolean|string|number|dict|list); min/max need format"
            ' <<<"$args_json")
            if [[ -n "$bad" ]]; then while IFS= read -r line; do errors+=("$line"); done <<<"$bad"; fi
            bad=$(jq -r '(.tasks_base_url // [])[] | select(.base_url|test("^/[a-zA-Z0-9/_-]+$")|not) | "tasks_base_url \(.inference_task): base_url \(.base_url) is invalid"' <<<"$args_json")
            if [[ -n "$bad" ]]; then while IFS= read -r line; do errors+=("$line"); done <<<"$bad"; fi
            while IFS= read -r t; do
                [[ -z "$t" ]] && continue
                in_list "$t" ${tasks[@]+"${tasks[@]}"} || errors+=("config task '$t' (inference_arguments/tasks_base_url) is not in TASK_TYPES")
            done < <(jq -r '[(.inference_arguments // [])[].inference_task, (.tasks_base_url // [])[].inference_task] | unique[]' <<<"$args_json")
        fi
    fi

    if [[ ${#errors[@]} -gt 0 ]]; then
        echo "Invalid model server definition:" >&2
        printf '  - %s\n' "${errors[@]}" >&2
        exit 1
    fi

    local id
    id="$(new_uuid)"
    local tasks_json lora_json
    tasks_json=$(printf '%s\n' "${tasks[@]}" | jq -R . | jq -cs .)
    if [[ ${#lora_tasks[@]} -gt 0 ]]; then
        lora_json=$(printf '%s\n' "${lora_tasks[@]}" | jq -R . | jq -cs .)
    else
        lora_json='[]'
    fi

    jq -n \
        --arg id "$id" \
        --arg name "$MODEL_SERVER_NAME" \
        --arg tag "$MODEL_SERVER_TAG" \
        --arg family "${MODEL_SERVER_FAMILY:-}" \
        --argjson devices "$devices_json" \
        --argjson task_types "$tasks_json" \
        --argjson lora_tasks "$lora_json" \
        --arg startup_command "${STARTUP_COMMAND:-}" \
        --arg health "$HEALTH_CHECK_ENDPOINT" \
        --argjson enable_metrics "$(is_true "${ENABLE_METRICS:-true}" && echo true || echo false)" \
        --argjson multinode "$(is_true "${MULTINODE_INFERENCE_SUPPORT:-false}" && echo true || echo false)" \
        --argjson enabled "$(is_true "${ENABLED:-true}" && echo true || echo false)" \
        --argjson cfg "$args_json" \
        '{
            _id: $id,
            id: $id,
            name: $name,
            tag: $tag,
            family: (if $family == "" then null else $family end),
            devices: $devices,
            task_types: $task_types,
            startup_command: (if $startup_command == "" then null else $startup_command end),
            server_arguments: ($cfg.server_arguments // []),
            inference_arguments: ($cfg.inference_arguments // []),
            tasks_base_url: ($cfg.tasks_base_url // []),
            enabled: $enabled,
            health_check_endpoint: $health,
            enable_metrics: $enable_metrics,
            supported_auto_scaling_metrics: ($cfg.supported_auto_scaling_metrics // []),
            lora_config: ($cfg.lora_config // null),
            lora_modules_separator: ($cfg.lora_modules_separator // null),
            supported_tasks_with_lora_adapters: $lora_tasks,
            supported_models_architectures: ($cfg.supported_models_architectures // []),
            multinode_inference_support: $multinode,
            supported_kv_cache_versions: ($cfg.supported_kv_cache_versions // {})
        }'
}

print_summary() {
    jq -r '
        "",
        "=== Model server ===",
        "Name:          \(.name)",
        "Tag:           \(.tag)",
        "Family:        \(.family // "-")",
        "Task types:    \(.task_types | join(", "))",
        "Health check:  \(.health_check_endpoint)",
        "Metrics:       \(.enable_metrics)",
        "Multi-node:    \(.multinode_inference_support)",
        "Enabled:       \(.enabled)",
        "Server args:   \(.server_arguments | length)",
        "Devices:",
        (.devices | to_entries[] | "  \(.key): \(.value)"),
        ""
    ' <<<"$1" >&2
}

# -----------------------------------------------------------------------------
# Commands
# -----------------------------------------------------------------------------

fetch_servers() {
    api GET "model_servers/summary" | jq -c '
        if type == "array" then .
        else (.items // .model_servers // .servers // .data // [])
        end'
}

cmd_onboard() {
    load_definition "$DEF_FILE"
    local payload
    payload="$(build_payload)"
    print_summary "$payload"

    if [[ "$DRY_RUN" == true ]]; then
        echo "$payload" | jq .
        info "Dry run: definition is valid, nothing was sent."
        return
    fi

    load_credentials "$CREDENTIALS_FILE"
    curl_opts
    authenticate

    local existing
    existing=$(fetch_servers | jq -r --arg n "$MODEL_SERVER_NAME" --arg t "$MODEL_SERVER_TAG" \
        '.[] | select(.name == $n and .tag == $t) | .id')
    if [[ -n "$existing" ]]; then
        die "'$MODEL_SERVER_NAME' tag '$MODEL_SERVER_TAG' is already registered (id: $existing). Bump MODEL_SERVER_TAG, or delete it first."
    fi

    confirm "Register this model server on ${OICM_HOST}?" || { info "Cancelled."; return; }
    local response
    response=$(api POST "model_servers" "$payload")
    info "Model server '$MODEL_SERVER_NAME:$MODEL_SERVER_TAG' onboarded."
    jq -r '"id: \(.id // ._id // "?")"' <<<"$response" 2>/dev/null || true
}

cmd_validate() {
    DRY_RUN=true
    cmd_onboard
}

cmd_list() {
    load_credentials "$CREDENTIALS_FILE"; curl_opts; authenticate
    fetch_servers | jq -r '
        (["ID", "NAME", "TAG", "ENABLED"] | @tsv),
        (sort_by(.name, .tag)[] | [.id, .name, .tag, (.enabled|tostring)] | @tsv)
    ' | column -t -s $'\t'
}

require_id() { [[ -n "$SERVER_ID" ]] || die "missing model server ID (see: $0 list)"; }

cmd_get() {
    require_id
    load_credentials "$CREDENTIALS_FILE"; curl_opts; authenticate
    api GET "model_servers/${SERVER_ID}" | jq .
}

cmd_toggle() {
    local enable="$1"
    require_id
    load_credentials "$CREDENTIALS_FILE"; curl_opts; authenticate
    api PATCH "model_servers/${SERVER_ID}" "{\"enabled\": ${enable}}" >/dev/null
    info "Model server ${SERVER_ID} $([[ "$enable" == true ]] && echo enabled || echo disabled)."
}

cmd_delete() {
    require_id
    load_credentials "$CREDENTIALS_FILE"; curl_opts; authenticate
    confirm "Delete model server ${SERVER_ID} from ${OICM_HOST}?" || { info "Cancelled."; return; }
    api DELETE "model_servers/${SERVER_ID}" >/dev/null
    info "Model server ${SERVER_ID} deleted."
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

for bin in curl jq; do
    command -v "$bin" >/dev/null 2>&1 || die "'$bin' is required but not installed"
done

COMMAND="${1:-}"
[[ -z "$COMMAND" || "$COMMAND" == "-h" || "$COMMAND" == "--help" ]] && { usage; exit 0; }
shift

DEF_FILE=""
SERVER_ID=""
CREDENTIALS_FILE="${SCRIPT_DIR}/.env"
CREDENTIALS_FILE_EXPLICIT=false
DRY_RUN=false
ASSUME_YES=false
INSECURE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--file) DEF_FILE="${2:-}"; shift 2 ;;
        -e|--env-file) CREDENTIALS_FILE="${2:-}"; CREDENTIALS_FILE_EXPLICIT=true; shift 2 ;;
        -n|--dry-run) DRY_RUN=true; shift ;;
        -y|--yes) ASSUME_YES=true; shift ;;
        -k|--insecure) INSECURE=true; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option: $1" ;;
        *) [[ -z "$SERVER_ID" ]] || die "unexpected argument: $1"; SERVER_ID="$1"; shift ;;
    esac
done

case "$COMMAND" in
    onboard) cmd_onboard ;;
    validate) cmd_validate ;;
    list) cmd_list ;;
    get) cmd_get ;;
    enable) cmd_toggle true ;;
    disable) cmd_toggle false ;;
    delete) cmd_delete ;;
    *) die "unknown command: $COMMAND (see --help)" ;;
esac
