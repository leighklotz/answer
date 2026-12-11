#!/usr/bin/env bash

# tools-2.sh - pipeline-compatible wrapper around toolex
# Usage: ask "prompt" | tools [options] <module> [<module...>] | answer

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

# Configuration defaults
: "${TOOLEX_SH:=$HOME/wip/toolex/toolex.sh}"
: "${TOOLS_FLAGS:=--drop-tool-reasoning}"
DEFAULT_LOGLEVEL="INFO" # Fallback if not specified via command line

usage() {
    echo "Usage:"
    echo "  tools [options] <module> [<module...>]"
    echo
    echo "Options:"
    echo "  Any option not starting a module spec is forwarded verbatim to"
    echo "  toolex (e.g. --log-level DEBUG, --workspace-dir DIR)."
    echo "  --                    End of options; every argument after it is a module."
    echo "  -h, --help, help      Show this help."
    echo
    echo "At least one module or capability spec is required."
    echo
    echo "Examples:"
    echo "  tools git bash                           # Enable modules 'git' and 'bash'"
    echo "  tools --log-level DEBUG file:read=*.py   # Set log level AND restrict files"
    echo "  tools -- -h                             # Treat '-h' as a module name"
    echo
    echo "Exit codes: 0 success, 2 usage error, 1 runtime failure."
}

# Help detection: exact per-argument matching only, and only before any '--'
# separator. A substring test on "$*" would false-match any module name
# containing "-h", and a bare '--help' after '--' is a module, not an option.
if [ $# -eq 0 ]; then
    usage >&2
    exit 2
fi

for arg in "$@"; do
    [[ "$arg" == "--" ]] && break
    case "$arg" in
        -h|--help|help)
            usage >&2
            exit 2
            ;;
    esac
done

if [ -t 0 ]; then
    log_and_exit 2 "expected JSON conversation array on stdin"
fi

EXTRA_FLAGS=()
TOOLS_ARGS=()
# If a bare "--" is passed, stop option parsing: everything after it is a module.
STOP_PARSING=0

# Parse arguments: distinguish between flags (starting with '-') and tool specs
while [[ $# -gt 0 ]]; do
    if [[ $STOP_PARSING -eq 1 || "$1" != -* ]]; then
        # It's a module or capability spec; wrap it in --tools
        TOOLS_ARGS+=(--tools "$1")
        shift
    elif [[ "$1" == "--" ]]; then
        # End of options; treat all remaining args as modules
        STOP_PARSING=1
        shift
    else
        # It's an option/flag (e.g., --log-level or --workspace-dir)
        EXTRA_FLAGS+=("$1")
        shift
        # If the next argument exists and doesn't start with '-',
        # it is a value for this flag (like 'DEBUG')
        if [[ $# -gt 0 && "$1" != -* ]]; then
            EXTRA_FLAGS+=("$1")
            shift
        fi
    fi
done

if [ ${#TOOLS_ARGS[@]} -eq 0 ]; then
    echo "tools: no module specified" >&2
    usage >&2
    exit 2
fi

# Set the log level for Python:
# If the user supplied --log-level (in either "--log-level V" or
# "--log-level=V" form), pass theirs through untouched. Otherwise pick a
# default. Match element-by-element: a substring test over the flattened
# array would also fire on a flag *value* that happens to contain the string.
#
# USER_LOGLEVEL records whether an explicit --log-level was seen; the engine
# must receive exactly one log level, so the default is only appended when the
# user did not supply one.
USER_LOGLEVEL=0
for flag in "${EXTRA_FLAGS[@]}"; do
    case "$flag" in
        --log-level|--log-level=*)
            USER_LOGLEVEL=1
            break
            ;;
        *) ;;
    esac
done

LOGLEVEL=()
if [ "$USER_LOGLEVEL" -eq 0 ]; then
    if [ -n "$DEBUG" ]; then
        LOGLEVEL=(--log-level=DEBUG)
    else
        LOGLEVEL=(--log-level="${DEFAULT_LOGLEVEL}")
    fi
fi

# TOOLS_FLAGS is a user-overridable list of global engine flags; split it into
# an array once so word splitting is explicit and the arguments stay quoted at
# the call site.
TOOLS_FLAGS_ARRAY=()
read -r -a TOOLS_FLAGS_ARRAY <<< "${TOOLS_FLAGS}"

# Fail with an actionable message rather than a bare exec error.
if [[ "$TOOLEX_SH" == */* ]]; then
    [[ -x "$TOOLEX_SH" ]] || log_and_exit 1 "TOOLEX_SH is not an executable file: ${TOOLEX_SH}"
else
    command -v "$TOOLEX_SH" >/dev/null 2>&1 || log_and_exit 1 "TOOLEX_SH not found on PATH: ${TOOLEX_SH}"
fi

# Prepare the final call array (Flags + Tool Specs)
FINAL_ARGS=("${EXTRA_FLAGS[@]}" "${TOOLS_ARGS[@]}")

if [ -t 1 ]; then
    log_trace "Calling ${TOOLEX_SH} ${TOOLS_FLAGS[*]} ${FINAL_ARGS[*]} with log level: ${LOGLEVEL[*]}"
    # Note: We pipe to answer ONLY if in a TTY-like environment; in a pipeline
    # -t 1 is false and the engine's own output is forwarded unchanged.
    if [ -n "$TRACE" ]; then
        tee /dev/stderr | "${TOOLEX_SH}" "${TOOLS_FLAGS_ARRAY[@]}" "${FINAL_ARGS[@]}" "${LOGLEVEL[@]}" | "${SCRIPT_DIR}/answer"
    else
        "${TOOLEX_SH}" "${TOOLS_FLAGS_ARRAY[@]}" "${FINAL_ARGS[@]}" "${LOGLEVEL[@]}" | "${SCRIPT_DIR}/answer"
    fi
else
    # If stdin is a pipe, we just run the engine; the 'answer' stage downstream
    # handles the rendering in these chains.
    "${TOOLEX_SH}" "${TOOLS_FLAGS_ARRAY[@]}" "${FINAL_ARGS[@]}" "${LOGLEVEL[@]}"
fi
