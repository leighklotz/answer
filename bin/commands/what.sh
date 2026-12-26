#!/usr/bin/env -S bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE}")")"
source "${SCRIPT_DIR}/../env.sh"
source "${SCRIPT_DIR}/../logging.sh"

# Require stdin so interactive invocation fails fast instead of blocking.
if [ -t 0 ]; then
    log_and_exit 1 "No stdin detected. Requires inference response."
fi

# Capture the input into a variable to allow multiple passes
input_data=$(cat)

# Pipeline histories (ask/tools/toolex output) are prefixed with the magic
# header line; strip it so the JSON body can be parsed.
MAGIC_HEADER='Content-Type: application/x-llm-history+json'
if [[ $input_data == "$MAGIC_HEADER"* ]]; then
    input_data=${input_data#"$MAGIC_HEADER"}
    input_data=${input_data#$'\n'}
fi

shape=$(jq -r 'type' <<< "$input_data" 2>/dev/null) || {
    log_and_exit 1 "Invalid JSON on stdin."
}

# Extract strictly the text string of the message of the final assistant
# response. Toolex entries are conversation arrays: print only the last
# assistant answer, not the whole history. Raw chat-completion objects and
# request payloads carrying .messages are accepted too.
case "$shape" in
    array)
        assistant_text=$(jq -r '
            [ .[] | select(.role == "assistant") ] as $assistants
            | if ($assistants | length) > 0 then
                $assistants[-1].content
              else
                empty
              end
            | select(. != null)
        ' <<< "$input_data")
        ;;
    object)
        assistant_text=$(jq -r '
            if (.choices? // null) and ((.choices | length) > 0) and (.choices[0].message? // null) then
                .choices[0].message.content
            elif (.messages? // null) and ((.messages | type) == "array") then
                [ .messages[] | select(.role == "assistant") ] as $assistants
                | if ($assistants | length) > 0 then
                    $assistants[-1].content
                  else
                    empty
                  end
            else
                empty
            end
            | select(. != null)
        ' <<< "$input_data")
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
