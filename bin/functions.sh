# shellcheck shell=bash

# Shared functions for the answer pipeline filters.

if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "$0: ERROR: bash 4 or later is required (running ${BASH_VERSION})." >&2
    return 1 2>/dev/null
fi

if ! command -v ask.sh &> /dev/null; then
    echo "$0: WARN: ask.sh is not on the PATH.  Please add the directory containing ask.sh to your PATH environment variable." >&2
fi

if [ -z "${VIA_API_CHAT_BASE:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/env.sh" ]; then
    source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
fi

PIPELINE_MAGIC_HEADER="Content-Type: application/x-llm-history+json"
PIPELINE_TEXT_CONVO_HEADER="Content-Type: text/x-llm-history+plain"
PIPELINE_REASONING_CONVO_HEADER="Content-Type: text/x-llm-reasoning+plain"
PIPELINE_TEXT_PLAIN_HEADER="Content-Type: text/plain"


# --- SHARED WORKSPACE SETUP ---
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

  trap '_cleanup_run_dir' EXIT
}

function _mktemp_reg() {
  local template="$1"
  local literal="${2:-}"
  local tmp
  local prefix
  if [ -z "$literal" ]; then
    _ensure_workspace
    prefix="$HALLUX_TMP_DIR/"
  else
    prefix=""
  fi

  if ! tmp=$(mktemp "${prefix}${template}" 2>/dev/null); then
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
    [[ "$BASHPID" != "$HALLUX_RUNTIME_PID" ]] && return 0
    local target="$HALLUX_TMP_DIR"

    if [[ -n "$target" && -d "$target" ]]; then
        log_trace "Cleaning up workspace: $target"
        if [ -n "${HX_KEEP_TEMP_FILES:-}" ]; then
          log_warn "HX_KEEP_TEMP_FILES: $target"
        else
          rm -rf -- "$target" 2>/dev/null || true
        fi
    fi

    unset HALLUX_TMP_DIR
}

function _find_dot_hallux_dir () {
  if [[ -n "${HX_ROOT:-}" ]]; then
    echo "${HX_ROOT%/}"
    return 0
  fi

  local current_dir
  current_dir="$(pwd)"

  while [ "$current_dir" != "/" ]; do
    if [ -d "${current_dir}/.hallux" ]; then
      printf "%s/.hallux" "$current_dir"
      return 0
    fi
    current_dir="$(dirname "$current_dir")"
  done

  echo "${HOME}/.config/hallux/"
  return 0
}

function _find_cache_dir () {
  if [ -n "${HX_NO_CACHE:-}" ]; then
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
        find "$dir" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
    else
        find "$dir" -maxdepth 1 -type f -exec stat -f "%m %N" {} + | sort -rn | head -n 1 | cut -d' ' -f2-
    fi
}

