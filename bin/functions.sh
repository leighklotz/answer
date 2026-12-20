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
if [ -z "${VIA_API_CHAT_BASE:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/env.sh" ]; then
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
  if [[ -n "${HX_ROOT:-}" ]]; then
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
        # GNU find / Linux version
        find "$dir" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
    else
        # macOS / BSD version using stat
        find "$dir" -maxdepth 1 -type f -exec stat -f "%m %N" {} + | sort -rn | head -n 1 | cut -d' ' -f2-
    fi
}

# --- INFERENCE ---

# Transport guards shared by every call to the chat endpoint.
#
#   * --connect-timeout caps only connection establishment, never the response,
#     so a slow model is not penalised.
#   * --speed-limit/--speed-time abort a transfer that has been trickling less
#     than N bytes/sec for M seconds.  That is a *stall* detector, not a total
#     time cap: a long generation that keeps delivering tokens survives, while a
#     half-open socket behind a proxy does not.  This is the only guard that
#     works for SSE, where the connection stays open for minutes by design.
#
# Set HX_CURL_CONNECT_TIMEOUT / HX_CURL_SPEED_LIMIT / HX_CURL_SPEED_TIME to tune,
# or HX_CURL_MAX_TIME for a hard wall-clock ceiling on the whole request.
function _hx_curl_timeout_flags() {
  local -a flags=(
    --connect-timeout "${HX_CURL_CONNECT_TIMEOUT:-10}"
    --speed-limit "${HX_CURL_SPEED_LIMIT:-1}"
    --speed-time "${HX_CURL_SPEED_TIME:-120}"
  )
  if [ -n "${HX_CURL_MAX_TIME:-}" ] && [ "${HX_CURL_MAX_TIME}" -gt 0 ] 2>/dev/null; then
    flags+=(--max-time "${HX_CURL_MAX_TIME}")
  fi
  printf '%s\n' "${flags[@]}"
}

# HX_STREAMING is a tri-state knob: unset or empty means "use the default"
# (streaming is on by default), anything else is compared case-insensitively so
# `off`, `OFF` and `Off` all mean the same thing.  An unrecognised value is
# reported and falls back to the default instead of silently flipping behaviour.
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

# Dumps the head and tail of a captured response body into the log.  Used when a
# request or a stream fails, because --fail-with-body keeps the server's error
# document in the body and that is the only place the *reason* for a refusal
# appears (bad bearer token, no model loaded, unknown model id).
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

    # word-splitting is intended: the flags contain no quoted arguments.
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

    # Note: return 1, not log_and_exit.  This function runs inside a $( ) in
    # _infer, so an exit here would only kill the subshell and the caller would
    # report a different status than the one we printed.
    if ! _mktemp_reg 'sse.XXXXXX'; then
        log_error "_infer_request_streaming: cannot create temp file"
        return 1
    fi
    local sse="$MKTEMP_REG"

    timeout_flags=($(_hx_curl_timeout_flags))

    # Phase 1: stream to file and show a progress pip every N SSE responses.
    # The "data:" match tolerates the absence of the usual space, which some
    # proxies emit; without it the pips would never fire on a healthy stream.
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
        # With --fail-with-body a 4xx/5xx lands in $sse as the server's error
        # document, so it can be logged rather than thrown away.
        local rc=$?
        log_error "_infer_request_streaming: stream failed (exit ${rc})"
        _log_body_dump "$sse" "_infer_request_streaming"
        return 1
    }

    # Phase 2: reassemble SSE chunks into a normal chat completion object.
    #
    # Only lines beginning with "data:" are considered: SSE comments (": ping"),
    # "event:", "id:" and "retry:" lines are not JSON and would otherwise poison
    # the parse.  Chunks that do not parse as JSON objects are dropped, and if
    # *nothing* parses the function reports that loudly instead of handing back
    # an empty object that _infer would only describe as "empty content".
    local reassembled chunk_count data_line_count
    data_line_count=$(grep -c '^data:' "$sse" 2>/dev/null || true)

    reassembled=$(jq -R -s '
        [ split("\n")[]
          | select(startswith("data:"))
          | sub("^data:[ \t]*"; "")
          | sub("\r$"; "")
          | select(. != "" and . != "[DONE]")
        ] as $lines
        | ([$lines[] | fromjson? | select(type == "object")]) as $c
        | ($c | length) as $n
        | if $n == 0 then
            empty
          else
            $c | . as $c

            | (
                [ $c[]
                  | .choices[]?.delta?
                  | (.reasoning_content? // .reasoning?)
                  | select(type == "string")
                ]
                | join("")
            ) as $reasoning

            | (
                [ $c[]
                  | .choices[]?.delta?.content?
                  | select(type == "string")
                ]
                | join("")
            ) as $content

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
                            content: $content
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
          end
    ' "$sse")

    chunk_count=$(jq -r 'if type == "object" then 1 else 0 end' <<<"${reassembled:-}" 2>/dev/null || echo 0)
    if [ "${chunk_count:-0}" -eq 0 ]; then
        log_error "_infer_request_streaming: no parsable SSE chunks in response (${data_line_count:-0} 'data:' line(s) seen); the endpoint may not be speaking SSE"
        _log_body_dump "$sse" "_infer_request_streaming"
        return 1
    fi

    printf '%s\n' "$reassembled"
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
  if ! server_model="$(_get_model_name)"; then
      log_and_exit 1 "unable to resolve model name: set HX_MODEL or check VIA_API_CHAT_BASE/loaded models"
  fi

  # Streaming mode is resolved once for transport dispatch only; the cache
  # key below is seeded from the request file alone, so both modes share
  # one cache namespace.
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
      low)      thinking_budget=2000 ;;
      medium)   thinking_budget=4096 ;;
      high)     thinking_budget=8192 ;;
      xhigh)    thinking_budget=16384 ;;
      *)        thinking_budget=8192 ;;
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
  # The request file is identical in both modes (stream=true is injected by
  # the transport), so hash it directly: streaming and non-streaming calls
  # share a single cache namespace.  First writer wins -- a streamed
  # completion may cache an entry without timings/system_fingerprint that a
  # later non-streaming call replays; _infer never reads those fields, and
  # stats.sh guards their absence.  Dropping the former stream= seed
  # invalidates existing entries once; they refill on the next run.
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
    if [ -n "$LOG_QUERIES" ]; then
        log_trace "cached request=$(cat "$tmp_req")"
        log_trace "cached response=$(cat "$cache_file")"
    fi
    response_json=$(cat "$cache_file")
  else
    [ -n "$LOG_QUERIES" ] && log_trace "request=$(cat "$tmp_req")"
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


