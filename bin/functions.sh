# shellcheck shell=bash

# source this file to define the functions

# Require bash 4+
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "$0: ERROR: bash 4 or later is required (running ${BASH_VERSION})." >&2
    return 1 2>/dev/null
fi

# Check if ask.sh is available
if ! command -v ask.sh &> /dev/null; then
    echo "$0: WARN: ask.sh is not on the PATH.  Please add the directory containing ask.sh to your PATH environment variable." >&2
fi

# Source env.sh if variables are not already defined
if [ -z "${VIA_API_CHAT_BASE}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/env.sh" ]; then
    source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
fi

# MIME Headers
PIPELINE_MAGIC_HEADER="Content-Type: application/x-llm-history+json"
PIPELINE_TEXT_CONVO_HEADER="Content-Type: text/x-llm-history+plain"
PIPELINE_REASONING_CONVO_HEADER="Content-Type: text/x-llm-reasoning+plain"
PIPELINE_TEXT_PLAIN_HEADER="Content-Type: text/plain"


# --- SHARED WORKSPACE SETUP ---
# initialize a shared temporary workspace lazily, when a temp file is requested
function _ensure_workspace() {
  if [[ -z ${HALLUX_TMP_DIR:-} || ! -d $HALLUX_TMP_DIR ]]; then
    local base=${RUNTIME_DIRECTORY:-${XDG_RUNTIME_DIR:-}}
    local prog=${0##*/}

    if [[ -n $base ]]; then
      base=${base%/}/hallux
      mkdir -p -- "$base"
      chmod 700 -- "$base"
      HALLUX_TMP_DIR=$(mktemp -d "$base/$prog.XXXXXX")
    else
      base=${TMPDIR:-/tmp}
      HALLUX_TMP_DIR=$(mktemp -d "${base%/}/hallux.$prog.XXXXXX")
    fi

    HALLUX_RUNTIME_PID=$BASHPID
    export HALLUX_TMP_DIR HALLUX_RUNTIME_PID
    log_trace "Creating $HALLUX_TMP_DIR pid=$HALLUX_RUNTIME_PID"
  fi

  trap '_telemetry_on_exit $?; _cleanup_run_dir' EXIT
}

function _mktemp_reg() {
  local template="$1"
  local literal="$2"
  local tmp
  local prefix
  if [ -z "$literal" ]; then
    _ensure_workspace
    prefix="$HALLUX_TMP_DIR/"
  else
    prefix=""
  fi

  # macOS mktemp can fail when a path and complex template are passed together.
  # The "cheapest fix" for cross-platform compatibility is to use -u (unsafe/dry-run) 
  # with the full pattern, then create it using 'touch'. This avoids mkstemp errors.
  if ! tmp=$(mktemp "${prefix}${template}" 2>/dev/null); then
    # Fallback for macOS where mktemp is picky about templates:
    # Generate a unique path via -u, then touch it to create the file safely.
    tmp=$(mktemp -u "${prefix}${template%.*}XXXXXX.${1##*.}" 2>/dev/null || \
            mktemp -u "${prefix}${template}" 2>/dev/null)
  fi

  if [[ ! -f "$tmp" ]]; then
    touch "$tmp" 2>/dev/null || log_and_exit 1 "failed to create temp file: $tmp"
  fi

  log_debug "mktemp $tmp"
  MKTEMP_REG="$tmp"
  return 0
}

function _mktemp_reg_lit() {
    _mktemp_reg "$1" "1"
}

function _cleanup_run_dir() {
    # 1. Ensure we are in the owner process to prevent subshell interference
    [[ "$BASHPID" != "$HALLUX_RUNTIME_PID" ]] && return 0
    
    # 2. Use a local variable for the dir to avoid issues if HALLUX_TMP_DIR is unset mid-flight
    local target="$HALLUX_TMP_DIR"

    if [[ -n "$target" && -d "$target" ]]; then
        log_trace "Cleaning up workspace: $target"
        # 3. Use -- to prevent filenames starting with '-' from being treated as flags
        # and suppress errors in case another process beat us to it (the 'rm' race)
        if [ -n "$HX_KEEP_TEMP_FILES" ]; then
          log_warn "HX_KEEP_TEMP_FILES: $target"
        else
          rm -rf -- "$target" 2>/dev/null || true
        fi
    fi

    # 4. Unset the variable so subsequent calls don't try to re-clean or find a non-existent dir
    unset HALLUX_TMP_DIR
}

function _find_dot_hallux_dir () {
  # Respect the user's preference first
  if [[ -n "$HX_ROOT" ]]; then
    echo "${HX_ROOT%/}"
    return 0
  fi

  local current_dir
  current_dir="$(pwd)"

  # Traverse upward looking strictly for a .hallux workspace directory anchor.
  while [ "$current_dir" != "/" ]; do
    if [ -d "${current_dir}/.hallux" ]; then
      printf "%s/.hallux" "$current_dir"
      return 0
    fi
    current_dir="$(dirname "$current_dir")"
  done

  # Ultimate system-standard fallback location.
  echo "${HOME}/.config/hallux/"
  return 0
}


function _find_cache_dir () {
  if [ -n "$HX_NO_CACHE" ]; then
    return 0
  fi
  dot_hallux_dir="$(_find_dot_hallux_dir)"
  printf "%s/.cache" "$dot_hallux_dir"
}

function _find_old_cache_dir () {
  dot_hallux_dir="$(_find_dot_hallux_dir)"
  printf "%s/cache" "$dot_hallux_dir"
}

function _get_newest_cache_file() {
    local dir="$1"
    [[ -d "$dir" ]] || return 1
    
    if stat --version >/dev/null 2>&1; then
        # GNU find / Linux version
        find "$dir" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
    else
        # macOS / BSD version using stat
        find "$dir" -maxdepth 1 -type f -exec stat -f "%m %N" {} + | sort -rn | head -n 1 | cut -d' ' -f2-
    fi
}

# --- INFERENCE ---
function _infer_request_post() {
    local endpoint="$1"
    local request_file="$2"
    local api_key="$3"
    local -a auth_flags=()

    if [[ -n "$api_key" ]]; then
        auth_flags=(-H "Authorization: Bearer ${api_key}")
    fi

    curl --fail-with-body -sS -X POST "$endpoint" \
        "${auth_flags[@]}" \
        -H "Content-Type: application/json" \
        -d @"$request_file"
}

function _infer_request_streaming() {
    local endpoint="$1" request_file="$2" api_key="$3"
    local -a auth_flags=()
    [[ -n "$api_key" ]] && auth_flags=(-H "Authorization: Bearer ${api_key}")

    _mktemp_reg 'sse.XXXXXX'
    local sse="$MKTEMP_REG"

    # Phase 1: stream to file and show a progress pip every N SSE responses.
    (
        set -o pipefail

        jq '
            .stream = true
            | .stream_options = ((.stream_options // {}) + {include_usage: true})
        ' "$request_file" |
        curl --fail-with-body -sS -N -X POST "$endpoint" "${auth_flags[@]}" \
            -H "Content-Type: application/json" \
            -d @- |
        tee "$sse" |
        awk -v every="${HX_STREAMING_PIP_EVERY:-100}" \
            -v icon="${STREAMING_ICON}" '
            /^data: / && !/\[DONE\]/ {
                ++n
                if (n % every == 0) {
                    printf "%s", icon > "/dev/stderr"
                    print n
                }
            }
        ' |
        while read -r chunk_count; do
            emit_telemetry stream_pip "{\"chunk_count\": ${chunk_count}}"
        done
    ) || return 1

    # Phase 2: reassemble SSE chunks into a normal chat completion object.
    jq -R -s '
        split("\n")
        | map(sub("^data: "; "") | sub("\r$"; ""))
        | map(select(. != "" and . != "[DONE]"))
        | map(fromjson?)
        | select(length > 0)
        | . as $c

        | (
            [$c[].choices[]?.delta?.reasoning_content?
             | select(type == "string")]
            | join("")
        ) as $reasoning

        | {
            id: (
                [$c[].id? | select(. != null)]
                | last
            ),
            created: (
                [$c[].created? | select(. != null)]
                | last
            ),
            model: (
                [$c[].model? | select(. != null)]
                | last
            ),
            system_fingerprint: (
                [$c[].system_fingerprint? | select(. != null)]
                | last
            ),
            choices: [{
                index: 0,
                message: (
                    {
                        role: "assistant",
                        content: (
                            [$c[].choices[]?.delta?.content?
                             | select(type == "string")]
                            | join("")
                        )
                    }
                    +
                    if $reasoning != "" then
                        {reasoning_content: $reasoning}
                    else
                        {}
                    end
                ),
                finish_reason: (
                    [$c[].choices[]?.finish_reason?
                     | select(. != null)]
                    | last
                )
            }],
            usage: (
                [$c[].usage? | select(. != null)]
                | last
            ),
            timings: (
                [$c[].timings? | select(. != null)]
                | last
            ),
            object: "chat.completion"
        }
        | with_entries(select(.value != null))
    ' "$sse"
}

function _infer () {
  local tmp_json tmp_req last_role
  _mktemp_reg 'infer.XXXXXX.json' && tmp_json="$MKTEMP_REG"
  _mktemp_reg 'response.XXXXXX.json' && tmp_req="$MKTEMP_REG"

  # Read first line to check for header
  read -r first_line
  if [[ ! -w "$tmp_json" ]]; then
         log_and_exit 2 "_infer: cancelled"
  fi

  if [[ "$first_line" == "${PIPELINE_MAGIC_HEADER}" ]]; then
    log_trace "_infer: saw magic header"
    cat > "$tmp_json"
  else
    log_trace "_infer: no magic header"
    printf "%s\n" "$first_line" > "$tmp_json"
    cat >> "$tmp_json"
  fi

  # Contract: _infer takes a JSON array of chat messages.
  if ! jq -e 'type == "array"' < "$tmp_json" >/dev/null 2>&1; then
    [ -n "$LOG_QUERIES" ] && log_error "tmp_json=$(cat "$tmp_json")"
    log_and_exit 1 "_infer takes a JSON array of chat messages."
  fi

  # If already resolved, pass through unchanged.
  last_role=$(jq -r 'if length > 0 then .[-1].role // empty else empty end' < "$tmp_json")
  if [ "$last_role" != "user" ]; then
    cat "$tmp_json"
    return 0
  fi

  local api_key endpoint server_model

  api_key="${OPENAI_API_KEY:-}"
  endpoint="${VIA_API_CHAT_BASE}/v1/chat/completions"
  server_model="$(_get_model_name)"

  if [ -z "$server_model" ]; then
      log_warn "$VIA_API_CHAT_BASE has no default model loaded: using 'default'"
      server_model='default'
  fi

  log_info "model=$server_model"

  local enable_thinking="${ENABLE_THINKING:-true}"
  local reasoning_effort="${REASONING_EFFORT:-medium}"
  local thinking_budget="${THINKING_BUDGET:-}"

  if [[ "$enable_thinking" == "false" || "$reasoning_effort" == "none" || "$reasoning_effort" == "off" ]]; then
    enable_thinking="false"
    reasoning_effort="none"
    thinking_budget=0
  elif [[ -z "$thinking_budget" ]]; then
    case "$reasoning_effort" in
      low)      thinking_budget=2000 ;;
      medium)   thinking_budget=8000 ;;
      high)     thinking_budget=16384 ;;
      xhigh)    thinking_budget=32768 ;;
      *)        thinking_budget=8000 ;;
    esac
  fi

  jq \
    --arg server_model "$server_model" \
    --arg provider_order "${HX_PROVIDERS:-}" \
    --argjson thinking "$enable_thinking" \
    --argjson max_tokens "${VIA_MAX_TOKENS:-65536}" \
    --argjson thinking_budget "$thinking_budget" \
    --arg reasoning_effort "$reasoning_effort" \
    '{
      model: $server_model,
      messages: .,
      max_tokens: $max_tokens,
      chat_template_kwargs: {
        enable_thinking: $thinking,
        reasoning_effort: $reasoning_effort
      }
    }
    | if $thinking then
        . + { thinking_budget_tokens: $thinking_budget }
      else
        . + { reasoning_budget: 0 }
      end
    | if $provider_order == "" then .
      else . + {
        provider: {
          order: ($provider_order | split(",") | map(gsub("^\\s+|\\s+$"; ""))),
          allow_fallbacks: false
        }
      }
      end' < "$tmp_json" > "$tmp_req" || return 1

  local fingerprint request_hash cache_dir cache_file response_json

  fingerprint=$(printf "%s" "$server_model" | tr '/:' '__')
  request_hash=$(openssl dgst -sha256 < "$tmp_req" | awk '{print $2}')

  cache_dir=$(_find_cache_dir)
  old_cache_dir=$(_find_old_cache_dir)
  cache_file=""

  if [ -n "$cache_dir" ] && [ -d "$old_cache_dir" ]; then
      log_warn "migrating .hallux/cache -> .hallux/.cache: mv ${old_cache_dir} ${cache_dir}"
      mv "${old_cache_dir}" "${cache_dir}"
  fi

  if [ -n "$cache_dir" ]; then
      log_trace "Creating cache_dir=$cache_dir"
      mkdir -m 700 -p "$cache_dir"
      cache_file="${cache_dir}/${fingerprint}:${request_hash}.json"
  fi

  if [ -n "$cache_dir" ] && [ -f "$cache_file" ]; then
    log_trace "cache_file=$cache_file"
    emit_icon_tooltip "$CACHE_HIT_ICON" "file://${cache_file}"
    [ -n "$LOG_QUERIES" ] && log_trace "cached request==$(cat "$tmp_req")"
    response_json=$(cat "$cache_file")
  else
    [ -n "$LOG_QUERIES" ] && log_trace "request=$(cat "$tmp_req")"
    emit_icon_tooltip "$INFERENCE_ICON" "file://${tmp_req}"
    log_trace "endpoint=$endpoint"

    response_json=$(
      if [[ -n ${HX_STREAMING:-} ]]; then
        _infer_request_streaming "$endpoint" "$tmp_req" "$api_key"
      else
        _infer_request_post "$endpoint" "$tmp_req" "$api_key"
      fi
    ) || {
        return 1
    }

    [ -n "$LOG_QUERIES" ] && log_trace "response_json=$response_json"

    if jq -e '.choices[0]?.message?.reasoning_content != null' \
          <<< "$response_json" >/dev/null 2>&1
    then
        thinking_response="$(jq -e '.choices[0]?.message?.reasoning_content' <<< "$response_json")"
        thinking_response="${thinking_response:0:256}"
        emit_icon_tooltip "$THINK_ICON" "$thinking_response"
    fi
  fi

  local assistant_content
  assistant_content=$(
    printf "%s" "$response_json" | jq -er '
      .choices[0].message.content
      | select(type == "string" and length > 0)
    ' 2>/dev/null
  ) || {
      local dat
      dat=$(jq -c '{id,object,choices,error}' <<<"$response_json" 2>/dev/null)
      log_error "infer: empty or missing assistant content in chat completion response: ${dat}"
      return 1
  }

  # Only cache responses that passed validation.
  if [ -n "$cache_file" ] && [ ! -f "$cache_file" ]; then
    local tmp_cache
    _mktemp_reg_lit "${cache_file}.tmp.XXXXXX" && tmp_cache="$MKTEMP_REG"
    printf "%s" "$response_json" > "$tmp_cache" && mv "$tmp_cache" "$cache_file"
  fi

  local assistant_msg_json
  assistant_msg_json=$(printf "%s" "$assistant_content" | jq -R -s -c '{role: "assistant", content: .}')

  # Combine the original array with the new assistant message
  jq -s -c '.[0] + .[1:]' \
      <(cat "$tmp_json") \
      <(printf "%s" "$assistant_msg_json")

  return $?
}


