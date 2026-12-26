#!/usr/bin/env bash
# Tests for tools.sh --cache / --no-cache / --refresh (design-3.md §6).
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="${HERE}/../bin/tools.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HX_ROOT="$WORK/root"          # cache lands in $HX_ROOT/.cache
mkdir -p "$HX_ROOT"

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "ok: $1"; }
bad()  { fail=$((fail+1)); echo "FAIL: $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# Engine stub: counts invocations and emits a conversation array whose tool
# result carries the run number, so a refreshed entry can be told apart from
# the entry it replaced.
export TOOLEX_SH="$WORK/toolex.sh"
export TOOLS_FLAGS=""
cat > "$TOOLEX_SH" <<'EOF'
#!/usr/bin/env bash
echo run >> "$TOOLEX_COUNT_FILE"
[ -n "${STUB_FAIL:-}" ] && exit 7
n=$(wc -l < "$TOOLEX_COUNT_FILE")
echo "[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"tool\",\"content\":\"run-$n\"}]"
EOF
chmod +x "$TOOLEX_SH"
export TOOLEX_COUNT_FILE="$WORK/engine-runs"
: > "$TOOLEX_COUNT_FILE"

runs() { wc -l < "$TOOLEX_COUNT_FILE" | tr -d ' '; }
reset_runs() { : > "$TOOLEX_COUNT_FILE"; }
cache_dir="$HX_ROOT/.cache"
entries() { ls "$cache_dir"/toolex:*.json 2>/dev/null | wc -l | tr -d ' '; }
clear_cache() { rm -f -- "$cache_dir"/* 2>/dev/null; }

CONVO='[{"role":"user","content":"hi"}]'

# 1. No flag / --no-cache: always runs, never stores.
clear_cache
for flags in "" "--no-cache"; do
    reset_runs
    printf '%s' "$CONVO" | "$TOOLS" $flags git >/dev/null 2>&1
    printf '%s' "$CONVO" | "$TOOLS" $flags git >/dev/null 2>&1
    check "no cache write without cache flag ($flags)" \
        "[[ \$(runs) == 2 && \$(entries) == 0 ]]"
done

# 2. --cache twice: engine once, output byte-identical (compared as file
# bytes -- command substitution would strip a trailing-newline diff on both
# sides), entry exists.
clear_cache
reset_runs
printf '%s' "$CONVO" | "$TOOLS" --no-cache git > "$WORK/ref.out" 2>/dev/null
reset_runs
printf '%s' "$CONVO" | "$TOOLS" --cache git > "$WORK/c1.out" 2>/dev/null
printf '%s' "$CONVO" | "$TOOLS" --cache git > "$WORK/c2.out" 2>/dev/null
check "--cache replays on second run" \
    "[[ \$(runs) == 1 && \$(entries) == 1 ]]"
check "--cache output is byte-identical across runs" \
    "cmp -s \"$WORK/c1.out\" \"$WORK/c2.out\""
check "--cache output is byte-identical to the uncached run" \
    "cmp -s \"$WORK/ref.out\" \"$WORK/c1.out\""

# 3. --cache with changed stdin or module spec: miss, engine runs again.
clear_cache
reset_runs
printf '%s' "$CONVO" | "$TOOLS" --cache git >/dev/null 2>&1
printf '%s' '[{"role":"user","content":"other"}]' | "$TOOLS" --cache git >/dev/null 2>&1
printf '%s' "$CONVO" | "$TOOLS" --cache bash >/dev/null 2>&1
check "--cache misses on changed stdin or module spec" \
    "[[ \$(runs) == 3 && \$(entries) == 3 ]]"

# 4. --refresh after a hit: engine reruns, entry replaced with fresh content.
clear_cache
reset_runs
printf '%s' "$CONVO" | "$TOOLS" --cache git >/dev/null 2>&1
printf '%s' "$CONVO" | "$TOOLS" --refresh git >/dev/null 2>&1
entry="$(ls "$cache_dir"/toolex:*.json 2>/dev/null | head -n 1)"
check "--refresh reruns engine" "[[ \$(runs) == 2 ]]"
check "--refresh entry replaced with fresh content" \
    "[[ -n \"\$entry\" ]] && grep -q 'run-2' \"\$entry\" && ! grep -q 'run-1' \"\$entry\""

# 4b. --refresh on engine failure: stale entry deleted, rc propagated.
clear_cache
printf '%s' "$CONVO" | "$TOOLS" --cache git >/dev/null 2>&1   # seed success
rc=0; printf '%s' "$CONVO" | STUB_FAIL=1 "$TOOLS" --refresh git >/dev/null 2>&1 || rc=$?
check "--refresh deletes stale entry on engine failure" \
    "[[ \$rc == 7 && \$(entries) == 0 ]]"

# 5. Engine non-zero rc under --cache: rc propagated, nothing stored.
clear_cache
rc=0; printf '%s' "$CONVO" | STUB_FAIL=1 "$TOOLS" --cache git >/dev/null 2>&1 || rc=$?
check "--cache propagates engine rc and stores nothing" \
    "[[ \$rc == 7 && \$(entries) == 0 ]]"

# 6. HX_NO_CACHE=1 --cache: degrades to off, always runs, never stores.
clear_cache
reset_runs
HX_NO_CACHE=1 printf '%s' "$CONVO" | HX_NO_CACHE=1 "$TOOLS" --cache git >/dev/null 2>&1
check "HX_NO_CACHE overrides --cache" \
    "[[ \$(runs) == 1 && \$(entries) == 0 ]]"

# 7. Mutually-exclusive flags: exit 2.
for pair in "--cache --refresh" "--cache --no-cache" "--refresh --no-cache"; do
    rc=0; printf '%s' "$CONVO" | "$TOOLS" $pair git >/dev/null 2>&1 || rc=$?
    check "$pair is a usage error" "[[ \$rc == 2 ]]"
done

echo
echo "passed: $pass  failed: $fail"
[[ $fail == 0 ]]