# --- CONVERSATION STATE MACHINE ---
#
# Print one of: inference, tools, resolved, invalid.
#   final user                         -> inference needed
#   final tool                         -> follow-up inference needed
#   final assistant with tool_calls    -> tool execution needed
#   final assistant with text content  -> resolved
# Empty/malformed histories and all other final roles are invalid.
function _conversation_state() {
  local state
  state=$(jq -r '
    def valid_tool_call:
      if type != "object" then false
      elif (.id? | type) != "string" then false
      elif (.id | length) == 0 then false
      elif (.function? | type) != "object" then false
      elif (.function.name? | type) != "string" then false
      elif (.function.name | length) == 0 then false
      else (.function.arguments? | type) == "string"
      end;

    def valid_message:
      if type != "object" then false
      elif (.role? | type) != "string" then false
      elif (.role == "system" or .role == "user") then
        (.content? | type) == "string"
      elif .role == "tool" then
        (.content? | type) == "string" and (.tool_call_id? | type) == "string"
      elif .role == "assistant" then
        if .content? != null and (.content? | type) != "string" then false
        elif has("tool_calls") and .tool_calls != null and (.tool_calls | type) != "array" then false
        elif ((.tool_calls // []) | any(.[]; valid_tool_call | not)) then false
        elif ((.tool_calls // []) | length) == 0 and .content == null then false
        else true
        end
      else false
      end;

    if type != "array" or length == 0 then
      "invalid"
    elif any(.[]; valid_message | not) then
      "invalid"
    else
      .[-1] as $last
      | if $last.role == "user" or $last.role == "tool" then
          "inference"
        elif $last.role == "assistant" then
          if (($last.tool_calls // []) | length) > 0 then
            "tools"
          elif ($last.content? | type) == "string" and ($last.content | length) > 0 then
            "resolved"
          else
            "invalid"
          end
        else
          "invalid"
        end
    end
  ' 2>/dev/null) || state="invalid"
  printf '%s\n' "${state:-invalid}"
}

# --- INFERENCE ---
function _hx_curl_timeout_flags() {
  local -a flags=(
    --connect-timeout "${HX_CURL_CONNECT_TIMEOUT:-10}"
    --speed-limit "${HX_CURL_SPEED_LIMIT:-1}"
    --speed-time "${HX_CURL_SPEED_TIME:-300}"
  )
  if [ -n "${HX_CURL_MAX_TIME:-}" ] && [ "${HX_CURL_MAX_TIME}" -gt 0 ] 2>/dev/null; then
    flags+=(--max-time "${HX_CURL_MAX_TIME}")
  fi
  printf '%s\n' "${flags[@]}"
}

function _streaming_enabled() {
  local raw="${HX_STREAMING:-}"
  case "${raw,,}" in
    ""|default|auto|1|true|yes|on)  return 0 ;;
    0|false|no|off)                 return 1 ;;
    *)
      log_warn "HX_STREAMING='${raw}' is not a boolean; using the default (streaming on).  Accepts 0/false/no/off to disable."
      return 0
      ;;
  esac
}

function _log_body_dump() {
  local file="$1" label="$2"
  [ -s "$file" ] || return 0
  log_warn "${label}: body head: $(head -c 256 "$file" | tr '\n' ' ')"
  log_warn "${label}: body tail: $(tail -c 512 "$file" | tr '\n' ' ')"
}

function _infer_request_post() {
    local endpoint="$1"
    local request_file="$2"
    local api_key="$3"
    local -a auth_flags=() timeout_flags

    if [[ -n "$api_key" ]]; then
        auth_flags=(-H "Authorization: Bearer ${api_key}")
    fi

    timeout_flags=($(_hx_curl_timeout_flags))

    curl --fail-with-body -sS -X POST "$endpoint" \
        "${auth_flags[@]}" \
        "${timeout_flags[@]}" \
        -H "Content-Type: application/json" \
        -d @"$request_file"
}

function _infer_request_streaming() {
    local endpoint="$1" request_file="$2" api_key="$3"
    local -a auth_flags=() timeout_flags
    [[ -n "$api_key" ]] && auth_flags=(-H "Authorization: Bearer ${api_key}")

    if ! _mktemp_reg 'sse.XXXXXX'; then
        log_error "_infer_request_streaming: cannot create temp file"
        return 1
    fi
    local sse="$MKTEMP_REG"

    timeout_flags=($(_hx_curl_timeout_flags))

    (
        set -o pipefail
        jq '
            .stream = true
            | .stream_options = ((.stream_options // {}) + {include_usage: true})
        ' "$request_file" |
        curl --fail-with-body -sS -N -X POST "$endpoint" "${auth_flags[@]}" \
            "${timeout_flags[@]}" \
            -H "Content-Type: application/json" \
            -d @- |
        tee "$sse" |
        awk -v every="${HX_STREAMING_PIP_EVERY:-100}" \
            -v icon="${STREAMING_ICON}" '
            /^data:[ \t]*/ && !/\[DONE\]/ {
                ++n
                if (n % every == 0)
                    printf "%s", icon > "/dev/stderr"
            }
        ' > /dev/null
    ) || {
        local rc=$?
        log_error "_infer_request_streaming: stream failed (exit ${rc})"
        _log_body_dump "$sse" "_infer_request_streaming"
        return 1
    }

    # Reassemble content, reasoning, and native tool-call deltas.  Malformed
    # data chunks are errors rather than silently incomplete responses.
    local reassembled data_line_count
    data_line_count=$(grep -c '^data:' "$sse" 2>/dev/null || true)

    if ! reassembled=$(jq -R -s '
        [ split("\n")[]
          | select(startswith("data:"))
          | sub("^data:[ \t]*"; "")
          | sub("\r$"; "")
          | select(. != "" and . != "[DONE]")
        ] as $lines
        | if ($lines | length) == 0 then
            empty
          else
            [$lines[]
             | fromjson
             | if type == "object" then . else error("SSE data chunk is not an object") end
            ] as $c
            | [$c[]
               | .choices?
               | if type == "array" then .[0] // empty else empty end
               | select(type == "object")
              ] as $choices
            | [$choices[] | .delta? | select(type == "object")] as $deltas
            | ([$deltas[] | (.reasoning_content? // .reasoning?) | select(type == "string")]) as $reasoning_parts
            | ([$deltas[] | .content? | select(type == "string")]) as $content_parts
            | ([$deltas[]
                | if has("tool_calls") then
                    .tool_calls
                    | if type == "array" then .[] else error("SSE tool_calls is not an array") end
                  else empty end
                | if type == "object" then . else error("SSE tool call is not an object") end
              ]) as $call_deltas
            | (if ($call_deltas | length) > 0 then
                 $call_deltas
                 | group_by(.index // 0)
                 | map(
                     . as $group
                     | {
                         index: ($group[0].index // 0),
                         id: ([$group[].id? | select(. != null)] | if length > 0 then .[-1] else null end),
                         type: ([$group[].type? | select(. != null)] | if length > 0 then .[-1] else "function" end),
                         function: {
                           name: ([$group[].function?.name? | select(type == "string")] | join("")),
                           arguments: ([$group[].function?.arguments? | select(type == "string")] | join(""))
                         }
                       }
                     | with_entries(select(.value != null))
                   )
               else [] end) as $tool_calls
            | ({
                 role: "assistant",
                 content: (if ($content_parts | length) > 0 then ($content_parts | join("")) else null end)
               }
               + if ($reasoning_parts | length) > 0 then
                   {reasoning_content: ($reasoning_parts | join(""))}
                 else {} end
               + if ($tool_calls | length) > 0 then
                   {tool_calls: $tool_calls}
                 else {} end) as $message
            | {
                id: ([$c[].id? | select(. != null)] | if length > 0 then .[-1] else null end),
                created: ([$c[].created? | select(. != null)] | if length > 0 then .[-1] else null end),
                model: ([$c[].model? | select(. != null)] | if length > 0 then .[-1] else null end),
                system_fingerprint: ([$c[].system_fingerprint? | select(. != null)] | if length > 0 then .[-1] else null end),
                choices: [{
                  index: 0,
                  message: $message,
                  finish_reason: ([$choices[].finish_reason? | select(. != null)] | if length > 0 then .[-1] else null end)
                }],
                usage: ([$c[].usage? | select(. != null)] | if length > 0 then .[-1] else null end),
                timings: ([$c[].timings? | select(. != null)] | if length > 0 then .[-1] else null end),
                object: "chat.completion"
              }
              | with_entries(select(.value != null))
          end
    ' "$sse"); then
        log_error "_infer_request_streaming: malformed SSE data chunk"
        _log_body_dump "$sse" "_infer_request_streaming"
        return 1
    fi

    if ! jq -e 'type == "object"' <<<"${reassembled:-}" >/dev/null 2>&1; then
        log_error "_infer_request_streaming: no parsable SSE chunks in response (${data_line_count:-0} 'data:' line(s) seen); the endpoint may not be speaking SSE"
        _log_body_dump "$sse" "_infer_request_streaming"
        return 1
    fi

    printf '%s\n' "$reassembled"
}

function _infer () {
  local tmp_json tmp_req
  _mktemp_reg 'infer.XXXXXX.json' && tmp_json="$MKTEMP_REG"
  _mktemp_reg 'response.XXXXXX.json' && tmp_req="$MKTEMP_REG"

  read -r first_line
  if [[ ! -w "$tmp_json" ]]; then
         log_error "_infer: cancelled"
         return 1
  fi

  if [[ "$first_line" == "${PIPELINE_MAGIC_HEADER}" ]]; then
    log_trace "_infer: saw magic header"
    cat > "$tmp_json"
  else
    log_trace "_infer: no magic header"
    printf "%s\n" "$first_line" > "$tmp_json"
    cat >> "$tmp_json"
  fi

  if ! jq -e 'type == "array"' < "$tmp_json" >/dev/null 2>&1; then
    [ -n "${LOG_QUERIES:-}" ] && log_error "tmp_json=$(cat "$tmp_json")"
    log_error "_infer takes a JSON array of chat messages."
    return 1
  fi

  local state
  state=$(_conversation_state < "$tmp_json")
  case "$state" in
    resolved|tools)
      # Text is already resolved; tool calls belong to the tools filter.
      cat "$tmp_json"
      return 0
      ;;
    inference)
      ;;
    *)
      log_error "_infer: invalid conversation state: $state"
      return 1
      ;;
  esac

  local api_key endpoint server_model
  api_key="${OPENAI_API_KEY:-}"
  endpoint="${VIA_API_CHAT_BASE}/v1/chat/completions"
  if ! server_model="$(_get_model_name)"; then
      log_error "unable to resolve model name: set HX_MODEL or check VIA_API_CHAT_BASE/loaded models"
      return 1
  fi

  local use_streaming=1
  if _streaming_enabled; then use_streaming=1; else use_streaming=0; fi
  log_debug "streaming=${use_streaming}"
  log_info "model=$server_model"

  local enable_thinking="${ENABLE_THINKING:-true}"
  local reasoning_effort="${REASONING_EFFORT:-high}"
  local thinking_budget="${THINKING_BUDGET:-}"

  if [[ "$enable_thinking" == "false" || "$reasoning_effort" == "none" || "$reasoning_effort" == "off" ]]; then
    enable_thinking="false"
    reasoning_effort="none"
    thinking_budget=0
  elif [[ -z "$thinking_budget" ]]; then
    case "$reasoning_effort" in
      none)      thinking_budget=0 ;;
      low)       thinking_budget=2000 ;;
      medium)    thinking_budget=4096 ;;
      high)      thinking_budget=8192 ;;
      xhigh)     thinking_budget=16384 ;;
      *)         thinking_budget=8192 ;;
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
        . + { reasoning_budget_tokens: $thinking_budget }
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
  request_hash=$(openssl dgst -sha256 "$tmp_req" | awk '{print $2}')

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
    if [ -n "${LOG_QUERIES:-}" ]; then
        log_trace "cached request=$(cat "$tmp_req")"
        log_trace "cached response=$(cat "$cache_file")"
    fi
    response_json=$(cat "$cache_file")
  else
    [ -n "${LOG_QUERIES:-}" ] && log_trace "request=$(cat "$tmp_req")"
    emit_icon_tooltip "$INFERENCE_ICON" "file://${tmp_req}"
    log_trace "endpoint=$endpoint"

    response_json=$(
        if [ "$use_streaming" -eq 1 ]; then
            _infer_request_streaming "$endpoint" "$tmp_req" "$api_key"
        else
            _infer_request_post "$endpoint" "$tmp_req" "$api_key"
        fi
    ) || {
        # The transport has already logged the body and the exit status; the
        # response is unusable, so stop before the cache can record it.
        return 1
    }

    [ -n "${LOG_QUERIES:-}" ] && log_trace "response_json=$response_json"

    if jq -e '.choices[0]?.message?.reasoning_content != null' \
          <<< "$response_json" >/dev/null 2>&1
    then
        thinking_response="$(jq -e '.choices[0]?.message?.reasoning_content' <<< "$response_json")"
        thinking_response="${thinking_response:0:256}"
        emit_icon_tooltip "$THINK_ICON" "$thinking_response"
    fi
  fi

  # Validate before caching/appending.  Tool calls may have null content;
  # ordinary text responses must have a nonempty string.
  local assistant_msg_json
  assistant_msg_json=$(jq -c -e '
    def valid_tool_call:
      if type != "object" then false
      elif (.id? | type) != "string" then false
      elif (.id | length) == 0 then false
      elif (.function? | type) != "object" then false
      elif (.function.name? | type) != "string" then false
      elif (.function.name | length) == 0 then false
      else (.function.arguments? | type) == "string"
      end;
    .choices[0].message
    | select(type == "object" and .role == "assistant")
    | select(.content? == null or (.content? | type) == "string")
    | select((has("tool_calls") | not) or .tool_calls == null or (.tool_calls | type) == "array")
    | select((.tool_calls // []) | all(.[]; valid_tool_call))
    | if ((.tool_calls // []) | length) > 0 then
        .
      elif (.content? | type) == "string" and (.content | length) > 0 then
        .
      else
        empty
      end
  ' <<< "$response_json" 2>/dev/null) || {
      local dat
      dat=$(jq -c '{id,object,choices,error}' <<<"$response_json" 2>/dev/null)
      log_error "infer: invalid or empty assistant message in chat completion response: ${dat}"
      return 1
  }

  if [ -n "$cache_file" ] && [ ! -f "$cache_file" ]; then
    local tmp_cache
    _mktemp_reg_lit "${cache_file}.tmp.XXXXXX" && tmp_cache="$MKTEMP_REG"
    printf "%s" "$response_json" > "$tmp_cache" && mv "$tmp_cache" "$cache_file"
  fi

  # Preserve tool_calls, reasoning_content, and provider-specific fields.
  jq -c --argjson assistant "$assistant_msg_json" '. + [$assistant]' "$tmp_json"
}


# --- TOOLS CACHE ---
function _tools_cache_key() {
  local seed="$1" convo="$2" hash
  if [ -z "$seed" ] || [ ! -r "$convo" ]; then
    return 1
  fi
  hash=$( { printf "%s\n" "$seed"; cat "$convo"; } | openssl dgst -sha256 | awk '{print $2}' ) || return 1
  if [ -z "$hash" ]; then
    return 1
  fi
  printf "%s" "$hash"
}

function _tools_cache_path() {
  local key="$1" cache_dir
  if [ -z "$key" ]; then
    return 0
  fi
  cache_dir=$(_find_cache_dir)
  if [ -z "$cache_dir" ]; then
    return 0
  fi
  printf "%s/toolex:%s.json" "$cache_dir" "$key"
}

function _tools_cache_get() {
  local key="$1" cache_file
  cache_file=$(_tools_cache_path "$key")
  if [ -z "$cache_file" ] || [ ! -f "$cache_file" ]; then
    return 1
  fi
  log_trace "cache_file=$cache_file"
  emit_icon_tooltip "$CACHE_HIT_ICON" "file://${cache_file}"
  cat "$cache_file"
}

function _tools_cache_put() {
  local key="$1" cache_file cache_dir tmp_cache
  cache_file=$(_tools_cache_path "$key")
  if [ -z "$cache_file" ]; then
    return 0
  fi
  cache_dir="${cache_file%/*}"
  if ! mkdir -m 700 -p "$cache_dir"; then
    log_warn "_tools_cache_put: cannot create $cache_dir"
    return 0
  fi
  _mktemp_reg_lit "${cache_file}.tmp.XXXXXX" && tmp_cache="$MKTEMP_REG" || {
    log_warn "_tools_cache_put: cannot create temp file for $cache_file"
    return 0
  }
  if cat > "$tmp_cache" && mv "$tmp_cache" "$cache_file"; then
    return 0
  fi
  rm -f -- "$tmp_cache" 2>/dev/null
  log_warn "_tools_cache_put: failed to store $cache_file"
  return 0
}

function _tools_cache_del() {
  local key="$1" cache_file
  cache_file=$(_tools_cache_path "$key")
  if [ -z "$cache_file" ]; then
    return 0
  fi
  if ! rm -f -- "$cache_file"; then
    log_warn "_tools_cache_del: could not remove $cache_file"
  fi
  return 0
}

function _hx_again() {
    local cmd
    cmd=$(fc -ln -1)
    bx ${cmd/#bx /} 2>&1
}

function _fetch_model_name() {
    local url="$1" filter="$2" label="$3"
    local err jqerr rc body name
    local -a timeout_flags

    timeout_flags=($(_hx_curl_timeout_flags))

    if ! _mktemp_reg 'modelname.err.XXXXXX'; then
        return 1
    fi
    err="$MKTEMP_REG"

    if ! _mktemp_reg 'modelname.jqerr.XXXXXX'; then
        rm -f -- "$err"
        return 1
    fi
    jqerr="$MKTEMP_REG"

    rc=0
    body="$(curl --fail-with-body -sS "$url" "${AUTHORIZATION_PARAMS[@]}" "${timeout_flags[@]}" 2>"$err")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_warn "${label}: curl failed (exit ${rc}): $(tr '\n' ' ' < "$err")" >&2
        if [ -n "$body" ]; then
            log_warn "${label}: response body: $(printf '%s' "$body" | tr '\n' ' ')" >&2
        fi
        rm -f -- "$err" "$jqerr"
        return 1
    fi

    rc=0
    name="$(printf "%s\n" "$body" | jq -r "$filter" 2>"$jqerr")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_warn "${label}: jq failed (exit ${rc}): $(tr '\n' ' ' < "$jqerr")" >&2
    fi

    rm -f -- "$err" "$jqerr"

    if [ "$rc" -ne 0 ] || [ -z "$name" ]; then
        return 1
    fi

    printf "%s\n" "$name"
    return 0
}

function _get_model_name() {
    local model_names endpoint

    if [ -n "${HX_MODEL:-}" ]; then
        model_names="$HX_MODEL"
    fi

    if [ -z "$model_names" ]; then
        endpoint="${VIA_API_CHAT_BASE}/models"
        model_names="$(_fetch_model_name "$endpoint" '
          .data[] |
          select(
            .status.value == "loaded" and
            (.architecture.input_modalities | index("text") != null) and
            (.architecture.output_modalities | index("text") != null)
          ) | .id
        ' "$endpoint")" || model_names=""
    fi

    if [[ ( -z "$model_names" || "$model_names" == 'llama-server' ) && -n "${VIA_API_MODEL_INFO_ENDPOINT:-}" ]]; then
        endpoint="${VIA_API_MODEL_INFO_ENDPOINT}"
        model_names="$(_fetch_model_name "$endpoint" '.model_name // empty' "$endpoint")" || model_names=""
    fi

    model_names="$(printf "%s\n" "$model_names" | head -1)"

    if [ -z "$model_names" ] || [ "$model_names" == 'llama-server' ]; then
        log_error "unable to resolve model name: HX_MODEL is unset and ${VIA_API_CHAT_BASE}/models returned no text-capable loaded model"
        return 1
    fi

    printf "%s\n" "$model_names"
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

    down="${target#"${common}"}"
    down="${down#/}"

    printf '%s%s\n' "$up" "$down"
}
