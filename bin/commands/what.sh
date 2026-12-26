#!/usr/bin/env -S bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE}")")"
source "${SCRIPT_DIR}/../env.sh"
source "${SCRIPT_DIR}/../logging.sh"

# Require stdin so interactive invocation fails fast instead of blocking.
if [ -t 0 ]; then
    log_and_exit 1 "No stdin detected. Requires inference response."
fi

# Read the pipeline without spooling through /tmp. Command substitution is
# sufficient here because we only need JSON semantics, not byte-identical
# replay (that contract belongs to tools.sh's cache).
input=$(cat)
if [[ -z "$input" ]]; then
    log_and_exit 1 "No stdin detected. Requires inference response."
fi

# Pipeline histories (ask/tools/toolex output) are prefixed with the magic
# header line; strip it so the JSON body can be parsed.
MAGIC_HEADER='Content-Type: application/x-llm-history+json'
first_line=${input%%$'\n'*}
if [[ $first_line == "$MAGIC_HEADER" ]]; then
    if [[ $input == *$'\n'* ]]; then
        input=${input#*$'\n'}
    else
        input=""
    fi
fi
if [[ -z "$input" ]]; then
    log_and_exit 1 "Invalid JSON on stdin."
fi

# Validate the body is a JSON array or object before extracting anything.
shape=$(jq -r 'type' <<<"$input" 2>/dev/null) || {
    log_and_exit 1 "Invalid JSON on stdin."
}

# Extract strictly the text string of the message of the final assistant
# response. Toolex entries are conversation arrays: print only the last
# assistant answer, not the whole history. Raw chat-completion objects and
# request payloads carrying .messages are accepted too.
case "$shape" in
    array)
        assistant_text=$(jq -r '
            def last_answer:
                [ .[] | select(.role == "assistant") ] as $assistants
                | if ($assistants | length) > 0 then
                    $assistants[-1].content
                  else
                    empty
                  end
                | select(type == "string");
            last_answer
        ' <<<"$input")
        ;;
    object)
        assistant_text=$(jq -r '
            def last_answer:
                [ .[] | select(.role == "assistant") ] as $assistants
                | if ($assistants | length) > 0 then
                    $assistants[-1].content
                  else
                    empty
                  end
                | select(type == "string");
            if (.choices? | type == "array") and
               ((.choices | length) > 0) and
               (.choices[0].message? // null) then
                .choices[0].message.content | select(type == "string")
            elif (.messages? | type == "array") then
                .messages | last_answer
            else
                empty
            end
        ' <<<"$input")
        ;;
    *)
        log_and_exit 1 "Unexpected top-level type: $shape"
        ;;
esac

if [[ -z "$assistant_text" || "$assistant_text" == "null" ]]; then
    log_and_exit 1 "No assistant answer found on stdin."
fi

printf "%s" "$CONVO_ICON" >&2
printf "%s\n" "$assistant_text"
