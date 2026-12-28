#!/usr/bin/env bash
# The command line (pkg/tool) end to end on runs written by bh_runlog: the commands, their limits, exit codes,
# and that run passes the program's streams, exit code and signal through. Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "tool: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "tool: FAIL: $*" >&2; exit 1; }
ok() { echo "tool: ok: $*"; }
has() { grep -qF -- "$2" <<<"$1" || fail "$3: no '$2' in: $1"; }

T=out/tool-test
rm -rf "$T"
mkdir -p "$T/home/runs" "$T/empty"
blood build bloodhound.main --release -o "$T/bh"
blood build bh_runlog_tool.main --release -o "$T/rl"
BH=$PWD/$T/bh
export BLOODHOUND_HOME=$PWD/$T/home
# random runs; a seed divisible by 3 ends without final totals, as a killed profiler would. None has a totals.db.
for seed in 1 2 3; do "$T/rl" gen "$T/home/runs/r$seed" "$seed"; done

s=$("$BH" show r1)
has "$s" "r1  5.00 s wall  5 threads" summary
has "$s" "[no name: the file is gone]" "unnamed rows"
has "$s" "counted for 80 % of the run" "partial counts"
[ -f "$T/home/runs/r1/totals.db" ] || fail "totals.db was not saved on first use"
[ "$(wc -c <<<"$s")" -le 2048 ] || fail "summary over 2,048 bytes"
has "$("$BH" show)" "r3  " "latest run"
has "$("$BH" show r3)" "incomplete" "a cut run"
has "$("$BH" query r3 "SELECT complete FROM runs")" "0" "complete of a cut run"
w=$("$BH" query r1 "SELECT wait FROM slowest WHERE wait IS NOT NULL LIMIT 1" | sed -n 2p)
[ -n "$w" ] || w=w1
has "$("$BH" show r1 f1 w1 t1 p1)" "w1 in r1: futex" "show ids"
has "$("$BH" around "$w" r1)" "longest wait" around
d=$("$BH" diff r1 r2)
has "$d" "A r1, B r2" diff
[ "$(wc -c <<<"$d")" -le 3000 ] || fail "diff over 3,000 bytes"
has "$("$BH" query r1 "SELECT count(*) AS n FROM threads")" "5" query
has "$("$BH" query r1 r2 "SELECT run, path FROM stacks WHERE kind='blocked' ORDER BY total_ns DESC LIMIT 2")" " > " "stacks of two runs"
has "$("$BH" query r1 --from 1 --to 2 "SELECT kind, count(*) FROM events GROUP BY kind")" "blocked" "events in a range"
# rows left out are told before the rows and on stderr; JSON leaves none out
has "$("$BH" query r1 "SELECT t_ns FROM events" 2>/dev/null | sed -n 1p)" "more rows left out" "rows left out, first line"
has "$("$BH" query r1 "SELECT t_ns FROM events" 2>&1 >/dev/null)" "more rows left out" "rows left out, stderr"
events=$("$BH" query r1 "SELECT count(*) AS n FROM events" | sed -n 2p)
[ "$events" -gt 30 ] || fail "too few events to leave any out: $events"
"$BH" query r1 --json "SELECT t_ns FROM events" | jq -e --argjson n "$events" '(.rows | length) == $n and .left_out == 0' >/dev/null || fail "JSON leaves rows out"
"$BH" query r1 --json "SELECT t_ns FROM events LIMIT 100" | jq -e '(.rows | length) == 100 and .left_out == 0' >/dev/null || fail "LIMIT raises the cap"
has "$("$BH" query --schema)" "wait_lengths" schema
ok "show, around, diff, query"

for c in "show" "show r1 f1 w1 t2 p1" "around $w r1" "diff r1 r2"; do
    # shellcheck disable=SC2086
    "$BH" $c --json | jq -e . >/dev/null || fail "not JSON: $c --json"
done
"$BH" --json query "SELECT * FROM runs" | jq -e '.columns[0] == "run" and (.rows | length) == 1' >/dev/null || fail "query --json"
ok "--json parses"

code() { set +e; "$@" >"$T/out" 2>"$T/err"; rc=$?; set -e; }
for c in "" "frob" "show r9" "show f99" "diff r1" "query nonsense" "query DELETE"; do
    # shellcheck disable=SC2086
    code "$BH" $c
    [ "$rc" = 2 ] || fail "'$c' exited $rc, not 2"
    [ -s "$T/err" ] && [ ! -s "$T/out" ] || fail "'$c': the refusal belongs on stderr"
