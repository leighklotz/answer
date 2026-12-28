#!/usr/bin/env -S bash

set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE}")")"
source "${SCRIPT_DIR}/../env.sh"
source "${SCRIPT_DIR}/../logging.sh"

DESCRIBE="${SCRIPT_DIR}/describe.sh"
[[ -f "$DESCRIBE" ]] || log_and_exit 1 "describe.sh not found at ${DESCRIBE}."

usage() {
  cat <<'USAGE'
Usage: describe-conversation.sh [options] [conversation.jsonl]

Renders a whole JSONL conversation as markdown by handing each record to
describe.sh. With no file argument (or "-"), reads JSONL from stdin.

Recognized line shapes:
  {"id":...,"choices":[{"message":{...}}],...}   inference response
  {"messages":[...],"tools":[...]}               request payload
  {"role":"user","content":"..."}                bare chat message
  [{...},{...}]                                  message array

Request snapshots are trimmed to the messages added since the previous
snapshot, so repeated history is not re-described.

Options:
  -a, --all            describe request snapshots in full (disable trimming)
  -r, --responses-only describe inference responses only
  -h, --help           show this help
USAGE
}

emit() {
  local idx="$1" label="$2" payload="$3"
  printf '## Turn %d — %s\n\n' "$idx" "$label"
  if ! printf '%s\n' "$payload" | bash "$DESCRIBE"; then
    printf '⚠️  line %d: describe.sh failed for this turn\n' "$line_no" >&2
  fi
  printf '\n'
}

