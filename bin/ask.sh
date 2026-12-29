#!/usr/bin/env -S bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE}")")"

source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

# --- ARGUMENT PARSING ---
USE_SYSTEM_MSG=false
PLAIN_INPUT=""
TEE_MODE=""
ANSWER_MODE=""
PLAIN_INPUT_ATTACHMENT_SEPARATOR="\n\n"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --input) PLAIN_INPUT="1"; shift ;;
        --use-system-message) USE_SYSTEM_MSG=true; shift ;;
        --tee | -t) TEE_MODE="1"; shift ;;
        --answer) ANSWER_MODE="1"; shift ;;
        --) break ;;
        --help) echo "Usage: ask [-i|--input] [--use-system-message] [--tee|-t] [prompt]" >&2; exit 0;;
        --*|-*)
            echo "ask: unrecognized option $1" >&2
            echo "Usage: ask [-i|--input] [--use-system-message] [--tee|-t] [prompt]" >&2
            exit 1
            ;;
        *) break ;;
    esac
done

prompt="$*"

# --- INPUT HANDLING & HISTORY BUILDING ---
# If stdin is a pipe OR if we are in a TTY and -i was specified
if [[ ! -t 0 || "$PLAIN_INPUT" == "1" ]]; then
    _mktemp_reg 'ask.XXXXXX.txt' && stdin_tmp="$MKTEMP_REG"

    # Prompt if we are in a TTY and -i was specified
    if [[ -t 0 && "$PLAIN_INPUT" == "1" ]]; then
        printf "%s Give input followed by Ctrl-D:\n" "$USER_INPUT_ICON" >&2
    fi

    # Read STDIN
    log_trace "stdin_temp=$stdin_tmp"
    cat > "$stdin_tmp"

    is_history=false
    # If we are not in "-i" mode, check if the input is a history continuation
    if [[ "$PLAIN_INPUT" != "1" ]]; then
        first_line=""
        IFS= read -r first_line < "$stdin_tmp" || true
        if [[ ! -r "$stdin_tmp" ]]; then
            log_and_exit 2 "ask: cancelled"
        fi
        if [[ "$first_line" == "${PIPELINE_MAGIC_HEADER}" ]]; then
            is_history=true
        fi
    fi

    if [[ "$PLAIN_INPUT" == "1" ]]; then
        # MODE: Plain Input (via -i or manual stdin)
        messages=$(jq -n \
                      --arg p "$prompt" \
                      --rawfile c "$stdin_tmp" \
                      --arg separator "$PLAIN_INPUT_ATTACHMENT_SEPARATOR" \
                      '[{role: "user", content: ($p + $separator + $c)}]')
    elif [[ "$is_history" == true ]]; then
        # MODE: Conversation History (JSON)
        _mktemp_reg "ask.XXXXXX.json" && clean_stdin_tmp="$MKTEMP_REG"

        tail -n +2 "$stdin_tmp" > "$clean_stdin_tmp"
        clean_stdin=$(cat "$clean_stdin_tmp")

        log_debug "TEE_MODE=$TEE_MODE validating incoming history"
        if ! jq -e 'type == "array"' <<< "$clean_stdin" >/dev/null 2>&1; then
            log_and_exit 2 "ask: incoming history is invalid JSON or is not an array."
        fi

        incoming_state=$(_conversation_state <<< "$clean_stdin")
        if [[ "$incoming_state" == "invalid" ]]; then
            log_and_exit 2 "ask: incoming history is empty, malformed, or ends in a non-conversation role."
        fi

        if [[ -n "$prompt" ]]; then
            # Do not append a user turn directly to a pending user/tool turn:
            # that leaves the preceding question unanswered.  Resolve it first.
            # Pending assistant tool calls must go through tools, not answer.
            case "$incoming_state" in
                inference)
                    log_debug "resolving incoming $incoming_state state before appending prompt"
                    messages=$(printf "%s\n" "$clean_stdin" | _infer)
                    infer_rc=$?
                    if (( infer_rc != 0 )); then
                        log_and_exit 1 "ask: failed to resolve the preceding conversation turn."
                    fi
                    incoming_state=$(_conversation_state <<< "$messages")
                    if [[ "$incoming_state" == "tools" ]]; then
                        log_and_exit 1 "ask: the preceding assistant message requests tool calls; pipe the history through tools before adding another prompt."
                    elif [[ "$incoming_state" != "resolved" ]]; then
                        log_and_exit 1 "ask: the preceding conversation turn did not resolve to an assistant text response."
                    fi
                    ;;
                tools)
                    log_and_exit 1 "ask: incoming history has pending tool calls; pipe it through tools before adding another prompt."
                    ;;
                resolved)
                    messages="$clean_stdin"
                    ;;
                *)
                    log_and_exit 2 "ask: unsupported incoming conversation state: $incoming_state"
                    ;;
            esac

            new_msg=$(jq -n --arg p "$prompt" '{"role":"user","content":$p}')
            messages=$(jq -c --argjson new_msg "$new_msg" '. + [$new_msg]' <<< "$messages")
            merge_rc=$?
            if (( merge_rc != 0 )) || [[ -z "$messages" ]]; then
                log_and_exit 2 "Failed to merge new prompt into conversation history (jq exit $merge_rc)."
            fi
            if ! jq -e 'type == "array"' <<< "$messages" >/dev/null 2>&1; then
                log_and_exit 2 "Failed to merge new prompt into conversation history: messages is not a JSON array."
            fi
        else
            # With no new prompt, preserve the state for the next filter.
            # answer resolves inference states; tools resolves tool calls.
            messages="$clean_stdin"
        fi
    elif [[ -n "$prompt" ]]; then
        log_debug "MODE: Prompt + Piped Content"
        messages=$(jq -n --arg p "$prompt" --rawfile c "$stdin_tmp" '[{role:"user", content: ($p + "\n\nCONTEXT:\n" + $c)}]')
    else
        log_debug "MODE: Only Piped Content"
        messages=$(jq -n --rawfile c "$stdin_tmp" '[{role:"user", content: $c}]')
    fi
