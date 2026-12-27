#!/usr/bin/env bash
# sealperf: the seal's time and peak RSS on a large capture, and that every query returns (top --kind fault most of all).
# The target is many threads and many processes at once: rfx mixed 6 (about six seconds of every scenario, threads and
# faults included) and then rfx fork 200 (200 child processes), observed with run --hz 2999 --fault-stacks --keep-raw on
# the perf tier. The capture is then sealed; the seal
# must finish within SEAL_MAX_S seconds and under SEAL_MAX_KB peak RSS (both generous: the sealed W3 capture of the
# Blood build is ~6 s and ~1.5 GB, and the bounds catch a return to quadratic work, not a few percent). top --kind fault,
# top, hot-path and report must each return within QUERY_MAX_S seconds with exit 0 and JSON.
# Run from the repo root in the devshell:  nix develop -c bash scripts/test.d/sealperf.sh
# Artefacts go under out/sealperf/. Exits non-zero on the first failure.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "sealperf: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

SEAL_MAX_S=${SEAL_MAX_S:-30}
SEAL_MAX_KB=${SEAL_MAX_KB:-1200000}
QUERY_MAX_S=${QUERY_MAX_S:-10}

T=out/sealperf
rm -rf "$T"
mkdir -p "$T" out/bin
fail() { echo "sealperf: FAIL: $*" >&2; exit 1; }
ok() { echo "sealperf: ok: $*"; }

scripts/build-fixtures >/dev/null
[ -x out/fixtures/rfx ] || fail "out/fixtures/rfx was not built"
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound

# 1. The capture: rfx threads plus 200 short processes under one run, kept with --fault-stacks.
"$BH" run --quiet --label sealperf --hz 2999 --fault-stacks --keep-raw --out "$T/run" -- \
    sh -c 'out/fixtures/rfx mixed 6; out/fixtures/rfx fork 200' \
    > /dev/null 2> "$T/run.err" || { cat "$T/run.err" >&2; fail "run of the target failed"; }
RUN=$T/run/$(ls -t "$T/run" | grep '^sealperf-' | head -1)
CAP=$RUN/capture
[ -f "$CAP/run.json" ] && [ -f "$CAP/perf-0.bin" ] || fail "no kept capture under $RUN"
PROCS=$(jq '.tables.processes.rows' "$RUN/manifest.json")
THREADS=$(jq '.tables.threads.rows' "$RUN/manifest.json")
SAMPLES=$(jq '.tables.samples.rows' "$RUN/manifest.json")
echo "sealperf: capture has $SAMPLES samples, $THREADS threads, $PROCS processes"
[ "$THREADS" -ge 8 ] || fail "expected at least 8 threads in the capture, got $THREADS"
[ "$PROCS" -ge 100 ] || fail "expected at least 100 processes in the capture (fork 200), got $PROCS"
[ "$SAMPLES" -ge 50000 ] || fail "expected at least 50000 samples in the capture, got $SAMPLES"

# 2. The seal, timed: wall seconds and peak RSS (GNU time, from /usr/bin/time or env time).
S=$T/seal
rm -rf "$S"; mkdir -p "$S"
TIMEF=$T/seal.time
/usr/bin/env time -f "%e %M" -o "$TIMEF" "$BH" seal "$CAP" --out "$S" > /dev/null 2> "$T/seal.err" \
    || { cat "$T/seal.err" >&2; fail "seal refused"; }
