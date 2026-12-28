#!/usr/bin/env -S bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE}")")"
source "${SCRIPT_DIR}/../env.sh"
source "${SCRIPT_DIR}/../logging.sh"

# Require stdin so interactive invocation fails fast instead of blocking.
if [ -t 0 ]; then
    log_and_exit 1 "No stdin detected. Requires inference response."
fi

# Read the pipeline without spooling through /tmp. JSON semantics are sufficient
# here; byte-identical replay belongs to the tools cache.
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

# Validate the body before extracting metadata. Cache entries can be either
# chat-completion objects or conversation arrays (notably tools --cache entries).
shape=$(jq -r 'type' <<<"$input" 2>/dev/null) || {
    log_and_exit 1 "Invalid JSON on stdin."
}
case "$shape" in
    object|array)
        ;;
    *)
        log_and_exit 1 "Unexpected top-level type: $shape"
        ;;
esac

emit_icon_tooltip "$SCROLL_ICON" ""

jq -r --arg stats_icon "$STATS_ICON" '
    def two_dec: (. * 100 | round) / 100;
    def object_or_empty:
      if type == "object" then . else {} end;

    # A conversation array has no chat-completion metadata. Normalize it to an
    # empty object rather than indexing the array with object field names.
    (if type == "array" then {} else . end)
    | . as $response
    | (($response.usage // {}) | object_or_empty) as $usage
    | (($usage.prompt_tokens_details // {}) | object_or_empty) as $prompt_details
    | (($usage.completion_tokens_details // {}) | object_or_empty) as $completion_details
    | (($usage.cost_details // {}) | object_or_empty) as $cost_details
    | (($response.choices // []) |
         if type == "array" then . else [] end |
         .[0] // {}) as $choice
    | (($response.timings // {}) | object_or_empty) as $timings
    | "***\n### \($stats_icon) Statistics\n" +
    "\n**Model Information**\n" +
    "* **Model ID:** \($response.model)\n" +
    "* **Completion ID:** \($response.id)\n" +
    "* **Finish Reason:** \($choice.finish_reason // "N/A")\n" +
    (if $response.system_fingerprint then "* **System Fingerprint:** \($response.system_fingerprint)\n" else "" end) +
    "\n**Token Usage**\n" +
    "* **Prompt Tokens:** \($usage.prompt_tokens // 0) (\($prompt_details.cached_tokens // 0) cached, \($prompt_details.cache_write_tokens // 0) cache write)\n" +
    "* **Completion Tokens:** \($usage.completion_tokens // 0)" +
    (if $completion_details.reasoning_tokens != null then " (\($completion_details.reasoning_tokens) reasoning)" else "" end) + "\n" +
    "* **Total Tokens:** \($usage.total_tokens // 0)\n" +
    (if $usage.cost then
        "\n**Cost**\n" +
        "* **Total Cost:** $\($usage.cost)\n" +
        "* **BYOK:** \($usage.is_byok // false)\n" +
        "* **Upstream Inference Cost:** $\($cost_details.upstream_inference_cost // $usage.cost)\n" +
        "* **Upstream Prompt Cost:** $\($cost_details.upstream_inference_prompt_cost // 0)\n" +
        "* **Upstream Completions Cost:** $\($cost_details.upstream_inference_completions_cost // 0)\n"
    else "" end) +
    (if (($prompt_details.audio_tokens // 0) +
         ($prompt_details.video_tokens // 0) +
         ($completion_details.audio_tokens // 0) +
         ($completion_details.image_tokens // 0)) > 0 then
        "\n**Multimodal Token Details**\n" +
        "* **Prompt Audio Tokens:** \($prompt_details.audio_tokens // 0)\n" +
        "* **Prompt Video Tokens:** \($prompt_details.video_tokens // 0)\n" +
        "* **Completion Audio Tokens:** \($completion_details.audio_tokens // 0)\n" +
        "* **Completion Image Tokens:** \($completion_details.image_tokens // 0)\n"
    else "" end) +
    (if ($response.timings | type == "object") then
        "\n**Performance & Latency**\n" +
        "| Metric | Time (ms) | Speed (tok/s) |\n" +
        "| :--- | :--- | :--- |\n" +
        "| **Prompt Processing** | \($timings.prompt_ms // 0) ms | \($timings.prompt_per_second // 0) tok/s |\n" +
        "| **Generation (Predicted)** | \($timings.predicted_ms // 0) ms | \($timings.predicted_per_second // 0) tok/s |" +
        (if ($timings.draft_n // 0) > 0 then
          ($timings.draft_n_accepted // 0) as $acc
          | $timings.draft_n as $gen
          | (($timings.predicted_n // 0) - 1 - $acc) as $steps
          | "\n* **Drafts:** \($acc)/\($gen) (\((100 * $acc / $gen) | two_dec)%)"
            + (if $steps > 0 then ", avg \((1 + ($acc / $steps)) | two_dec) across \($steps) rounds" else "" end)
        else "" end)
    else "" end)
'
