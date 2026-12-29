#!/usr/bin/env -S bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

# Require stdin so interactive invocation fails fast instead of blocking.
if [ -t 0 ]; then
  log_and_exit 1 "No stdin detected. Pipe conversation history or input text into answer."
fi

ANSWER_MD_COMMAND='lowdown -t term'
RAW_TEE_MODE=0
MARKDOWN_TEE_MODE=0
JSON_MODE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--tee)
            RAW_TEE_MODE=1
            shift
            ;;
        -m|--markdown-tee)
            MARKDOWN_TEE_MODE=1
            shift
            ;;
        -j|--json)
            JSON_MODE=1
            shift
            ;;
        *)
            break
            ;;
    esac
done

# Resolve user turns and tool results through the core inference engine.
# Tool-call requests themselves remain pending for the tools filter; answer
# must never mistake their null content (or a raw tool result) for final text.
resolved_history=$(_infer)
infer_rc=$?
if [[ $infer_rc -ne 0 ]]; then
   if [[ -n "${LOG_QUERIES:-}" ]]; then
       printf -v msg "Cannot resolve conversation history from\n%s\n" "$resolved_history"
       log_and_exit 1 "$msg"
   else
       log_and_exit 1 "Inference failed."
   fi
fi

resolved_state=$(_conversation_state <<< "$resolved_history")
if [[ "$resolved_state" == "tools" ]]; then
    log_and_exit 1 "Assistant tool calls are still pending; pipe the history through tools before answer."
elif [[ "$resolved_state" != "resolved" ]]; then
    log_and_exit 1 "Conversation did not resolve to a final assistant text response (state: $resolved_state)."
fi

# Move the cursor past cache icons before final terminal output.
if [[ -t 1 && "${HX_ICON_STYLE:-}" != 'none' ]]; then
  printf '\n' >&2
fi

# Extract strictly the text string content of the final assistant response.
assistant_text=$(jq -r '.[-1].content | select(type == "string")' <<< "$resolved_history")

if [ -z "$assistant_text" ]; then
   if [[ -n "${LOG_QUERIES:-}" ]]; then
       printf -v msg "Cannot extract assistant message content from\n%s\n" "$resolved_history"
       log_and_exit 1 "$msg"
   else
       log_and_exit 1 "Cannot extract assistant message content."
   fi
fi

if [[ $RAW_TEE_MODE -eq 1 ]]; then
    emit_icon_tooltip "${TEE_ICON}" "${assistant_text:0:32}"
    printf '%s\n' "$assistant_text" >&2
fi

if [[ $MARKDOWN_TEE_MODE -eq 1 ]]; then
    emit_icon_tooltip "${TEE_ICON}${MARKDOWN_ICON}" "${assistant_text:0:32}"
    printf '%s\n' "$assistant_text" | $ANSWER_MD_COMMAND >&2
fi

if [[ $JSON_MODE -eq 1 ]]; then
    printf "%s\n%s\n" "${PIPELINE_MAGIC_HEADER}" "${resolved_history}"
elif [[ -t 1 && -n "${HX_MD:-}" ]]; then
    printf '%s\n' "$assistant_text" | $HX_MD
else
    printf '%s\n' "$assistant_text"
fi