read -r WALL RSS < <(tail -n 1 "$TIMEF")
echo "sealperf: seal wall ${WALL}s, peak RSS ${RSS} KB (bounds ${SEAL_MAX_S}s, ${SEAL_MAX_KB} KB)"
awk -v w="$WALL" -v m="$SEAL_MAX_S" 'BEGIN { exit !(w <= m) }' || fail "seal took ${WALL}s, over ${SEAL_MAX_S}s"
[ "$RSS" -le "$SEAL_MAX_KB" ] || fail "seal peak RSS ${RSS} KB, over ${SEAL_MAX_KB} KB"
SEALED=$(ls -td "$S"/*/ | head -1)
[ -f "$SEALED/manifest.json" ] && [ -f "$SEALED/summary.json" ] || fail "the seal wrote no manifest/summary"
for t in samples events stacks functions stack_totals; do
    [ -f "$SEALED/tables/$t.arrow" ] || fail "the seal wrote no tables/$t.arrow"
done
uv run --quiet "$ROOT/scripts/test.d/stack_totals_check.py" "$SEALED" || fail "stack_totals does not match the samples and stacks tables"
ok "seal: ${WALL}s, ${RSS} KB, $(jq '.tables | length' "$SEALED/manifest.json") tables"

# 3. Every query returns in time, with exit 0 and JSON. The fault query is the one that did not finish before.
query() {
    local name=$1; shift
    local t0 t1 rc
    t0=$(date +%s%N)
    rc=0
    timeout "$QUERY_MAX_S" "$BH" "$@" > "$T/q-$name.json" 2> "$T/q-$name.err" || rc=$?
    t1=$(date +%s%N)
    [ "$rc" -eq 0 ] || { cat "$T/q-$name.err" >&2; fail "$name exited $rc (timeout is ${QUERY_MAX_S}s)"; }
    jq -e . "$T/q-$name.json" > /dev/null || fail "$name printed no JSON"
    echo "$name $(( (t1 - t0) / 1000000 )) ms"
}
query fault top "$RUN" --kind fault -n 5
jq -e '.kind == "fault" and (.rows | length) > 0' "$T/q-fault.json" > /dev/null \
    || fail "top --kind fault returned no rows for a run kept with --fault-stacks"
query top_self top "$RUN" --kind function --by self -n 5
query hot_path hot-path "$RUN" --min-pct 70 -n 5
query report report "$RUN"
ok "queries return: top --kind fault (rows present), top, hot-path, report"
# 4. Optional: SEALPERF_CAPTURE names a larger kept capture (a run's capture/, e.g. the Blood build of W3, ~1.5 M samples and
# ~350 k stack nodes). Its seal gets the same bounds, and top --kind fault must return on it too: the fault query's cost grows
# with the trie, which this rfx capture is too small to show. Not run by default.
if [ -n "${SEALPERF_CAPTURE:-}" ]; then
    BIG=$T/big
    rm -rf "$BIG"; mkdir -p "$BIG"
    /usr/bin/env time -f "%e %M" -o "$T/big.time" "$BH" seal "$SEALPERF_CAPTURE" --out "$BIG" > /dev/null 2> "$T/big.err" \
        || { cat "$T/big.err" >&2; fail "seal of SEALPERF_CAPTURE refused"; }
    read -r BWALL BRSS < <(tail -n 1 "$T/big.time")
    echo "sealperf: big capture seal wall ${BWALL}s, peak RSS ${BRSS} KB"
    awk -v w="$BWALL" -v m="$SEAL_MAX_S" 'BEGIN { exit !(w <= m) }' || fail "big capture seal took ${BWALL}s, over ${SEAL_MAX_S}s"
    [ "$BRSS" -le "$SEAL_MAX_KB" ] || fail "big capture seal peak RSS ${BRSS} KB, over ${SEAL_MAX_KB} KB"
    BRUN=$(ls -td "$BIG"/*/ | head -1)
    t0=$(date +%s%N)
    timeout "$QUERY_MAX_S" "$BH" top "$BRUN" --kind fault -n 5 > "$T/big-fault.json" 2> "$T/big-fault.err" \
        || { cat "$T/big-fault.err" >&2; fail "top --kind fault on the big capture did not return within ${QUERY_MAX_S}s"; }
    t1=$(date +%s%N)
    jq -e '.kind == "fault"' "$T/big-fault.json" > /dev/null || fail "top --kind fault on the big capture printed no fault result"
    echo "sealperf: big capture top --kind fault $(( (t1 - t0) / 1000000 )) ms"
    ok "big capture: seal bounds and top --kind fault"
fi
echo "sealperf: all checks passed"
