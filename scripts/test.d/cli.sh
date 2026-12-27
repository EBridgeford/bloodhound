#!/usr/bin/env bash
# bloodhound end-to-end checks (perf tier, unprivileged, on this host): build bloodhound and the fixtures, run the
# scenarios under it and check the run directories (summary.json, manifest.json, tables/), the baseline diff, the
# query commands (top, report, diff, last), exit-status passthrough, signals, exec, and the overhead of observation.
# Exits non-zero on the first failure.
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
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound
# The prefix for scripts/overhead-bench: observe quietly into a scratch root, pass the target's output through. A
# POSIX sh script with no subshell, so the wrapper adds one short exec to the observed time.
printf '#!/bin/sh\nexec "%s" run --quiet --out %s/bench -- "$@"\n' "$BH" "$T" > out/bin/bh-quiet
chmod +x out/bin/bh-quiet

# The run directory of the last run under a root (<root>/last names it).
rundir() { echo "$1/$(cat "$1/last")"; }

# A run's tables and layout: every table of the manifest is there, sketches/ exists, capture/ is gone.
layout_ok() { # dir name
    local d=$1 name=$2
    [ -s "$d/summary.json" ] || fail "$name: no summary.json"
    [ -f "$d/manifest.json" ] || fail "$name: no manifest.json"
    [ -d "$d/sketches" ] || fail "$name: no sketches/"
    [ ! -e "$d/capture" ] || fail "$name: capture/ left behind after sealing"
    for t in $(jq -r '.tables | keys[]' "$d/manifest.json"); do
        [ -f "$d/tables/$t.arrow" ] || fail "$name: tables/$t.arrow missing"
    done
}

# --- rfx hot and bfx hot: the three spin functions, by self and by total share -------------------------
"$BH" run --quiet --label rfx --out "$T/rfx" -- out/fixtures/rfx hot
RFX=$(rundir "$T/rfx")
"$BH" run --quiet --label bfx --out "$T/bfx" -- out/fixtures/bfx hot
BFX=$(rundir "$T/bfx")
layout_ok "$RFX" rfx
layout_ok "$BFX" bfx
ok "run directories: summary, manifest, tables, sketches/, no capture/"

jq -e '.schema == "bloodhound.summary.v1"' "$RFX/summary.json" >/dev/null || fail "rfx: no summary schema"
# rfx: hot_spin is the leaf, so it is the top self function with about 70 % (fixture: 7 : 2 : 1 units).
top=$(jq -r '.hot_functions[0].function' "$RFX/summary.json")
case "$top" in *hot_spin*) ok "rfx top hot function is $top" ;; *) fail "rfx top hot function is '$top', not hot_spin" ;; esac
self=$(jq -r '.hot_functions[0].self_pct' "$RFX/summary.json")
awk -v p="$self" 'BEGIN { exit !(p >= 55 && p <= 85) }' || fail "rfx hot_spin self_pct $self is not within 15 points of 70"
second=$(jq -r '.hot_functions[1].function' "$RFX/summary.json")
third=$(jq -r '.hot_functions[2].function' "$RFX/summary.json")
case "$second" in *warm_spin*) ;; *) fail "rfx second hot function is '$second', not warm_spin" ;; esac
case "$third" in *cold_spin*) ;; *) fail "rfx third hot function is '$third', not cold_spin" ;; esac
ok "rfx self shares: $top $self%, then $second, $third"

# top: the same order, from the query command (compact JSON, self share first).
tn=$("$BH" top "$RFX" -n 3 | jq -r '.rows[0].name')
case "$tn" in *hot_spin*) ok "top RUN: first row $tn" ;; *) fail "top: first row is '$tn', not hot_spin" ;; esac
tv=$("$BH" top "$RFX" -n 1 | jq -r '.rows[0].value')
awk -v p="$tv" 'BEGIN { exit !(p >= 55 && p <= 85) }' || fail "top: hot_spin value $tv not in 55..85"

