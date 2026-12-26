#!/usr/bin/env bash
# bloodhound end-to-end checks (perf tier, unprivileged, on this host): build bloodhound and the fixtures, run
# the scenarios under it and check the summaries, the DBs, the baseline diff, exit-status passthrough, the
# docs/schema.md queries and the overhead of observation. Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "cli: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "cli: FAIL: $*" >&2; exit 1; }
ok() { echo "cli: ok: $*"; }

T=out/cli-test
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=out/bin/bloodhound
# The prefix for scripts/overhead-bench: observe quietly, pass the target's output through. A POSIX sh script with
# no subshell, so the wrapper adds one short exec to the observed time.
printf '#!/bin/sh\nexec "${0%%/*}/bloodhound" run --quiet -- "$@"\n' > out/bin/bh-quiet
chmod +x out/bin/bh-quiet

# --- rfx hot and bfx hot: the three spin functions, by self and by total share -------------------------
run_hot() { # name binary
    local name=$1 bin=$2
    "$BH" run --quiet --label "$name" --db "$T/$name-hot.db" --json "$T/$name-hot.json" -- "$bin" hot
    jq -e '.schema == "bloodhound.summary.v1"' "$T/$name-hot.json" >/dev/null || fail "$name: no summary schema"
}
run_hot rfx out/fixtures/rfx
run_hot bfx out/fixtures/bfx

# rfx: hot_spin is the leaf, so it is the top self function with about 70 % (fixture: 7 : 2 : 1 units).
top=$(jq -r '.hot_functions[0].function' "$T/rfx-hot.json")
case "$top" in *hot_spin*) ok "rfx top hot function is $top" ;; *) fail "rfx top hot function is '$top', not hot_spin" ;; esac
self=$(jq -r '.hot_functions[0].self_pct' "$T/rfx-hot.json")
awk -v p="$self" 'BEGIN { exit !(p >= 55 && p <= 85) }' || fail "rfx hot_spin self_pct $self is not within 15 points of 70"
second=$(jq -r '.hot_functions[1].function' "$T/rfx-hot.json")
third=$(jq -r '.hot_functions[2].function' "$T/rfx-hot.json")
case "$second" in *warm_spin*) ;; *) fail "rfx second hot function is '$second', not warm_spin" ;; esac
case "$third" in *cold_spin*) ;; *) fail "rfx third hot function is '$third', not cold_spin" ;; esac
ok "rfx self shares: $top $self%, then $second, $third"

# The finding names hot_spin with a file:line.
loc=$(jq -r '[.findings[] | select(.code == "cpu.hot_function" and (.subject | contains("hot_spin")))][0].title' "$T/rfx-hot.json")
case "$loc" in *.rs:[0-9]*) ok "rfx cpu.hot_function location: $loc" ;; *) fail "rfx cpu.hot_function for hot_spin has no file:line: '$loc'" ;; esac

