#!/usr/bin/env bash

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"

source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"

plain=""
if [[ "$1" == "-p" || "$1" == "--plain" ]]; then
  plain=1
  shift
fi

number=""
if [[ "$1" == "-n" || "$1" == "--number" ]]; then
  number=1
  shift
fi

if [[ $# -eq 0 ]]; then
  log_and_exit 1 "Error: No command provided."
fi

[[ -z "$plain" ]] && printf '```bash\n'
if [[ -n "$number" ]]; then
  printf '$ %s | cat -n\n' "$*"
else
  printf '$ %s\n' "$*"
fi

if [[ -n "$number" ]]; then
  "$@" 2>&1 | cat -n
  s=${PIPESTATUS[0]}
else
  exec 3>&1
  {
    "$@" 2>&1 1>&3 3>&-
  } | awk -v icon="${WARNING_ICON}" '{print icon " " $0}'
  s=${PIPESTATUS[0]}
  exec 3>&-
fi

[[ -z "$plain" ]] && printf '```\n'
emit_icon_tooltip "${SHELL_ICON}" "$*"

exit "$s"
