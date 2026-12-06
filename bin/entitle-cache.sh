#!/usr/bin/env bash
# entitle-cache.sh -- give each cached inference response a short title.
#
# Writes "<cache entry>.txt" next to every "*.json" chat completion in the
# Hallux cache directory. The title itself is produced by one ask|answer call.
#
# Usage:
#   entitle-cache.sh [-n] [-f] [directory]
#
#   -n   dry run: list entries, do not call the model
#   -f   overwrite existing .txt titles
#   -h   usage
#

set -euo pipefail
SCRIPT_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
PROG="${0##*/}"

usage() {
    cat <<EOF
$PROG -- give each cached inference response a short title

Writes "<cache entry>.txt" next to every "*.json" chat completion in the
Hallux cache directory. The title itself is produced by one ask|answer call.

Usage: $PROG [-n] [-f] [directory]
  -n   dry run: list entries, do not call the model
  -f   overwrite existing .txt titles
  -h   this help

Requires a sourced harness (hx, ask, answer) for the inference calls:
  source bin/commands/hx-bootstrap.sh && hx core

The cache directory is the result of hx cache show.
EOF
}

dry_run=0
force=0

while getopts ':nfh' opt; do
    case "$opt" in
        n) dry_run=1 ;;
        f) force=1 ;;
        h) usage; exit 0 ;;
        \?) echo "$PROG: unknown option -$OPTARG" >&2; usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

if (( $# > 1 )); then
    echo "$PROG: expected at most one directory argument" >&2
    exit 1
fi

# Hallux
source "${SCRIPT_DIR}/commands/hx-bootstrap.sh"
source "${SCRIPT_DIR}/logging.sh"
hx core

# locate the cache directory
cache_dir="$(hx cache show || true)"

if [[ -z "$cache_dir" ]]; then
    log_and_exit 1 "`hx cache show` failed"
fi

# Normalise any trailing slashes so "$cache_dir"/*.json stays well formed.
cache_dir="${cache_dir%/}"

if [[ -n "${1:-}" ]]; then
    cache_dir="$1"
fi

if [[ ! -d "$cache_dir" ]]; then
    log_and_exit 2 "no such cache directory: $cache_dir"
fi

# collect entries
# Nullglob so an empty cache yields an empty array rather than a literal
# unmatched glob string. Sidecars (.txt from a previous run, .md from
# summarize-cache.sh) are excluded by the pattern itself.
shopt -s nullglob
entries=("$cache_dir"/*.json)
shopt -u nullglob

if ((${#entries[@]} == 0)); then
    log_info "no cache entries in $cache_dir"
    exit 0
fi

if (( dry_run )); then
    printf '%s\n' "${entries[@]}"
    exit 0
fi

# title each entry
titled=0
skipped=0
failed=0

for entry in "${entries[@]}"; do
    title_file="${entry}.txt"

    if [[ -e "$title_file" && $force -eq 0 ]]; then
        log_info "skip  $entry (title exists; use -f to overwrite)"
        skipped=$((skipped + 1))
        continue
    fi

    # stdin is redirected to a file, so ask would otherwise emit the full JSON
    # conversation array; `answer` resolves it to plain text. `hx what -`
    # extracts the final assistant content. set -o pipefail is intentional:
    # a failed inference must not be reported as a successful title.
    # HX_NO_CACHE=1 on all three stages mirrors `hx cache disable`, which
    # exports the same variable; _find_cache_dir then returns empty and _infer
    # neither reads nor writes a cache file. Scoping it to the three commands
    # avoids mutating the caller's session.
    if HX_NO_CACHE=1 hx what - < "$entry" \
         | HX_NO_CACHE=1 ask "give a short title for this chat, no other output" \
         | HX_NO_CACHE=1 answer > "$title_file.tmp"; then
        mv -- "$title_file.tmp" "$title_file"
        log_info "titled  $entry -> $title_file"
        titled=$((titled + 1))
    else
        rm -f -- "$title_file.tmp"
        log_error "$PROG: failed to title $entry"
        failed=$((failed + 1))
    fi
done

log_info "$PROG: $titled titled, $skipped skipped, $failed failed" 
(( failed == 0 ))