elif [[ -n "$prompt" ]]; then
    log_debug "MODE: Interactive Command Line Argument (No stdin, no -i)"
    messages=$(jq -n --arg p "$prompt" '[{role:"user", content:$p}]')
else
    exit 1
fi

# Apply system context if requested
if [ "$USE_SYSTEM_MSG" = true ] && [ -n "$SYSTEM_MESSAGE" ]; then
    messages=$(jq --arg sys "$SYSTEM_MESSAGE" '[{role: "system", content: $sys}] + .' <<< "$messages")
fi

# --- CORE ROUTING ENGINE ---

if [ -n "$TEE_MODE" ]; then
    # Resolve inference states idempotently.  Tool-call states pass through for
    # the next filter instead of being printed as empty assistant text.
    full_convo=$(printf "%s\n" "$messages" | _infer)
    infer_rc=$?
    if (( infer_rc != 0 )); then
        log_and_exit 1 "ask: inference failed."
    fi

    resolved_state=$(_conversation_state <<< "$full_convo")
    case "$resolved_state" in
        resolved)
            assistant_reply=$(jq -r '.[-1].content // empty' <<< "$full_convo" 2>/dev/null)
            printf '\n%s\n' "$assistant_reply" >&2
            ;;
        tools)
            log_debug "assistant tool calls are pending; passing history to the next filter"
            ;;
        *)
            log_and_exit 1 "ask: inference did not produce a resolved assistant response (state: $resolved_state)."
            ;;
    esac

    printf "%s\n%s\n" "${PIPELINE_MAGIC_HEADER}" "$full_convo"
elif [ -t 1 ] || [ -n "$ANSWER_MODE" ]; then
    log_debug "At EOL in terminal: piping to answer"
    printf "%s\n%s\n" "${PIPELINE_MAGIC_HEADER}" "$messages" | "${SCRIPT_DIR}/answer"
else
    # Inside a pipe, forward the updated full JSON history state.
    messages_tooltip=$(jq -r '[.[] | select(.role=="user")] | last | .content' <<< "$messages" 2>/dev/null)
    messages_tooltip="${messages_tooltip:0:32}"
    emit_icon_tooltip "$USER_INPUT_ICON" "$messages_tooltip"
    printf "%s\n%s\n" "${PIPELINE_MAGIC_HEADER}" "$messages"
fi