# The user's own line: the cpu.hot_function finding for hot_spin names main.rs (its call site in hot), not core's
# line; by_physical puts hot_spin first; run.exe is the absolute path of the program.
uloc=$(sqlite3 "$T/rfx-hot.db" "SELECT user_file || ':' || user_line FROM findings WHERE code = 'cpu.hot_function' AND subject LIKE '%hot_spin%'")
case "$uloc" in *main.rs:[0-9]*) ok "rfx hot_spin user location: $uloc" ;; *) fail "rfx hot_spin user location is '$uloc', not main.rs:N" ;; esac
phys=$(jq -r '.by_physical[0].function' "$T/rfx-hot.json")
case "$phys" in *hot_spin*) ok "rfx by_physical top: $phys" ;; *) fail "rfx by_physical top is '$phys', not hot_spin" ;; esac
exe=$(sqlite3 "$T/rfx-hot.db" 'SELECT exe FROM run')
case "$exe" in /*/out/fixtures/rfx) ok "run.exe is $exe" ;; *) fail "run.exe is '$exe'" ;; esac

# bfx: the spin kernel is inlined into hot_spin, so self goes to the innermost inlined frame (bfx.spin). The
# caller-side (total) shares still split 7 : 2 : 1 by function, which is what this checks.
bfx_inl=$(jq -r '[.hot_functions[] | select(.function == "bfx.spin")][0].inlined_into' "$T/bfx-hot.json")
[ "$bfx_inl" = "bfx.hot_spin" ] || fail "bfx.spin inlined_into is '$bfx_inl', not bfx.hot_spin"
bfx_phys=$(jq -r '.by_physical[0].function' "$T/bfx-hot.json")
[ "$bfx_phys" = "bfx.hot_spin" ] || fail "bfx by_physical top is '$bfx_phys', not bfx.hot_spin"
ok "bfx: bfx.spin is inlined into bfx.hot_spin, which tops by_physical"
sql_total() { sqlite3 "$1" "SELECT function || ' ' || ROUND(total_pct, 1) FROM functions WHERE kind = 'on_cpu' AND function GLOB '*_spin' ORDER BY total_pct DESC"; }
bfx_totals=$(sql_total "$T/bfx-hot.db")
echo "$bfx_totals" | head -3
echo "$bfx_totals" | awk '
    NR == 1 && /hot_spin/ { a = $NF }
    NR == 2 && /warm_spin/ { b = $NF }
    NR == 3 && /cold_spin/ { c = $NF; ok = 1 }
    END { exit !(ok && a >= 55 && a <= 85 && b >= 10 && b <= 30 && c >= 3 && c <= 20) }' \
    || fail "bfx total shares are not hot_spin ~70, warm_spin ~20, cold_spin ~10 (see above)"
ok "bfx total shares split 7:2:1 (hot_spin, warm_spin, cold_spin)"

# --- scenarios that the counters must show ---------------------------------------------------------------
"$BH" run --quiet --label sleepy --db "$T/sleepy.db" --json "$T/sleepy.json" -- out/fixtures/rfx sleepy 5 40
off=$(jq -r '.headline.off_cpu_ms' "$T/sleepy.json")
awk -v p="$off" 'BEGIN { exit !(p >= 150) }' || fail "sleepy off_cpu_ms $off < 150"
vol=$(jq -r '.headline.ctx_switches_voluntary' "$T/sleepy.json")
[ "$vol" -ge 5 ] || fail "sleepy voluntary switches $vol < 5"
ok "sleepy: off_cpu ${off} ms, voluntary switches $vol"

"$BH" run --quiet --label faults --db "$T/faults.db" --json "$T/faults.json" -- out/fixtures/rfx faults 64
minflt=$(jq -r '.headline.page_faults_minor' "$T/faults.json")
[ "$minflt" -ge $((64 * 256)) ] || fail "faults minor faults $minflt < $((64 * 256))"
ok "faults 64: $minflt minor faults"

"$BH" run --quiet --label threads --db "$T/threads.db" --json "$T/threads.json" -- out/fixtures/rfx threads 4 2000
nthreads=$(sqlite3 "$T/threads.db" "SELECT COUNT(*) FROM threads")
[ "$nthreads" -eq 5 ] || fail "threads 4: $nthreads threads reported, expected 5"
ok "threads 4 2000: 5 threads reported"

# --- the DB: integrity, and the docs/schema.md queries ---------------------------------------------------
for db in "$T/rfx-hot.db" "$T/sleepy.db" "$T/threads.db"; do
    [ "$(sqlite3 "$db" 'PRAGMA integrity_check')" = "ok" ] || fail "integrity_check failed on $db"
done
ok "PRAGMA integrity_check: ok"

# Every SQL block of docs/schema.md must run against a real run (the expected lines are illustrative).
awk '/^```sql/ { on = 1; next } /^```/ { on = 0 } on { print }' docs/schema.md > "$T/schema-queries.sql"
n=$(grep -c . "$T/schema-queries.sql" || true)
[ "$n" -gt 0 ] || fail "no SQL found in docs/schema.md"
# Run each block on its own so one failing query names itself.
rm -f "$T/schema-block.txt"
while IFS= read -r line; do
    if [ -z "$line" ] && [ -s "$T/schema-block.txt" ]; then
        sqlite3 "$T/rfx-hot.db" < "$T/schema-block.txt" >/dev/null || fail "docs/schema.md query failed: $(head -1 "$T/schema-block.txt")"
        rm -f "$T/schema-block.txt"
    elif [ -n "$line" ]; then
        printf '%s\n' "$line" >> "$T/schema-block.txt"
    fi
done < "$T/schema-queries.sql"
if [ -s "$T/schema-block.txt" ]; then
    sqlite3 "$T/rfx-hot.db" < "$T/schema-block.txt" >/dev/null || fail "docs/schema.md query failed: $(head -1 "$T/schema-block.txt")"
fi
ok "docs/schema.md queries run against the rfx hot DB"

# --- baseline: the second run of the same program diffs as same for most metrics ---------------------------
"$BH" run --quiet --label cur --db "$T/cur.db" --json "$T/cur.json" --baseline "$T/rfx-hot.json" -- out/fixtures/rfx hot
"$BH" diff "$T/rfx-hot.json" "$T/cur.json" > "$T/diff.json"
total=$(jq '.deltas | length' "$T/diff.json")
same=$(jq '[.deltas[] | select(.verdict == "same")] | length' "$T/diff.json")
awk -v s="$same" -v t="$total" 'BEGIN { exit !(t > 0 && s / t >= 0.6) }' \
    || fail "baseline diff: only $same of $total metrics are same"
ok "baseline diff: $same of $total metrics same"

# --- exit status, report and doctor ------------------------------------------------------------------------
set +e
"$BH" run --quiet --db "$T/exit3.db" --json /dev/null -- sh -c 'exit 3'
rc=$?
set -e
[ "$rc" -eq 3 ] || fail "exit status: expected 3 from sh -c 'exit 3', got $rc"
ok "exit status passes through (3)"

"$BH" report "$T/rfx-hot.db" | jq -e '.schema == "bloodhound.summary.v1"' >/dev/null || fail "report does not print the summary"
"$BH" doctor | jq -e '.perf_sampling_on_child | type == "boolean"' >/dev/null || fail "doctor output"
"$BH" --help | grep -q 'bloodhound run' || fail "--help"
ok "report, doctor and --help"

# --- signals: a signal sent to bloodhound by a process reaches the target; bloodhound waits, writes the DB and
# the summary, and exits with the target's status (128 + signal). The helper runs in the background; bloodhound
# runs in the foreground, because a background job in a non-interactive shell starts with SIGINT ignored.
for SIG in INT TERM; do
    want=130; [ "$SIG" = TERM ] && want=143
    label="sig-$SIG-probe"
    ( sleep 0.5; pkill -"$SIG" -f "label $label" ) &
    set +e
    s0=$(date +%s%N)
    "$BH" run --quiet --label "$label" --db "$T/$label.db" --json "$T/$label.json" -- sleep 5
    rc=$?
    set -e
    s1=$(date +%s%N)
    wait
    [ "$rc" -eq "$want" ] || fail "SIG$SIG: bloodhound exit $rc, expected $want"
    ms=$(( (s1 - s0) / 1000000 ))
    [ "$ms" -lt 2500 ] || fail "SIG$SIG: bloodhound took $ms ms after the signal (expected about 1 s)"
    jq -e '.run.signalled == true and .run.exit_code == '"$want" "$T/$label.json" >/dev/null \
        || fail "SIG$SIG: summary does not show signalled and exit $want"
    off=$(jq -r '.headline.off_cpu_ms' "$T/$label.json")
    awk -v p="$off" 'BEGIN { exit !(p >= 300) }' || fail "SIG$SIG: off_cpu_ms $off < 300"
    [ "$(sqlite3 "$T/$label.db" 'PRAGMA integrity_check')" = "ok" ] || fail "SIG$SIG: integrity_check failed"
    ok "SIG$SIG to bloodhound: exit $rc after $ms ms, summary signalled, off_cpu $off ms"
done

# --- exec: the program is resolved once, and the child issues exactly one execve for it --------------------
if command -v strace >/dev/null 2>&1; then
    strace -f -e trace=execve -o "$T/execve.txt" "$BH" run --quiet --label execve --db "$T/execve.db" \
        --json "$T/execve.json" -- true
    n=$(grep -c 'execve("[^"]*/true"' "$T/execve.txt" || true)
    [ "$n" -eq 1 ] || fail "execve: $n execve calls for true, expected 1 (see $T/execve.txt)"
    bad=$(grep -c 'execve("[^"]*/true".*= -1' "$T/execve.txt" || true)
    [ "$bad" -eq 0 ] || fail "execve: $bad failed execve calls for true"
    exe=$(sqlite3 "$T/execve.db" 'SELECT exe FROM run')
    case "$exe" in /*/true) ok "execve: one execve for true; run.exe is $exe" ;; *) fail "run.exe is '$exe'" ;; esac
else
    echo "cli: strace not found; skipping the execve count"
fi

# A program that is not on PATH: exit 127, no child.
set +e
"$BH" run --quiet --db "$T/missing.db" --json /dev/null -- no-such-program-bh-xyz
rc=$?
set -e
[ "$rc" -eq 127 ] || fail "missing program: exit $rc, expected 127"
ok "missing program: exit 127"

# --- overhead: bare target against the same target observed (median of 7) ---------------------------------------
# This host's run-to-run noise is about 2-3 points (the unchanged base measured 2.8-5.4 %), so the gate only
# catches real regressions: fail above 5 %, re-measuring once before failing. The number is always printed;
# driving it down is tracked by the dogfood passes, not by this gate.
overhead_once() {
    # A failed run under bloodhound must fail the gate, not hide behind stale numbers.
    if ! scripts/overhead-bench -n 7 --under out/bin/bh-quiet -- out/fixtures/rfx hot > "$T/overhead.json" 2> "$T/overhead.err"; then
        cat "$T/overhead.err" >&2
        echo "FAILED"
        return 0
    fi
    jq -r '.overhead_pct' "$T/overhead.json"
}
pct=$(overhead_once)
[ "$pct" = FAILED ] && fail "a run under bloodhound exited non-zero during the overhead bench (stderr above)"
echo "cli: overhead of observation (rfx hot, median of 7): $pct %"
if ! awk -v p="$pct" 'BEGIN { exit !(p < 5) }'; then
    pct=$(overhead_once)
    [ "$pct" = FAILED ] && fail "a run under bloodhound exited non-zero during the overhead bench (stderr above)"
    echo "cli: overhead re-measured: $pct %"
    awk -v p="$pct" 'BEGIN { exit !(p < 5) }' || fail "overhead $pct % is not under 5 % (twice)"
fi

echo "cli: all checks passed"
