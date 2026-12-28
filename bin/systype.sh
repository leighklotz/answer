#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/logging.sh"
source "$SCRIPT_DIR/functions.sh"

emit_icon_tooltip "$COMPUTER_ICON" "$(uname -sr)..."

run() {
    printf '$ %s\n' "$1"
    bash -c "$1" 2>&1
}

printf '```bash\n'

run 'uname -a'
run "lscpu | grep '^ *Model name:'"
run "grep '^PRETTY_NAME' /etc/os-release"
run 'free'

printf '```\n'
