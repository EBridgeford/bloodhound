#!/usr/bin/env bash
# pkg/store: its files against sqlite3, and the speed targets on a generated run
# of the target size (CPU time of one thread, release build). Run from the repo root inside the
# devshell (`just test-scripts`).
set -euo pipefail
cd "$(dirname "$0")/../.."

OUT=$PWD/out/store
rm -rf "$OUT"
mkdir -p "$OUT/log"
failed=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; failed=1; }

run_test() { # FILTER LOG ENV...
  local filter=$1 log=$2
  shift 2
  if ! env "$@" blood test pkg/store -k "$filter" --release --show-output >"$log" 2>&1; then
    cat "$log"
    bad "blood test -k '$filter'"
  fi
}

run_test "speed:" "$OUT/log/speed" BH_STORE_KEEP="$OUT/keep"
run_test "the file writer" "$OUT/log/image" BH_STORE_KEEP="$OUT/keep"

for db in "$OUT"/keep/runs/r1/totals.db "$OUT"/keep/edge.db; do
  got=$(sqlite3 -readonly "$db" 'PRAGMA integrity_check')
  if [ "$got" = ok ]; then ok "sqlite3 integrity_check ${db#"$OUT"/}"; else bad "integrity_check ${db#"$OUT"/}: $got"; fi
done
same() { # LABEL DB SQL WANT
  local got
  got=$(sqlite3 -readonly "$2" "$3" 2>&1) || true
  if [ "$got" = "$4" ]; then ok "$1"; else bad "$1: got '$got', want '$4'"; fi
}
T=$OUT/keep/runs/r1/totals.db
same "sqlite3 reads every function" "$T" 'SELECT count(*), count(DISTINCT id) FROM functions' '4000|4000'
same "sqlite3 joins cpu to functions" "$T" 'SELECT count(*) = (SELECT count(*) FROM cpu) FROM cpu c JOIN functions f ON f.id = c.function' 1
same "self shares add to 1" "$T" 'SELECT round(sum(self_share), 6) FROM cpu' 1.0
same "sqlite3 reads long values" "$OUT/keep/edge.db" 'SELECT sum(length(function)), max(length(function)) FROM lines' '130295|100000'
same "sqlite3 reads a deep tree" "$OUT/keep/edge.db" 'SELECT count(*), sum(tid) FROM threads' '60000|1799970000'

# median of the runs of a measurement, in ms
ms() { awk -v what="$1" '$1 == "cpu" && index($0, "  " what) && substr($0, index($0, "  " what) + 2) ~ "^" what "( r[0-9])?$" { print $2 }' "$OUT/log/speed" | sort -n | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'; }
under() { # MEASUREMENT LIMIT_MS
  local got
  got=$(ms "$1")
  if [ -n "$got" ] && [ "$got" -lt "$2" ]; then ok "$1: ${got} ms CPU (under $2)"; else bad "$1: '${got}' ms CPU, target under $2"; fi
}
under "save" 25
under "query one table" 30
under "query top functions" 30
under "query join" 30
under "query waits" 30
under "query events, 1 s window" 70
under "query wakes" 30
under "query events by how, 1 s window" 70
under "query stacks" 80
under "query join, 3 runs" 90
under "query events, 3 runs" 210
grep '^cpu ' "$OUT/log/speed" | sed 's/^/      /'

rm -rf "$OUT/keep"
if [ "$failed" -ne 0 ]; then echo "store checks: FAILED"; exit 1; fi
echo "store checks: all passed"
