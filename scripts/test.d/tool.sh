#!/usr/bin/env bash
# The command line (pkg/tool) end to end on a database made by the sqlite3 tool: the commands, their limits, exit codes,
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
mkdir -p "$T/home" "$T/empty" out/bin
blood build bh_main.main --release -o "$T/bh"
BH=$PWD/$T/bh
sqlite3 "$T/home/stand-in.db" < pkg/tool/testdata/fixture.sql
export BLOODHOUND_HOME=$PWD/$T/home

s=$("$BH" show r1)
has "$s" "r1  1.20 s wall  3 threads  exit 0  jobq 8" summary
[ "$(wc -c <<<"$s")" -le 2048 ] || fail "summary over 2,048 bytes"
has "$("$BH" show)" "r4  " "latest run"
has "$("$BH" show r1 f1 w1)" "w1 in r1: futex" "show ids"
has "$("$BH" around w1 r1)" "longest wait" around
d=$("$BH" diff r1..r2 r3..r4)
has "$d" "wall: 1.21 s -> 1.93 s" diff
[ "$(wc -c <<<"$d")" -le 3000 ] || fail "diff over 3,000 bytes"
has "$("$BH" query r1 "SELECT count(*) AS n FROM threads WHERE run='r1'")" "3" query
has "$("$BH" query --schema)" "wait_lengths(" schema
ok "show, around, diff, query"

for c in "show" "show r1 f1 w1 t2 p1" "around w1 r1" "diff r1 r3"; do
    # shellcheck disable=SC2086
    "$BH" $c --json | jq -e . >/dev/null || fail "not JSON: $c --json"
done
"$BH" --json query "SELECT * FROM runs" | jq -e '.rows | length == 4' >/dev/null || fail "query --json"
ok "--json parses"

code() { set +e; "$@" >"$T/out" 2>"$T/err"; rc=$?; set -e; }
for c in "" "frob" "show r9" "show f99" "diff r1" "query nonsense"; do
    # shellcheck disable=SC2086
    code "$BH" $c
    [ "$rc" = 2 ] || fail "'$c' exited $rc, not 2"
    [ -s "$T/err" ] && [ ! -s "$T/out" ] || fail "'$c': the refusal belongs on stderr"
done
code env BLOODHOUND_HOME="$PWD/$T/empty" "$BH" show
[ "$rc" = 2 ] && grep -q "no saved runs" "$T/err" || fail "empty home: exit $rc, $(cat "$T/err")"
"$BH" show | head -1 >/dev/null
ok "exit codes"

# run: no recorder is connected yet, so the program runs unprofiled and one line says so.
set +e
out=$(echo in | "$BH" run -- sh -c 'cat; echo "$@"; echo err >&2; exit 7' x --json -h 2>"$T/err")
rc=$?
set -e
[ "$rc" = 7 ] || fail "run: exit $rc, not 7"
[ "$out" = $'in\n--json -h' ] || fail "run: stdout was '$out'"
[ "$(wc -l < "$T/err")" = 2 ] && grep -qx err "$T/err" && grep -q '^bloodhound: ' "$T/err" || fail "run: stderr was $(cat "$T/err")"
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
