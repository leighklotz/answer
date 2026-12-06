#!/usr/bin/env -S bash

# image-client.sh -- send one image to the harness inference endpoint and
# describe (or ask about) it.

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"

source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

PROG="${0##*/}"

usage() {
    cat <<EOF
$PROG -- send an image to the inference endpoint and describe it.

Usage: $PROG [-p PROMPT] [-m MIME] [-j|--json] [-h|--help] IMAGE_FILE

  -p PROMPT   question about the image
              (default: "Describe this image in detail.")
  -m MIME     image MIME type, e.g. image/png
              (default: detected with file(1), then by extension)
  -j|--json   emit the resolved conversation as pipeline JSON
              (magic header + history) instead of the answer text
  -h|--help   this help

EOF
}

prompt=""
mime=""
json_mode=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p)
            [[ $# -ge 2 && -n "${2:-}" ]] || log_and_exit 1 "$PROG: -p requires a prompt"
            prompt="$2"
            shift 2
            ;;
        -m)
            [[ $# -ge 2 && -n "${2:-}" ]] || log_and_exit 1 "$PROG: -m requires a MIME type"
            mime="$2"
            shift 2
            ;;
        -j|--json) json_mode=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        --*|-*)
            echo "$PROG: unrecognized option $1" >&2
            usage >&2
            exit 1
            ;;
        *) break ;;
    esac
done

if [[ $# -ne 1 ]]; then
    usage >&2
    exit 1
fi
image_file="$1"

if [[ ! -f "$image_file" || ! -r "$image_file" ]]; then
    log_and_exit 1 "not a readable file: $image_file"
fi

# --- MIME TYPE ---
# Explicit -m wins. Otherwise ask file(1), then fall back to the extension.
# Fail loudly rather than defaulting to image/jpeg like the original did.
if [[ -z "$mime" ]]; then
    if command -v file >/dev/null 2>&1; then
        mime="$(file --brief --mime-type -- "$image_file" 2>/dev/null || true)"
    fi
fi
if [[ -z "$mime" ]]; then
    case "${image_file,,}" in
        *.jpg|*.jpeg)  mime="image/jpeg" ;;
        *.png)         mime="image/png" ;;
        *.gif)         mime="image/gif" ;;
        *.webp)        mime="image/webp" ;;
        *.bmp)         mime="image/bmp" ;;
        *.tif|*.tiff)  mime="image/tiff" ;;
    esac
fi
if [[ -z "$mime" ]]; then
    log_and_exit 1 "cannot detect the MIME type of $image_file; pass -m IMAGE/MIME"
fi
if [[ "$mime" != image/* ]]; then
    log_and_exit 1 "$image_file is not an image (MIME: $mime)"
fi

[[ -n "$prompt" ]] || prompt="Describe this image in detail."

# --- BUILD THE MULTIMODAL MESSAGE ---
# The base64 blob goes through a harness temp file + jq --rawfile, so large
# images never hit argv limits and nothing is interpolated into the JSON by
# hand. Trailing X's keep mktemp happy on BSD/macOS too.
_mktemp_reg 'image-client-XXXXXX'
b64_file="$MKTEMP_REG"
base64 < "$image_file" | tr -d '\n' > "$b64_file"

messages=$(jq -n \
    --arg text "$prompt" \
    --arg mime "$mime" \
    --rawfile b64 "$b64_file" \
    '[{role: "user", content: [
        {type: "text", text: $text},
        {type: "image_url", image_url: {url: ("data:" + $mime + ";base64," + $b64)}}
    ]}]')

# --- INFERENCE VIA THE CORE ENGINE ---
# _infer resolves the model, talks to VIA_API_CHAT_BASE, caches the result
# and appends the assistant message. It exits the script itself when the
# model cannot be resolved; a plain transport or response failure returns
# non-zero here and is reported below.
if ! resolved="$(_infer <<< "$messages")"; then
    log_and_exit 1 "image-client: inference failed"
fi

# --- OUTPUT ---
# Hand the resolved history to answer.sh: it is idempotent (the last role is
# now assistant, so it passes through without a second inference) and owns
# all output formatting -- markdown via HX_MD on a tty, raw text in a pipe.
# --json skips answer and emits the pipeline JSON for downstream stages.
if [[ $json_mode -eq 1 ]]; then
    printf '%s\n%s\n' "$PIPELINE_MAGIC_HEADER" "$resolved"
else
    printf '%s\n%s\n' "$PIPELINE_MAGIC_HEADER" "$resolved" | "${SCRIPT_DIR}/answer.sh"
fi