# executes the previous bash command line again, but through bx and with stderr redirected.
# Use in a pipe such as `hx again | ask what went wrong`
function _hx_again() {
    local cmd
    cmd=$(fc -ln -1)
    # Note: We need it to execute inside bx.
    bx ${cmd/#bx /} 2>&1
}

# TODO: Find a better way to pick a model of multiple models are loaded
# TODO: `hx models` or `hx model` might take filtering arguments (words to require in model name, or in .architecture)
# 
function _get_model_name() {
    local model_names
    if [ -z "$model_names" ]; then
        model_names="$HX_MODEL"
    fi
    if [ -z "$model_names" ]; then
        model_names="$(curl -fsS "${VIA_API_CHAT_BASE}/models" "${AUTHORIZATION_PARAMS[@]}" | jq -r '
          .data[] | 
          select(
            .status.value == "loaded" and 
            (.architecture.input_modalities | index("text") != null) and 
            (.architecture.output_modalities | index("text") != null)
          ) | .id
        ')"
    fi
    if [ -z "$model_names" ] || [ "$model_names" == 'llama-server' ]; then
        model_names=$(curl -s "${VIA_API_MODEL_INFO_ENDPOINT}" "${AUTHORIZATION_PARAMS[@]}" | jq -r -e -r .model_name 2> /dev/null)
    fi
    if [ -z "$model_names" ] || [ "$model_names" == 'llama-server' ]; then
        model_names="gpt-3.5"
    fi
    printf "%s\n" "${model_names}" | head -1
    return 0
}

function _load_model() {
    local model="$1"
    if [[ -z "$model" ]]; then
        echo "Usage: _load_model <model_name>" >&2
        return 1
    fi

    log_info "Loading model: $model"
    local endpoint="${VIA_API_CHAT_BASE}/models/load"

    curl -fsS -X POST "$endpoint" \
        -H "Content-Type: application/json" \
        -d "$(printf '{"model": "%s"}' "$model")" > /dev/null || {
            log_error "Failed to load model: $model"
            return 1
        }

    echo "$GREEN_CHECK_ICON $model loaded" >&2
}

function _unload_model() {
    local model="$1"
    if [[ -z "$model" ]]; then
        echo "Usage: _unload_model <model_name>" >&2
        return 1
    fi

    log_info "Unloading model: $model"
    local endpoint="${VIA_API_CHAT_BASE}/models/unload"

    curl -fsS -X POST "$endpoint" \
        -H "Content-Type: application/json" \
        -d "$(printf '{"model": "%s"}' "$model")" > /dev/null || {
            log_error "Failed to unload model: $model"
            return 1
        }

    echo "${GREEN_CHECK_ICON} $model unloaded" >&2
}

function _strip_markdown_fence() {
    sed -e '1{/^```[A-Za-z0-9_-]*[[:space:]]*$/d;}' -e '${/^```[[:space:]]*$/d;}'
}

function _relative_path() {
    local base target common up="" down

    base="$(realpath "$1")"
    target="$(realpath "$2")"
    common="$base"

    if [[ "$base" == "$target" ]]; then
        printf '.\n'
        return 0
    fi

    while [[ "$target" != "$common" && "$target" != "$common/"* ]]; do
        common="$(dirname "$common")"
        up+="../"
    done

    down="${target#"$common"}"
    down="${down#/}"

    printf '%s%s\n' "$up" "$down"
}
