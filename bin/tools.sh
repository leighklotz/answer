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

options (wrapper-owned; matched as whole arguments, never forwarded to toolex):
  --cache                  read and (on a miss) write the result cache
  --no-cache               do not read or write the cache
  --recache                recompute and rewrite the cache entry, deleting
                           any stale entry (also deleted when the engine
                           fails)
                           --cache, --no-cache, and --recache are mutually
                           exclusive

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
cache_mode=off
cache_read=false
cache_no=false
cache_recache=false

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
        # Wrapper-owned cache flags: matched as whole arguments before the
        # generic '-*' forwarding branch, so they are never forwarded to the
        # engine and never trigger the value-consumption heuristic below.
        --cache)        cache_mode=cache; cache_read=true ;;
        --no-cache)     cache_mode=off; cache_no=true ;;
        --recache)      cache_mode=run; cache_recache=true ;;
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

# The three cache flags are mutually exclusive; any two together is a usage
# error (design-3 §2), reported before any other validation.
# Compare with [[ ]], not (( )): these hold the words true/false, and under
# `set -u` an arithmetic context would evaluate that value as a variable
# name (`false: unbound variable`).
cache_given=0
[[ $cache_read  == true ]] && cache_given=$((cache_given + 1))
[[ $cache_no    == true ]] && cache_given=$((cache_given + 1))
[[ $cache_recache == true ]] && cache_given=$((cache_given + 1))
if (( cache_given > 1 )); then
    cache_flag_names=()
    [[ $cache_read == true ]] && cache_flag_names+=(--cache)
    [[ $cache_no == true ]] && cache_flag_names+=(--no-cache)
    [[ $cache_recache == true ]] && cache_flag_names+=(--recache)
    die_usage "${cache_flag_names[*]} are mutually exclusive"
fi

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
# Optional stdin source (design-3 §5): defaults to the real stdin, so the
# uncached path runs the engine exactly as before.
run_engine() {
    # The conversation JSON on our stdin is passed straight through; the
    # PIPELINE_MAGIC_HEADER is validated by the engine, not here.
    if [[ -n ${1:-} ]]; then
        "${cmd[@]}" < "$1"
        return $?
    fi
    "${cmd[@]}"
}

# HX_NO_CACHE (exported by `hx cache disable`; it already disables
# _find_cache_dir) wins over --cache/--recache: warn and degrade to off
# (design-3 §2). Per-call flags cannot re-enable caching in a disabled
# session. The degraded run falls through to the off path below.
if [[ -n ${HX_NO_CACHE:-} && $cache_mode != off ]]; then
    log_warn "HX_NO_CACHE is set; ignoring the cache flags and running the engine uncached"
    cache_mode=off
fi

# Validate the engine's JSON conversation body, not its pipeline plumbing.
# The engine can retain PIPELINE_MAGIC_HEADER on its first line; answer.sh
# strips that header before _infer validates the array.  The cache validator
# must do the same, while the stored/replayed bytes remain unchanged.
_tools_output_is_array() {
    local file=$1
    if [[ $(head -n 1 "$file") == "$PIPELINE_MAGIC_HEADER" ]]; then
        tail -n +2 "$file" | jq -e 'type == "array"' >/dev/null 2>&1
    else
        jq -e 'type == "array"' < "$file" >/dev/null 2>&1
    fi
}

rc=0
if [[ $cache_mode == off ]]; then
    if [[ -t 1 ]]; then
        # Script-relative 'answer': resolution must not depend on PATH.
        if [[ -n ${TRACE:-} ]]; then
            # Trace the invocation exactly as assembled above: TOOLEX_SH, engine
            # options, --tools specs, TOOLS_FLAGS. Logging `cmd` directly (rather
            # than parallel flag lists) keeps the trace line from drifting from
            # what actually runs; `cmd` always has at least one element, so this
            # is safe under `set -u`.
            log_trace "Calling: ${cmd[*]}"
            # TRACE tees both the incoming conversation JSON (stdin) and the
            # raw engine output (stdout) to stderr, as documented; cache mode
            # does not tee the input (FIX 3).
            tee /dev/stderr | run_engine | tee /dev/stderr | "${SCRIPT_DIR}/answer" || rc=$?
        else
            run_engine | "${SCRIPT_DIR}/answer" || rc=$?
        fi
    else
        run_engine || rc=$?
    fi
