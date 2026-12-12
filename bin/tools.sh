#!/usr/bin/env bash
#
# tools - resolve native LLM tool calls with the toolex engine.
#
# Reads an Answer-pipeline conversation (JSON) on stdin, runs any pending
# tool_calls through toolex.sh, and appends results as `tool` role messages.
# See doc/commands/tools.md.
#
## Argument parsing: any '-' argument is forwarded to toolex, and a following
# argument that does not start with '-' is consumed as its value, so options
# like `--workspace-dir DIR` stay with the engine instead of being read as
# module specs.

set -u -o pipefail

PROG=${0##*/}
SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/logging.sh"
source "${SCRIPT_DIR}/functions.sh"

usage() {
    cat >&2 <<'EOF'
usage: tools [options] <module>[:<capability>[=<pattern>]] [<module>...]

Resolve pending LLM tool calls from the conversation JSON on stdin by running
them through the toolex engine; results are appended as `tool` role messages.

arguments:
  <module>...              module spec, passed to toolex as --tools <spec>
                           (e.g. git, file:read, 'file:read=*.md,*.txt');
                           quote specs containing shell wildcards
  --                       every argument after this is a module spec, even
                           if it starts with '-'

options (forwarded verbatim to toolex):
  --log-level V | --log-level=V
                           set the engine log level
  any other '-' argument   forwarded to toolex as-is; a following argument
                           not starting with '-' is consumed as its value
                           (e.g. --workspace-dir DIR)

environment:
  TOOLEX_SH    engine path (default: $HOME/wip/toolex/toolex.sh, then
               `toolex.sh` on PATH)
  TOOLS_FLAGS  extra engine flags, split on whitespace
               (default: '--drop-tool-reasoning')
  TRACE        with TTY stdout, log the engine command line and tee both
               the incoming JSON and the raw engine output to stderr
  DEBUG        default engine log level to DEBUG unless --log-level given

exit codes: 0 success | 1 engine missing/not executable | 2 usage error
EOF
}

die_usage() {
    [[ $# -gt 0 ]] && echo "$PROG: $*" >&2
    usage
    exit 2
}

# ---------------------------------------------------------------- parsing ---
declare -a engine_opts=() modules=()
log_level_given=false
end_of_opts=false

while (( $# )); do
    if [[ $end_of_opts == true ]]; then
        modules+=("$1")
        shift
        continue
    fi
    case $1 in
        --)             end_of_opts=true ;;
        -h|--help|help) usage
                        exit 2 ;;
        --log-level)
            (( $# >= 2 )) || die_usage "option --log-level requires a value"
            engine_opts+=("$1" "$2")
            log_level_given=true
            shift 2
            continue
            ;;
        --log-level=*)  engine_opts+=("$1"); log_level_given=true ;;
        -*)
            engine_opts+=("$1")
            # Consume an optional value: '--workspace-dir DIR'. Heuristic kept
            # from the original: a value is any next argument not starting
            # with '-'; a boolean flag placed just before a module spec is the
            # known trade-off.
            if (( $# > 1 )) && [[ $2 != -* ]]; then
                engine_opts+=("$2")
                shift
            fi
            ;;
        *)              modules+=("$1") ;;
    esac
    shift
done

(( ${#modules[@]} )) || die_usage "no module specified"

if [[ -t 0 ]]; then
    die_usage "stdin is a TTY; expected conversation JSON on stdin"
fi

# ----------------------------------------------------------------- engine ---
default_toolex=$HOME/wip/toolex/toolex.sh
if [[ -n ${TOOLEX_SH:-} ]]; then
    if [[ ! -f $TOOLEX_SH || ! -x $TOOLEX_SH ]]; then
        echo "$PROG: TOOLEX_SH is not an executable file: $TOOLEX_SH" >&2
        exit 1
    fi
elif [[ -f $default_toolex && -x $default_toolex ]]; then
    TOOLEX_SH=$default_toolex
elif command -v toolex.sh >/dev/null 2>&1; then
    TOOLEX_SH=$(command -v toolex.sh)
else
    echo "$PROG: toolex engine not found (tried $default_toolex and PATH)" >&2
    exit 1
fi

# ------------------------------------------------------------------ flags ---
# TOOLS_FLAGS is split on whitespace; '-' (not ':-') so an explicitly empty
# value forwards no extra flags.
IFS=$' \t\n' read -r -a tools_flag_args \
    <<<"${TOOLS_FLAGS---drop-tool-reasoning}"

if [[ $log_level_given == false && -n ${DEBUG:-} ]]; then
    engine_opts+=(--log-level DEBUG)
fi

declare -a cmd=("$TOOLEX_SH")
(( ${#engine_opts[@]} )) && cmd+=("${engine_opts[@]}")
for spec in "${modules[@]}"; do
    cmd+=(--tools "$spec")
done
(( ${#tools_flag_args[@]} )) && cmd+=("${tools_flag_args[@]}")

# -------------------------------------------------------------- execution ---
run_engine() {
    # The conversation JSON on our stdin is passed straight through; the
    # PIPELINE_MAGIC_HEADER is validated by the engine, not here.
    "${cmd[@]}"
}

rc=0
if [[ -t 1 ]]; then
    # Script-relative 'answer': resolution must not depend on PATH.
    if [[ -n ${TRACE:-} ]]; then
        # Trace the invocation exactly as assembled above: TOOLEX_SH, engine
        # options, --tools specs, TOOLS_FLAGS. Logging `cmd` directly (rather
        # than parallel flag lists) keeps the trace line from drifting from
        # what actually runs; `cmd` always has at least one element, so this
        # is safe under `set -u`.
        log_trace "Calling: ${cmd[*]}"
        # TRACE logs both directions: the incoming conversation JSON (stdin)
        # and the raw engine output (stdout) are teed to stderr, while
        # 'answer' still receives the engine output on its own stdin.
        tee /dev/stderr | run_engine | tee /dev/stderr | "${SCRIPT_DIR}/answer" || rc=$?
    else
        run_engine | "${SCRIPT_DIR}/answer" || rc=$?
    fi
else
    run_engine || rc=$?
fi
exit "$rc"