describe_conversation() {
  local src="$1" display="${2:-$1}"
  local line_no=0 turn=0 responses=0 requests=0 messages=0 arrays=0 skipped=0
  local prompt_tokens=0 completion_tokens=0 tool_calls=0
  local prev_msgs="[]" model_list=""
  local raw line kind msgs new new_count n stats model ptot ttot ntc role

  printf '# 🗂 Conversation Transcript\n\n'
  printf '_Source: `%s`_\n\n' "$display"

  while IFS= read -r raw || [[ -n "$raw" ]]; do
    line_no=$((line_no + 1))
    line="${raw%$'\r'}"
    [[ -n "${line//[[:space:]]/}" ]] || continue

    if ! jq -e 'type' >/dev/null 2>&1 <<<"$line"; then
      printf '⚠️  line %d: invalid JSON — skipped\n' "$line_no" >&2
      skipped=$((skipped + 1))
      continue
    fi

    kind="$(jq -r '
      if type == "object" then
        if ((.choices? // []) | type) == "array" and ((.choices | length) > 0) then "response"
        elif ((.messages? // []) | type) == "array" and ((.messages | length) > 0) then "request"
        elif ((.role? // "") | type) == "string" then "message"
        else "unknown" end
      elif type == "array" then "array"
      else "unknown" end' <<<"$line")"

    case "$kind" in
      response)
        stats="$(jq -r '
          [ (.model // "unknown"),
            ((.usage.prompt_tokens // 0) | tonumber? // 0),
            ((.usage.total_tokens  // 0) | tonumber? // 0),
            (((.choices[0].message.tool_calls // []) | length))
          ] | @tsv' <<<"$line")"
        IFS=$'\t' read -r model ptot ttot ntc <<<"$stats"
        ptot="${ptot:-0}"; ttot="${ttot:-0}"; ntc="${ntc:-0}"
        [[ " $model_list " == *" ${model} "* ]] || model_list="${model_list:+$model_list }${model}"
        prompt_tokens=$((prompt_tokens + ptot))
        completion_tokens=$((completion_tokens + ttot - ptot))
        tool_calls=$((tool_calls + ntc))
        responses=$((responses + 1))
        turn=$((turn + 1))
        emit "$turn" "🤖 Inference Response" "$(jq -c '.' <<<"$line")"
        ;;

      request)
        if [[ "$responses_only" == true ]]; then
          skipped=$((skipped + 1))
          continue
        fi
        msgs="$(jq -c '.messages' <<<"$line")"
        if [[ "$all_snapshots" == true ]]; then
          new="$msgs"
        else
          new="$(jq -c --argjson prev "$prev_msgs" '
            . as $m |
            if ($prev | type) == "array" and ($prev | length) > 0
               and ($m | type) == "array" and ($m | length) >= ($prev | length)
               and ($m[:($prev | length)] == $prev)
            then $m[($prev | length):]
            else $m end' <<<"$msgs")"
        fi
        prev_msgs="$msgs"
        new_count="$(jq 'length' <<<"$new")"
        if [[ "$new_count" == "0" ]]; then
          printf '⚠️  line %d: request snapshot unchanged — skipped\n' "$line_no" >&2
          skipped=$((skipped + 1))
          continue
        fi
        requests=$((requests + 1))
        turn=$((turn + 1))
        emit "$turn" "📥 Request (+${new_count} message(s))" "$new"
        ;;

      message)
        if [[ "$responses_only" == true ]]; then
          skipped=$((skipped + 1))
          continue
        fi
        role="$(jq -r '.role' <<<"$line")"
        messages=$((messages + 1))
        turn=$((turn + 1))
        emit "$turn" "💬 ${role} message" "$(jq -c '[.]' <<<"$line")"
        ;;

      array)
        if [[ "$responses_only" == true ]]; then
          skipped=$((skipped + 1))
          continue
        fi
        n="$(jq 'length' <<<"$line")"
        arrays=$((arrays + 1))
        turn=$((turn + 1))
        emit "$turn" "📜 Message Array (${n} message(s))" "$(jq -c '.' <<<"$line")"
        ;;

      *)
        printf '⚠️  line %d: unrecognized shape — skipped\n' "$line_no" >&2
        skipped=$((skipped + 1))
        ;;
    esac
  done < "$src"

  if (( turn == 0 )); then
    log_and_exit 1 "No describable turns found in ${display}."
  fi

  printf '## 📊 Conversation Summary\n\n'
  echo "* **Turns described:** ${turn}"
  echo "* **Inference responses:** ${responses}"
  echo "* **Request snapshots:** ${requests}"
  echo "* **Standalone messages:** ${messages}"
  echo "* **Message arrays:** ${arrays}"
  echo "* **Skipped lines:** ${skipped}"
  echo "* **Tool calls:** ${tool_calls}"
  echo "* **Models:** ${model_list:-unknown}"
  if (( responses > 0 )); then
    echo "* **Tokens:** ${prompt_tokens} prompt, ${completion_tokens} completion ($((prompt_tokens + completion_tokens)) total)"
  else
    echo "* **Tokens:** _no usage recorded_"
  fi
}

all_snapshots=false
responses_only=false
input=""

while (($# > 0)); do
  case "$1" in
    -a|--all)           all_snapshots=true ;;
    -r|--responses-only) responses_only=true ;;
    -h|--help)          usage; exit 0 ;;
    --)                 shift || true
                        if (($# > 0)); then input="$1"; fi
                        break ;;
    -*)                 log_and_exit 1 "Unknown option: $1" ;;
    *)                  if [[ -n "$input" ]]; then
                          log_and_exit 1 "More than one input given: $input, $1"
                        fi
                        input="$1" ;;
  esac
  shift
done

if [[ -z "$input" || "$input" == "-" ]]; then
  if [[ "$input" != "-" ]] && [[ -t 0 ]]; then
    usage >&2
    log_and_exit 1 "No stdin detected. Pass a .jsonl file or pipe one in."
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/describe-conversation.XXXXXX.jsonl")"
  trap 'rm -f "$tmp"' EXIT INT TERM
  cat >"$tmp"
  [[ -s "$tmp" ]] || log_and_exit 1 "No stdin detected. Requires JSONL input."
  describe_conversation "$tmp" "<stdin>"
else
  [[ -f "$input" ]] || log_and_exit 1 "Not a file: $input"
  [[ -r "$input" ]] || log_and_exit 1 "Not readable: $input"
  describe_conversation "$input"
fi