# --- TOOLS CACHE ---
# Result-cache helpers for bin/tools.sh (design-3 §5), shared so bx/decide can
# adopt them later. The cache stores raw engine stdout bytes, so a replay is
# byte-identical whether the output goes to `answer` (TTY) or straight down a
# pipe. Cache problems degrade with log_warn; the engine's exit code is always
# what the caller propagates (design-3 §2).

function _tools_cache_key() {
  # $1 -- seed describing the engine invocation: engine_opts + module specs +
  #        TOOLS_FLAGS + realpath(TOOLEX_SH), newline-separated.
  # $2 -- path to the spooled conversation JSON (PIPELINE_MAGIC_HEADER already
  #        stripped), keyed in the same sense as `ask` stdin (design-3 §4).
  # Prints the bare SHA-256 key (FIX 2); _tools_cache_path applies the toolex:
  # namespace. Returns 1 when the key cannot be computed.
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
  # $1 -- key from _tools_cache_key. Prints ${cache_dir}/toolex:<key>.json via
  # _find_cache_dir, so it resolves to $(hx root)/.cache, or prints nothing
  # when the key is empty or caching is disabled session-wide (HX_NO_CACHE).
  local key="$1" cache_dir
  if [ -z "$key" ]; then
    return 0
  fi
  cache_dir="$(_find_cache_dir)"
  if [ -z "$cache_dir" ]; then
    return 0
  fi
  printf "%s/toolex:%s.json" "$cache_dir" "$key"
}

function _tools_cache_get() {
  # $1 -- key from _tools_cache_key. Prints the cached body on a hit, with the
  # CACHE_HIT_ICON tooltip as in _infer; returns 1 on a miss.
  local key="$1" cache_file
  cache_file="$(_tools_cache_path "$key")"
  if [ -z "$cache_file" ] || [ ! -f "$cache_file" ]; then
    return 1
  fi
  log_trace "cache_file=$cache_file"
  emit_icon_tooltip "$CACHE_HIT_ICON" "file://${cache_file}"
  cat "$cache_file"
}

function _tools_cache_put() {
  # $1 -- key from _tools_cache_key; the validated engine output is read on
  # stdin. Stored atomically (*.tmp.XXXXXX + mv, the _infer race-safe pattern).
  # Degrades with log_warn and still returns 0: a cache write failure must
  # never change the caller's exit code.
  local key="$1" cache_file cache_dir tmp_cache
  cache_file="$(_tools_cache_path "$key")"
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
  # $1 -- key from _tools_cache_key. Removes the entry for that key, if any,
  # so a --refresh run leaves no stale entry behind when the engine fails
  # (design-3 §3). Degrades with log_warn.
  local key="$1" cache_file
  cache_file="$(_tools_cache_path "$key")"
  if [ -z "$cache_file" ]; then
    return 0
  fi
  if ! rm -f -- "$cache_file"; then
    log_warn "_tools_cache_del: could not remove $cache_file"
  fi
  return 0
}