# The finding names hot_spin with a file:line.
loc=$(jq -r '[.findings[] | select(.code == "cpu.hot_function" and (.subject | contains("hot_spin")))][0].title' "$RFX/summary.json")
case "$loc" in *.rs:[0-9]*) ok "rfx cpu.hot_function location: $loc" ;; *) fail "rfx cpu.hot_function for hot_spin has no file:line: '$loc'" ;; esac

# The user's own line: hot_spin's hot_functions row names main.rs (its call site in hot), not core's line; by_physical
# puts hot_spin first; run.exe is the absolute path of the program.
uloc=$(jq -r '[.hot_functions[] | select(.function | contains("hot_spin"))][0].user_location' "$RFX/summary.json")
case "$uloc" in *main.rs:[0-9]*) ok "rfx hot_spin user location: $uloc" ;; *) fail "rfx hot_spin user location is '$uloc', not main.rs:N" ;; esac
phys=$(jq -r '.by_physical[0].function' "$RFX/summary.json")
case "$phys" in *hot_spin*) ok "rfx by_physical top: $phys" ;; *) fail "rfx by_physical top is '$phys', not hot_spin" ;; esac
exe=$(jq -r '.run.exe' "$RFX/summary.json")
case "$exe" in /*/out/fixtures/rfx) ok "run.exe is $exe" ;; *) fail "run.exe is '$exe'" ;; esac

# bfx: the spin kernel is inlined into hot_spin, so self goes to the innermost inlined frame (bfx.spin). The
# caller-side (total) shares still split 7 : 2 : 1 by function, which is what this checks.
bfx_inl=$(jq -r '[.hot_functions[] | select(.function == "bfx.spin")][0].inlined_into' "$BFX/summary.json")
[ "$bfx_inl" = "bfx.hot_spin" ] || fail "bfx.spin inlined_into is '$bfx_inl', not bfx.hot_spin"
bfx_phys=$(jq -r '.by_physical[0].function' "$BFX/summary.json")
[ "$bfx_phys" = "bfx.hot_spin" ] || fail "bfx by_physical top is '$bfx_phys', not bfx.hot_spin"
ok "bfx: bfx.spin is inlined into bfx.hot_spin, which tops by_physical"
read -r n1 a n2 b n3 c <<<"$("$BH" top "$BFX" --by total -n 20 | jq -r '[.rows[] | select(.name | test("_spin$"))][0:3] | map("\(.name) \(.value)") | join(" ")')"
case "$n1" in *hot_spin) ;; *) fail "bfx total order: first is '$n1', not hot_spin" ;; esac
case "$n2" in *warm_spin) ;; *) fail "bfx total order: second is '$n2', not warm_spin" ;; esac
case "$n3" in *cold_spin) ;; *) fail "bfx total order: third is '$n3', not cold_spin" ;; esac
echo "cli: bfx total shares: $n1 $a, $n2 $b, $n3 $c"
echo "$a $b $c" | awk '{ exit !($1 >= 55 && $1 <= 85 && $2 >= 10 && $2 <= 30 && $3 >= 3 && $3 <= 20) }' \
    || fail "bfx total shares are not hot_spin ~70, warm_spin ~20, cold_spin ~10"
ok "bfx total shares split 7:2:1 (hot_spin, warm_spin, cold_spin)"

# --- scenarios that the counters must show ---------------------------------------------------------------
"$BH" run --quiet --label sleepy --out "$T/sleepy" -- out/fixtures/rfx sleepy 5 40
SLEEPY=$(rundir "$T/sleepy")
off=$(jq -r '.headline.off_cpu_ms' "$SLEEPY/summary.json")
awk -v p="$off" 'BEGIN { exit !(p >= 150) }' || fail "sleepy off_cpu_ms $off < 150"
vol=$(jq -r '.headline.ctx_switches_voluntary' "$SLEEPY/summary.json")
[ "$vol" -ge 5 ] || fail "sleepy voluntary switches $vol < 5"
# top --kind off_cpu: on the perf tier a sleeping program has no on-CPU stack to attribute its blocked time to (its
# off-CPU samples carry the empty stack; the summary's off_cpu list is empty too), so the rows are empty here. The eBPF
# tier adds true off-CPU stacks. This checks the command's output shape and that the blocked time is in the table.
offkind=$("$BH" top "$SLEEPY" --kind off_cpu --by time | jq -r '.kind')
[ "$offkind" = off_cpu ] || fail "top --kind off_cpu: kind is '$offkind'"
ok "sleepy: off_cpu ${off} ms, voluntary switches $vol (top --kind off_cpu answers; no perf-tier off-CPU stacks)"

"$BH" run --quiet --label faults --out "$T/faults" -- out/fixtures/rfx faults 64
FAULTS=$(rundir "$T/faults")
minflt=$(jq -r '.headline.page_faults_minor' "$FAULTS/summary.json")
[ "$minflt" -ge $((64 * 256)) ] || fail "faults minor faults $minflt < $((64 * 256))"
ok "faults 64: $minflt minor faults"

"$BH" run --quiet --label threads --out "$T/threads" -- out/fixtures/rfx threads 4 2000
THREADS=$(rundir "$T/threads")
nthreads=$(jq -r '.tables.threads.rows' "$THREADS/manifest.json")
[ "$nthreads" -eq 5 ] || fail "threads 4: $nthreads threads reported, expected 5"
ok "threads 4 2000: 5 threads reported (manifest)"

# --- the run directory: manifest row counts, keep-raw, and the layout of the default run ---------------------
[ "$(jq -r '.failed_tables' "$RFX/manifest.json")" = "0" ] || fail "rfx: failed tables in manifest"
"$BH" run --quiet --label keep --keep-raw --out "$T/keep" -- out/fixtures/rfx hot
KEEP=$(rundir "$T/keep")
[ -d "$KEEP/capture" ] || fail "--keep-raw: capture/ was removed"
[ -f "$KEEP/capture/counters.bin" ] || fail "--keep-raw: no counters.bin in capture/"
ok "--keep-raw keeps capture/; the default run removes it"

# --- the query commands: last, report, diff, doctor ------------------------------------------------------
LR="$PWD/$T/lastroot"
FX="$PWD/out/fixtures/rfx"
mkdir -p "$LR"
(cd "$LR" && "$BH" run --quiet -- "$FX" hot)
(cd "$LR" && "$BH" top last -n 1 | jq -e '.rows[0].name | contains("hot_spin")' >/dev/null) || fail "top last: not hot_spin"
(cd "$LR" && "$BH" report last | jq -e '.schema == "bloodhound.summary.v1"' >/dev/null) || fail "report last"
ok "last: runs/last names the newest run for top and report"

"$BH" report "$RFX" | jq -e '.schema == "bloodhound.summary.v1"' >/dev/null || fail "report does not print the summary"
"$BH" doctor | jq -e '.perf_sampling_on_child | type == "boolean"' >/dev/null || fail "doctor output"
"$BH" --help | grep -q 'bloodhound run' || fail "--help"
ok "report, doctor and --help"

# --- baseline: the second run of the same program against the first. A diff of two single runs reports facts: the
# metrics of both sides, no interval (one value per side: ratio_basis none), and the comparability (exit 0). Bench sets are
# checked in bench.sh.
"$BH" run --quiet --label cur --out "$T/cur" --baseline "$RFX/summary.json" -- out/fixtures/rfx hot
CUR=$(rundir "$T/cur")
"$BH" diff "$RFX" "$CUR" > "$T/diff.json" || fail "baseline diff: exit $?"
jq -e '.interleaved == false and (.metrics | has("target_wall_ns")) and .metrics.target_wall_ns.ratio_basis == "none" and (.metrics.target_wall_ns.ci_note | startswith("InsufficientSamples")) and (.comparability.differing | type == "array")' "$T/diff.json" >/dev/null \
    || fail "baseline diff: not the facts of two single runs (no interval, the comparability listed): $(jq -c '.metrics.target_wall_ns' "$T/diff.json" | cut -c1-200)"
ok "baseline diff: the facts of two single runs (target_wall_ns: $(jq -r .metrics.target_wall_ns.n_base "$T/diff.json") vs $(jq -r .metrics.target_wall_ns.n_current "$T/diff.json") value, no interval), exit 0"

# diff of a small-writes run against a buffered-writes run: one value per side cannot give sys_ns an interval (InsufficientSamples);
# the intervals of bench sets are checked in bench.sh.
"$BH" run --quiet --label small --out "$T/small" -- out/fixtures/rfx small-writes
"$BH" run --quiet --label buffered --out "$T/buffered" -- out/fixtures/rfx buffered-writes
SMALL=$(rundir "$T/small")
BUF=$(rundir "$T/buffered")
"$BH" diff "$SMALL" "$BUF" > "$T/small-vs-buffered.json"
sysv=$(jq -r '.metrics.sys_ns | "\(.ratio_basis) \(.ci_note)"' "$T/small-vs-buffered.json")
case "$sysv" in "none InsufficientSamples"*) ok "diff small-writes vs buffered-writes (one run each): sys_ns $sysv, the values on both sides in the facts" ;;
    *) fail "diff small-writes vs buffered-writes: sys_ns facts are '$sysv', expected none InsufficientSamples" ;;
esac
# --- signals: a signal sent to bloodhound by a process reaches the target; bloodhound waits, writes the run
# directory and exits with the target's status (128 + signal). The helper runs in the background; bloodhound runs
# in the foreground, because a background job in a non-interactive shell starts with SIGINT ignored.
for SIG in INT TERM; do
    want=130; [ "$SIG" = TERM ] && want=143
    label="sig-$SIG-probe"
    ( sleep 0.5; pkill -"$SIG" -f "label $label" ) &
    set +e
    s0=$(date +%s%N)
    "$BH" run --quiet --label "$label" --out "$T/$label" -- sleep 5
    rc=$?
    set -e
    s1=$(date +%s%N)
    wait
    [ "$rc" -eq "$want" ] || fail "SIG$SIG: bloodhound exit $rc, expected $want"
    ms=$(( (s1 - s0) / 1000000 ))
    [ "$ms" -lt 2500 ] || fail "SIG$SIG: bloodhound took $ms ms after the signal (expected about 1 s)"
    SIGD=$(rundir "$T/$label")
    jq -e '.run.signalled == true and .run.exit_code == '"$want" "$SIGD/summary.json" >/dev/null \
        || fail "SIG$SIG: summary does not show signalled and exit $want"
    off=$(jq -r '.headline.off_cpu_ms' "$SIGD/summary.json")
    awk -v p="$off" 'BEGIN { exit !(p >= 300) }' || fail "SIG$SIG: off_cpu_ms $off < 300"
    layout_ok "$SIGD" "SIG$SIG"
    ok "SIG$SIG to bloodhound: exit $rc after $ms ms, summary signalled, off_cpu $off ms"
done

# --- exec: the program is resolved once, and the child issues exactly one execve for it --------------------
if command -v strace >/dev/null 2>&1; then
    strace -f -e trace=execve -o "$T/execve.txt" "$BH" run --quiet --label execve --out "$T/execve" \
        -- true
    n=$(grep -c 'execve("[^"]*/true"' "$T/execve.txt" || true)
    [ "$n" -eq 1 ] || fail "execve: $n execve calls for true, expected 1 (see $T/execve.txt)"
    bad=$(grep -c 'execve("[^"]*/true".*= -1' "$T/execve.txt" || true)
    [ "$bad" -eq 0 ] || fail "execve: $bad failed execve calls for true"
    exe=$(jq -r '.run.exe' "$(rundir "$T/execve")/summary.json")
    case "$exe" in /*/true) ok "execve: one execve for true; run.exe is $exe" ;; *) fail "run.exe is '$exe'" ;; esac
else
    echo "cli: strace not found; skipping the execve count"
fi

# A program that is not on PATH: exit 127, no child.
set +e
"$BH" run --quiet --out "$T/missing" -- no-such-program-bh-xyz
rc=$?
set -e
[ "$rc" -eq 127 ] || fail "missing program: exit $rc, expected 127"
ok "missing program: exit 127"

# Exit status passthrough.
set +e
"$BH" run --quiet --out "$T/exit3" -- sh -c 'exit 3'
rc=$?
set -e
[ "$rc" -eq 3 ] || fail "exit status: expected 3 from sh -c 'exit 3', got $rc"
ok "exit status passes through (3)"

# --- query latency: each query reads only the summary and the manifest, so each is far under a second -------
for q in "top $RFX -n 10" "report $RFX" "diff $RFX $CUR" "top $BFX --by total"; do
    s=$(date +%s%N)
    "$BH" $q >/dev/null
    e=$(date +%s%N)
    ms=$(( (e - s) / 1000000 ))
    [ "$ms" -lt 1000 ] || fail "query '$q' took $ms ms (expected under 1 s)"
done
ok "queries (top, report, diff) each take under 1 s"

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

# The summary is the agent's view: each fixture run's summary.json stays within 4.5 KB (4500 bytes). The detail is
# behind the drill-down ids (function_id, nr, next) and the run's tables.
for pair in "rfx:$RFX" "bfx:$BFX" "sleepy:$SLEEPY" "faults:$FAULTS" "threads:$THREADS"; do
    n=${pair%%:*}; d=${pair#*:}
    size=$(wc -c < "$d/summary.json")
    [ "$size" -le 4500 ] || fail "$n: summary.json is $size bytes, over the 4.5 KB budget"
    ok "summary $n: $size bytes"
done

# Findings carry the trie stack_id: the first cpu finding's id explains to the same function (its leaf).
SID=$(jq -r '[.findings[] | select(.code | startswith("cpu."))][0].stack_id // 0' "$RFX/summary.json")
FN=$(jq -r '[.findings[] | select(.code | startswith("cpu."))][0].subject // ""' "$RFX/summary.json")
[ -n "$FN" ] && [ "$SID" -gt 0 ] || fail "rfx: the first cpu finding has no stack_id (subject '$FN', stack_id $SID)"
LEAF=$("$BH" explain "$RFX" "$SID" | jq -r '.frames[-1].function')
[ "$LEAF" = "$FN" ] || fail "rfx: stack_id $SID explains to '$LEAF', not the finding's '$FN'"
ok "rfx: finding stack_id $SID explains to $LEAF"

# Counters: a counter that did not run is absent, never 0. A short target (a few ms) may get no PMU turn for cycles; the
# run then says so in the perf.counters collector. Its drops and target time are in the headline.
"$BH" run --quiet --label sw --out "$T/sw" -- out/fixtures/rfx small-writes 50 || fail "sw: run failed"
SW=$(rundir "$T/sw")
# A hardware counter that reads 0 is absent instead (software counters may be 0: no migrations, no major faults).
jq -e '[with_entries(select(.key | startswith("counter.") and (test("task_clock|context_switches|migrations|faults") | not)))[] | . > 0] | all' "$SW/metrics.json" >/dev/null \
    || fail "sw: a hardware counter reads 0 (it must be absent instead): $(jq -c 'with_entries(select(.key|startswith("counter.")))' "$SW/metrics.json")"
jq -e 'has("counter.task_clock_ns") and has("counter.instructions")' "$SW/metrics.json" >/dev/null \
    || fail "sw: task_clock or instructions is missing"
if jq -e 'has("counter.cycles")' "$SW/metrics.json" >/dev/null; then
    ok "sw: cycles, instructions and task_clock counted"
else
    jq -e '.run.collectors | index("perf.counters")' "$SW/summary.json" >/dev/null || fail "sw: cycles is absent with no perf.counters note"
    ok "sw: cycles absent (PMU turn missed), noted in perf.counters"
fi
jq -e '.headline.target_wall_ms > 0 and .headline.target_wall_ms < .headline.wall_ms' "$SW/summary.json" >/dev/null \
    || fail "sw: target_wall_ms is not below wall_ms"
ok "sw: target $(jq -r .headline.target_wall_ms "$SW/summary.json") ms of wall $(jq -r .headline.wall_ms "$SW/summary.json") ms"

echo "cli: all checks passed"
