#!/usr/bin/env bash
# tools - pipeline-compatible wrapper around toolex
# Usage: ask "prompt" | tools [options] <module> [<module>...] | answer

SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

: "${TOOLEX_SH:=$HOME/wip/toolex/toolex.sh}"
: "${TOOLS_FLAGS:=--drop-tool-reasoning}"
DEFAULT_LOGLEVEL="${DEFAULT_LOGLEVEL:-INFO}"

usage() {
    echo "Usage: tools [options] <module> [<module>...]"
    echo
    echo "Options passed through to toolex: anything not starting a module,"
    echo "e.g. --log-level DEBUG, --workspace-dir DIR."
    echo "  --              end of options; everything after is a module"
    echo "  -h, --help      show this help"
    echo
    echo "Examples:"
    echo "  tools git bash                          # modules 'git' and 'bash'"
    echo "  tools --log-level DEBUG file:read=*.py # flag + capability spec"
    echo "  tools -- -h                            # '-h' as a module name"
    echo
    echo "Exit codes: 0 ok, 2 usage error, 1 runtime failure."
}

if [[ $# -eq 0 ]]; then
    usage >&2
    exit 2
fi

# Help is only recognised before '--'; after it, even '-h' is a module name.
for arg in "$@"; do
    [[ "$arg" == "--" ]] && break
    [[ "$arg" =~ ^(-h|--help|help)$ ]] && { usage >&2; exit 2; }
done

[[ -t 0 ]] && log_and_exit 2 "expected JSON conversation array on stdin"

# ---- Parse arguments -------------------------------------------------------
ENGINE_FLAGS=()   # options forwarded verbatim to toolex
MODULES=()        # module/capability specs (wrapped in --tools later)
user_set_loglevel=0
only_modules=0    # set once a bare '--' is seen

while [[ $# -gt 0 ]]; do
    if (( only_modules )) || [[ "$1" != -* ]]; then
        MODULES+=("$1")
    elif [[ "$1" == "--" ]]; then
        only_modules=1
    else
        ENGINE_FLAGS+=("$1")
        [[ "$1" =~ ^--log-level(=.*)?$ ]] && user_set_loglevel=1
        # Consume an optional value: '--log-level DEBUG'. Heuristic kept from
        # the original: a value is any next argument not starting with '-'.
        if [[ $# -gt 1 && "$2" != -* ]]; then
            ENGINE_FLAGS+=("$2")
            shift
        fi
    fi
    shift
done

if [[ ${#MODULES[@]} -eq 0 ]]; then
    echo "tools: no module specified" >&2
    usage >&2
    exit 2
fi

# ---- Build the engine invocation ------------------------------------------
# The engine must get exactly one log level: only add the default if the
# user didn't pass --log-level themselves.
LOG_FLAGS=()
if (( ! user_set_loglevel )); then
    if [[ -n "${DEBUG:-}" ]]; then
        LOG_FLAGS=(--log-level=DEBUG)
    else
        LOG_FLAGS=(--log-level="$DEFAULT_LOGLEVEL")
    fi
fi

# User-overridable global flags, split into an array once so quoting is safe.
read -r -a GLOBAL_FLAGS <<< "$TOOLS_FLAGS"

if [[ "$TOOLEX_SH" == */* ]]; then
    [[ -x "$TOOLEX_SH" ]] || log_and_exit 1 "TOOLEX_SH is not executable: $TOOLEX_SH"
else
    command -v "$TOOLEX_SH" >/dev/null 2>&1 || log_and_exit 1 "TOOLEX_SH not found on PATH: $TOOLEX_SH"
fi

run_toolex() {
    local module
    local -a tool_args=()
    for module in "${MODULES[@]}"; do
        tool_args+=(--tools "$module")
    done
    "${TOOLEX_SH}" "${GLOBAL_FLAGS[@]}" "${ENGINE_FLAGS[@]}" \
        "${tool_args[@]}" "${LOG_FLAGS[@]}"
}

if [[ -t 1 ]]; then
    # Interactive: pipe output through `answer`. TRACE also echoes the
    # incoming conversation JSON to stderr via tee.
    if [[ -n "${TRACE:-}" ]]; then
        log_trace "Calling ${TOOLEX_SH} ${GLOBAL_FLAGS[*]} ${ENGINE_FLAGS[*]} ${LOG_FLAGS[*]}"
        tee /dev/stderr | run_toolex | "${SCRIPT_DIR}/answer"
    else
        run_toolex | "${SCRIPT_DIR}/answer"
    fi
else
    # Pipelined: emit engine output unchanged; the downstream 'answer' stage
    # in the chain handles rendering.
    run_toolex
fi
