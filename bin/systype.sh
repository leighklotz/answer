#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/logging.sh"
source "$SCRIPT_DIR/functions.sh"

emit_icon_tooltip "$COMPUTER_ICON" "$(uname -sr)..."

printf '%s\n' '# Description of this system:'
uname -a

if command -v lscpu >/dev/null 2>&1; then
    lscpu | grep '^ *Model name:'
fi

if [[ -r /etc/os-release ]]; then
    grep '^PRETTY_NAME' /etc/os-release || true
fi