else
    # Spool stdin (once) so the key, the cache store, and the engine can
    # all read it. The PIPELINE_MAGIC_HEADER is stripped from the copy
    # that feeds the key: it is pipeline plumbing, not semantic content
    # (design-3 §4), so tools stdin is keyed in the same sense as ask.sh
    # stdin.
    tmp_in=$(mktemp "${TMPDIR:-/tmp}/${PROG}.in.XXXXXX") || rc=1
    if (( rc == 0 )); then
        cat > "$tmp_in" || rc=$?
    fi
    if (( rc == 0 )); then
        if [[ ${PIPELINE_MAGIC_HEADER} == "$(head -n 1 "$tmp_in")" ]]; then
            tail -n +2 "$tmp_in" > "${tmp_in}.body" || rc=$?
        else
            cp "$tmp_in" "${tmp_in}.body" || rc=$?
        fi
    fi

    if (( rc == 0 )); then
        # Seed: engine_opts + module specs + TOOLS_FLAGS + realpath(TOOLEX_SH).
        key_seed="$(realpath "$TOOLEX_SH")"
        # ${arr[@]+"${arr[@]}"} guards the expansions under `set -u` on
        # bash 4.0-4.3, where an empty array still errors when expanded.
        for part in ${engine_opts[@]+"${engine_opts[@]}"} ${modules[@]+"${modules[@]}"}; do
            key_seed+=$'\n'"$part"
        done
        (( ${#tools_flag_args[@]} )) && key_seed+=$'\n'"${tools_flag_args[*]}"
        key=$(_tools_cache_key "$key_seed" "${tmp_in}.body") || {
            log_warn "could not compute cache key; running the engine uncached"
            key=""
        }
    fi

    # --recache deletes any stale entry up front (design-3 §3); --cache
    # replays a hit; --no-cache never reaches here.
    if [[ $cache_recache == true ]] && [[ -n $key ]]; then
        _tools_cache_del "$key"
    fi

    # The hit body and the engine stdout are held in spool files, never in
    # command substitutions, so no trailing-newline stripping by $( ) or
    # printf '%s' occurs. Cache entries contain the headerless JSON body;
    # replay emits the stored bytes.
    tmp_hit=$(mktemp "${TMPDIR:-/tmp}/${PROG}.hit.XXXXXX") || { rc=1; log_warn "could not create a temp file for the cached hit"; }
    tmp_out=$(mktemp "${TMPDIR:-/tmp}/${PROG}.out.XXXXXX") || { rc=1; log_warn "could not create a temp file for the engine output"; }

    hit=false
    if (( rc == 0 )) && [[ $cache_mode == cache ]] && [[ -n $key ]]; then
        # A hit is "_tools_cache_get succeeded" (entry exists), not
        # "body non-empty": an empty cached body is a hit, not a miss.
        if _tools_cache_get "$key" > "$tmp_hit"; then
            hit=true
        else
            rm -f -- "$tmp_hit"
        fi
    fi

    if (( rc == 0 )) && [[ $hit == true ]]; then
        # Replay: emit the cached bytes into the same output routing the
        # engine would have used. TRACE cannot log the input here (FIX 3);
        # it logs the Calling: line and the output.
        # Cache-hit feedback: emit the cache-hit icon as an OSC 8 tooltip
        # on stderr only, so stdout stays byte-identical; mirrors the
        # _infer / _tools_cache_get pattern.
        emit_icon_tooltip "$CACHE_HIT_ICON" "file://$(_tools_cache_path "$key")"
        log_trace "Calling: ${cmd[*]}"
        if [[ -t 1 ]]; then
            # Same output routing as a fresh run: answer renders the
            # cached body; TRACE logs it rather than teeing (FIX 3).
            log_trace "cached output (not teed): $(cat "$tmp_hit")"
            cat "$tmp_hit" | "${SCRIPT_DIR}/answer" || rc=$?
        else
            cat "$tmp_hit"
        fi
    elif (( rc == 0 )); then
        run_engine "$tmp_in" > "$tmp_out"
        rc=$?

        # Validation before store (design-3 §4): only a zero rc and a JSON
        # array body are cached; failures are never cached. Validate after
        # removing an optional pipeline header, but store the headerless body
        # so the cache does not begin with pipeline plumbing.
        if (( rc == 0 )) && [[ -n $key ]] && \
           _tools_output_is_array "$tmp_out"; then
            if [[ $(head -n 1 "$tmp_out") == "$PIPELINE_MAGIC_HEADER" ]]; then
                tail -n +2 "$tmp_out" | _tools_cache_put "$key"
            else
                _tools_cache_put "$key" < "$tmp_out"
            fi
        fi

        if [[ -t 1 ]]; then
            # Same routing as the off path: answer receives the output;
            # TRACE tees the raw engine output to stderr (FIX 3: the input
            # is not teed in cache mode).
            log_trace "Calling: ${cmd[*]}"
            cat "$tmp_out" | "${SCRIPT_DIR}/answer" || rc=$?
        else
            cat "$tmp_out"
        fi
    fi

    rm -f -- "$tmp_in" "${tmp_in}.body" "$tmp_hit" "$tmp_out" 2>/dev/null
fi
exit "$rc"
