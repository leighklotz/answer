#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/logging.sh"
source "$SCRIPT_DIR/functions.sh"

emit_icon_tooltip "$COMPUTER_ICON" "$(uname -sr)..."

PS4='\$ '
set -x
uname -a
lscpu | grep '^ *Model name:'
grep '^PRETTY_NAME' /etc/os-release || true
free


