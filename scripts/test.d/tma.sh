#!/usr/bin/env bash
# bloodhound top-down (TMA) level 1 checks, on this host (AMD Zen 4):
#  - the unit tests (the CPU table choice, the AMD raw configs, the level 1 and fallback blocks);
#  - three scenarios (scripts/test.d/tma-scenarios.rs: spin, chase, branch) run with run --topdown: the block is level1, the
#    five counts have mux 1, and the four fractions agree with perf stat -M PipelineL1 on the same program (perf multiplexes
#    its groups, so the tolerance is 0.02 of the slots; the largest difference seen was 0.004);
#  - the expected shapes: spin mostly retiring, chase mostly backend bound. The branch scenario is recorded, not forced:
#    on this host its bad_speculation is a minority and its frontend_bound is the larger share (docs/topdown.md, "Why
#    branches read as frontend"), and the check asserts that fact, so a change in it shows up here;
#  - a run without --topdown falls back to cycles, instructions and IPC with a reason;
#  - the topdown command prints the same six formulas as the block;
#  - a baseline summary written before the block existed still loads (--baseline gives a diff).
# Exits non-zero on the first failure. Artefacts go under out/tma/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "tma: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "tma: FAIL: $*" >&2; exit 1; }
ok() { echo "tma: ok: $*"; }

T=out/tma
SC=$PWD/$T/bin/tma-scenarios
rm -rf "$T"
mkdir -p "$T/bin" out/bin

blood test >"$T.unit.log" 2>&1 || { tail -30 "$T.unit.log" >&2; fail "blood test"; }
rm -f "$T.unit.log"
ok "blood test (the topdown, table and analysis tests are in it)"

blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null || fail "blood build of the CLI"
rustc -O --edition 2021 -o "$SC" scripts/test.d/tma-scenarios.rs || fail "rustc of the scenarios"
BH=$PWD/out/bin/bloodhound

# The summary of one run: run_td LABEL KIND N [run options...] (the run directory is out/tma/LABEL/<run_id>/; KIND is the
# scenario).
run_td() {
    local name=$1 kind=$2 n=$3
    shift 3
    rm -rf "$T/$name"
    "$BH" run --quiet --out "$T/$name" "$@" -- "$SC" "$kind" "$n" >/dev/null 2>&1 || fail "bloodhound run failed ($name)"
    local d
    d=$(ls -d "$T/$name"/*/ | head -1)
    echo "$d"summary.json
}

# perf's PipelineL1 metrics of the same program: "name percent" lines.
perf_l1() {
    local name=$1 n=$2
    nix shell nixpkgs#perf -c perf stat -x, -M PipelineL1 -o "$T/perf-$name.csv" -- "$SC" "$name" "$n" >/dev/null 2>&1 ||
        fail "perf stat -M PipelineL1 failed ($name)"
    awk -F, 'NF >= 7 && $7 ~ /%/ { n = $7; sub(/^%  */, "", n); print n, $6 }' "$T/perf-$name.csv"
}

near() { # name ours percent-from-perf
    awk -v a="$2" -v b="$3" -v tol=0.02 'BEGIN { d = a - b / 100; if (d < 0) d = -d; exit !(d <= tol) }' ||
        fail "$1: ours $2 against perf $3% is off by more than 0.02 of the slots"
}

