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

# Parse arguments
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
            break # Stop parsing if an unknown argument is found
            ;;
    esac
done

# Read stdin and pass through the core infer engine to guarantee a resolved state.

resolved_history=$(_infer)
if [[ $? -ne 0 ]]; then
   if [[ -n "${LOG_QUERIES}" ]]; then
       printf -v msg "Cannot extract assistant message content from\n%s\n" "$resolved_history"
       log_and_exit 1 "$msg"
   else
       log_and_exit 1 "Inference failed."
   fi
fi

# Print a newline to stderr to move the cursor past the cache icons
# before the final output is printed to stderr console, unless icons are suppressed.
if [[ -t 1 && "${HX_ICON_STYLE}" != 'none' ]]; then
  printf '\n' >&2
fi

# Extract strictly the text string content of the final assistant response.
assistant_text=$(jq -r '.[-1].content | select (. != null) | tostring // empty' <<< "$resolved_history")

if [ -z "$assistant_text" ] || [ "$assistant_text" = "null" ]; then
   if [[ -n "${LOG_QUERIES}" ]]; then
       printf -v msg "Cannot extract assistant message content from\n%s\n" "$resolved_history"
       log_and_exit 1 "$msg"
   else
       log_and_exit 1 "Cannot extract assistant message content."
   fi
fi

# --tee
# If --tee is active, always output the text preview to stderr for human readability.
if [[ $RAW_TEE_MODE -eq 1 ]]; then
    # stderr: assistant text
    emit_icon_tooltip "${TEE_ICON}" "${assistant_text:0:32}"
    printf '%s\n' "$assistant_text" >&2
fi

if [[ $MARKDOWN_TEE_MODE -eq 1 ]]; then
    # stderr: assistant text piped through markdown viewer
    emit_icon_tooltip "${TEE_ICON}${MARKDOWN_ICON}" "${assistant_text:0:32}"
    printf '%s\n' "$assistant_text" | $ANSWER_MD_COMMAND >&2
fi

# stdout text/json
if [[ $JSON_MODE -eq 1 ]]; then
    # stdout: the full JSON conversation array preceded by the magic header for pipeline continuity.
    printf "%s\n%s\n" "${PIPELINE_MAGIC_HEADER}" "${resolved_history}"
elif [[ -t 1 && -n "$HX_MD" ]]; then
    # stdout: assistant response piped through markdown viewer
    printf '%s\n' "$assistant_text" | $HX_MD
else
    # stdout: raw
    printf '%s\n' "$assistant_text"
fi