# executes the previous bash command line again, but through bx and with stderr redirected.
# Use in a pipe such as `hx again | ask what went wrong`
function _hx_again() {
    local cmd
    cmd=$(fc -ln -1)
    # Note: We need it to execute inside bx.
    bx ${cmd/#bx /} 2>&1
}

# GETs a JSON endpoint and runs a jq filter over the response, keeping the
# diagnostics from both stages.
#
#   $1 -- URL to GET
#   $2 -- jq filter applied to the response body
#   $3 -- human readable label for $1, used in log messages
#
# curl's and jq's own error messages are captured rather than discarded and
# logged here, so that an unreachable or unauthorised endpoint can be told
# apart from an endpoint that answered fine but yielded no usable value.
#
# Two details matter for those diagnostics to actually survive:
#
#   * --fail-with-body, not -f.  Plain -f throws the error body away on 4xx/5xx
#     instead of discarding it.
#
#   * curl's and jq's stderr go to *separate* temp files.  Redirecting both
#     stages into one file truncates it, so a jq failure would silently
#     destroy the curl diagnostics that were captured earlier.
#
# Prints the filtered output on stdout and returns 0 when it is non-empty;
# returns 1 when the request, the filter, or the result is unusable.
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
    # --fail-with-body: keep the error payload on 4xx/5xx instead of discarding it.
    body="$(curl --fail-with-body -sS "$url" "${AUTHORIZATION_PARAMS[@]}" "${timeout_flags[@]}" 2>"$err")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_warn "${label}: curl failed (exit ${rc}): $(tr '\n' ' ' < "$err")" >&2
        # On a --fail-with-body failure $body holds the server's error document.
        if [ -n "$body" ]; then
            log_warn "${label}: response body: $(printf '%s' "$body" | tr '\n' ' ')" >&2
        fi
        rm -f -- "$err" "$jqerr"
        return 1
    fi

    rc=0
    name="$(printf '%s\n' "$body" | jq -r "$filter" 2>"$jqerr")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_warn "${label}: jq failed (exit ${rc}): $(tr '\n' ' ' < "$jqerr")" >&2
    fi

    rm -f -- "$err" "$jqerr"

    if [ "$rc" -ne 0 ]; then
        return 1
    fi

    if [ -z "$name" ]; then
        log_debug "${label}: no model name in response from $url" >&2
        return 1
    fi

    printf '%s\n' "$name"
    return 0
}

# Resolves the model name to use for inference.
#
# Resolution order:
#   1. $HX_MODEL (explicit override)
#   2. ${VIA_API_CHAT_BASE}/models -- first loaded, text-capable model
#   3. ${VIA_API_MODEL_INFO_ENDPOINT} -- only if that variable is set
#
# On success the first resolved name is printed and 0 is returned.  When no
# model can be resolved, a message is logged to stderr and 1 is returned.  No
# placeholder model is ever substituted: silently guessing a name would flow
# into the request body and the cache fingerprint.
#
# Transport-level problems (DNS, connection refused, HTTP 5xx, unparseable
# JSON) are reported by _fetch_model_name before the resolution gives up, so
# the operator can tell "nothing is listening" from "nothing is loaded".
#
# TODO: Find a better way to pick a model when multiple models are loaded
# TODO: `hx models` or `hx model` might take filtering arguments (words to require or to exclude in model name, or in .architecture)
function _get_model_name() {
    local model_names endpoint

    # 1. Explicit override wins; no network call needed.
    if [ -n "${HX_MODEL:-}" ]; then
        model_names="$HX_MODEL"
    fi

    # 2. Ask the server for the first loaded, text-capable model.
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

    # 3. Fall back to the model-info endpoint, if it is configured at all.
    if [[ ( -z "$model_names" || "$model_names" == 'llama-server' ) && -n "${VIA_API_MODEL_INFO_ENDPOINT:-}" ]]; then
        endpoint="${VIA_API_MODEL_INFO_ENDPOINT}"
        model_names="$(_fetch_model_name "$endpoint" '.model_name // empty' "$endpoint")" || model_names=""
    fi

    # Only the first resolved name is used.
    model_names="$(printf "%s\n" "$model_names" | head -1)"

    if [ -z "$model_names" ] || [ "$model_names" == 'llama-server' ]; then
        log_error "unable to resolve model name: HX_MODEL is unset and ${VIA_API_CHAT_BASE}/models returned no text-capable loaded model (see the curl/jq diagnostics above if the endpoint was unreachable)"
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