declare -A N=( [spin]=2000000000 [chase]=20000000 [branch]=1000000000 )
for k in spin chase branch; do
    s=$(run_td "$k" "$k" "${N[$k]}" --topdown)
    mode=$(jq -r '.topdown.mode' "$s")
    [ "$mode" = level1 ] || fail "$k: mode is $mode, expected level1 ($(jq -c '.topdown.reason' "$s"))"
    [ "$(jq -r '.run.sampling.event' "$s")" = "cpu-clock:u" ] || fail "$k: --topdown should sample cpu-clock:u"
    jq -e '[.topdown.counts[].mux] | all(. == 1)' "$s" >/dev/null || fail "$k: a top-down count was multiplexed (the group is pinned)"
    jq -e '.topdown.counts | length == 5' "$s" >/dev/null || fail "$k: expected the five top-down counts"
    fe=$(jq -r '.topdown.frontend_bound' "$s"); bad=$(jq -r '.topdown.bad_speculation' "$s")
    be=$(jq -r '.topdown.backend_bound' "$s"); ret=$(jq -r '.topdown.retiring' "$s"); sum=$(jq -r '.topdown.sum' "$s")
    awk -v s="$sum" 'BEGIN { exit !(s >= 0.95 && s <= 1.05) }' || fail "$k: the four fractions sum to $sum (band 0.95..1.05)"
    perf_l1 "$k" "${N[$k]}" > "$T/perf-$k.txt"
    [ -s "$T/perf-$k.txt" ] || fail "perf gave no PipelineL1 metrics for $k"
    while read -r name pct; do
        case "$name" in
            frontend_bound) near "$k frontend_bound" "$fe" "$pct" ;;
            bad_speculation) near "$k bad_speculation" "$bad" "$pct" ;;
            backend_bound) near "$k backend_bound" "$be" "$pct" ;;
            retiring) near "$k retiring" "$ret" "$pct" ;;
        esac
    done < "$T/perf-$k.txt"
    ok "$k: level1 fe=$fe bad=$bad be=$be ret=$ret sum=$sum; perf PipelineL1 agrees within 0.02 of the slots"
    case "$k" in
        spin) awk -v r="$ret" 'BEGIN { exit !(r >= 0.9) }' || fail "spin: retiring $ret, expected mostly retiring (>= 0.9)" ;;
        chase) awk -v b="$be" 'BEGIN { exit !(b >= 0.9) }' || fail "chase: backend_bound $be, expected mostly backend bound (>= 0.9)" ;;
        branch)
            awk -v b="$bad" -v f="$fe" 'BEGIN { exit !(b >= 0.10 && f > b) }' ||
                fail "branch: bad_speculation $bad, frontend_bound $fe: the recorded shape is bad >= 0.10 with frontend above it"
            ok "branch: recorded, not as the brief expected: bad_speculation $bad is a minority and frontend_bound $fe is larger (docs/topdown.md)"
            ;;
    esac
done

# The fallback: no --topdown, so the group is not opened and the cycles and instructions pair answers.
s=$(run_td fallback spin "${N[spin]}")
[ "$(jq -r '.topdown.mode' "$s")" = fallback ] || fail "a run without --topdown is not fallback"
jq -e '.topdown.reason | length > 0' "$s" >/dev/null || fail "fallback gives no reason"
jq -e '.topdown.ipc | type == "number"' "$s" >/dev/null || fail "fallback gives no IPC"
ok "without --topdown: fallback, ipc $(jq -r '.topdown.ipc' "$s"), reason: $(jq -r '.topdown.reason' "$s")"

# The topdown command: the same block, six formulas with values.
s=$(run_td spin spin "${N[spin]}" --topdown)
d=$(dirname "$s")
c=$("$BH" topdown "$d")
[ "$(echo "$c" | jq -r '.mode')" = level1 ] || fail "topdown command: mode is not level1"
[ "$(echo "$c" | jq -r '.formulas | length')" = 6 ] || fail "topdown command: expected six formulas"
[ "$(echo "$c" | jq -r '.formulas[] | select(.metric == "retiring") | .value')" = "$(jq -r '.topdown.retiring' "$s")" ] ||
    fail "topdown command: retiring differs from the summary"
ok "topdown command: six formulas; retiring = $(echo "$c" | jq -r '.formulas[] | select(.metric == "retiring") | .formula')"

# A summary from before the block: a baseline of it still loads, so the run gets a diff.
mkdir -p "$T/old"
cp -r "$d" "$T/old/"
jq 'del(.topdown)' "$s" > "$T/old/$(basename "$d")/summary.json"
s2=$(run_td baseline spin "${N[spin]}" --topdown --baseline "$T/old/$(basename "$d")/summary.json")
[ "$(jq -r '.diff | length' "$s2")" -gt 0 ] || fail "a baseline written before the topdown block did not load (no diff)"
ok "a baseline from before the block loads: $(jq -r '.diff | length' "$s2") metric deltas"

echo "tma: all checks passed"