done
code env BLOODHOUND_HOME="$PWD/$T/empty" "$BH" show
[ "$rc" = 2 ] && grep -q "no saved runs" "$T/err" || fail "empty home: exit $rc, $(cat "$T/err")"
"$BH" show | head -1 >/dev/null
ok "exit codes"

# run: the program's streams and status pass through; the summary follows its stderr.
set +e
out=$(echo in | "$BH" run -- sh -c 'cat; echo "$@"; echo err >&2; exit 7' x --json -h 2>"$T/err")
rc=$?
set -e
[ "$rc" = 7 ] || fail "run: exit $rc, not 7"
[ "$out" = $'in\n--json -h' ] || fail "run: stdout was '$out'"
[ "$(head -n 1 "$T/err")" = err ] || fail "run: the program's stderr was not first: $(cat "$T/err")"
sed -n 2p "$T/err" | grep -q '^r4  .*exit 7  sh ' || grep -q '^bloodhound: ' "$T/err" || fail "run: no summary of r4 and no reason: $(cat "$T/err")"
for sig in TERM KILL SEGV INT; do
    want=$((128 + $(kill -l "$sig")))
    set +e
    "$BH" run sh -c "kill -$sig \$\$" 2>/dev/null
    rc=$?
    set -e
    [ "$rc" = "$want" ] || fail "run: SIG$sig gave status $rc, not $want"
done
code "$BH" run /nonexistent/program
[ "$rc" = 127 ] || fail "run: a missing program exited $rc, not 127"
ok "run passes streams, exit code and signals"

# show on a recorded C program: the call site in a loop is said to be in one and the other is not; --code shows
# the call; a changed binary gets no loop fact and is named once.
L=$PWD/$T/loop
mkdir -p "$L/home"
cat > "$L/loopy.c" <<'C'
#include <stdio.h>
__attribute__((noinline)) unsigned long work(unsigned long x, long n) {
    for (long i = 0; i < n; i++) { x = x * 1103515245 + 12345; __asm__ volatile("" : "+r"(x)); }
    return x;
}
int main(void) {
    unsigned long x = work(1, 200000000);
    for (int i = 0; i < 20000; i++) x += work(x, 10000);
    printf("%lu\n", x);
    return 0;
}
C
clang -g -O2 -fno-omit-frame-pointer -fno-unroll-loops -o "$L/loopy" "$L/loopy.c"
BLOODHOUND_HOME=$L/home "$BH" run "$L/loopy" >/dev/null 2>"$L/run.err" || fail "cannot record: $(cat "$L/run.err")"
id_of() { BLOODHOUND_HOME=$L/home "$BH" query "SELECT id FROM functions WHERE name='$1'" | sed -n 2p; }
w=$(id_of work)
m=$(id_of main)
s=$(BLOODHOUND_HOME=$L/home "$BH" show "$w")
grep -Eq '^  [0-9,]+  main  .*loopy\.c:7$' <<<"$s" || fail "the call outside the loop: $s"
grep -Eq '^  [0-9,]+  main  .*loopy\.c:8, in a loop$' <<<"$s" || fail "the call in the loop: $s"
c=$(BLOODHOUND_HOME=$L/home "$BH" show "$m" --code)
has "$c" "call work" "--code of main"
[ "$(wc -c <<<"$c")" -le 3000 ] || fail "--code over 3,000 bytes"
has "$(BLOODHOUND_HOME=$L/home "$BH" show "$w" --code)" "samples on its instructions" "--code of work"
clang -g -O1 -o "$L/loopy" "$L/loopy.c"
s=$(BLOODHOUND_HOME=$L/home "$BH" show "$w" "$m")
if grep -q 'in a loop' <<<"$s"; then fail "loops of a changed binary: $s"; fi
[ "$(grep -c 'the binary is gone or changed (loopy)' <<<"$s")" = 1 ] || fail "a changed binary is not named once: $s"
has "$(BLOODHOUND_HOME=$L/home "$BH" show "$w" --code)" "code not shown: the binary is gone or changed" "--code of a changed binary"
ok "call sites, loops and --code of a recorded program"
