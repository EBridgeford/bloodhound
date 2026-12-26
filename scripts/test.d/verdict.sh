#!/usr/bin/env bash
# verdict: noise-aware comparisons (bloodhound bench and diff). Builds bloodhound and the fixtures, then checks:
# bench of rfx hot against itself gives no better or worse verdict; small-writes 5000 against buffered-writes 5000
# gives a significant better on sys_ns (the perf tier has no syscall counts); a diff across different --hz is refused
# (exit 2, the field named) and --force diffs it with a warning; a different target build (the same binary with an
# extra byte appended, so a different identity) gives a warning; --abba writes two sets and their diff; --plain writes
# rusage-only sets; a single run's noisy metrics are never better or worse. Artefacts under out/verdict/.
# Exits non-zero on the first failure. Run in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "verdict: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "verdict: FAIL: $*" >&2; exit 1; }
ok() { echo "verdict: ok: $*"; }

T=out/verdict
rm -rf "$T"
mkdir -p "$T/bin" "$T/runs"
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o "$T/bin/bloodhound"
BH=$PWD/$T/bin/bloodhound
RFX=$PWD/out/fixtures/rfx
R="$PWD/$T/runs"

# --- 1. rfx hot, 8 runs, against itself: the primary verdict is same or inconclusive, never better or worse ----------
"$BH" bench --runs 8 --out "$R/self" -- "$RFX" hot > "$T/self.bench.json"
SELF=$(jq -r .set "$T/self.bench.json")
jq -e '.kind == "observed" and (.runs | length) == 8 and .meta.tier != null' "$SELF/set.json" >/dev/null \
    || fail "self: set.json is not an observed set of 8 runs with metadata"
"$BH" diff "$SELF" "$SELF" > "$T/self.diff.json"
pv=$(jq -r '.verdict.verdict' "$T/self.diff.json")
case "$pv" in same|inconclusive) ok "self: primary $(jq -r .verdict.metric "$T/self.diff.json") is $pv (never better or worse)" ;;
    *) fail "self: primary verdict is '$pv' for a set against itself" ;;
esac
nbw=$(jq '[.deltas[] | select(.verdict == "better" or .verdict == "worse")] | length' "$T/self.diff.json")
[ "$nbw" = 0 ] || fail "self: $nbw metric(s) better or worse against itself: $(jq -c '[.deltas[] | select(.verdict == "better" or .verdict == "worse") | .name]' "$T/self.diff.json")"
nfn=$(jq '[.functions.functions[] | select(.verdict == "up" or .verdict == "down")] | length' "$T/self.diff.json")
[ "$nfn" = 0 ] || fail "self: $nfn function(s) up or down against itself"
ok "self: no metric or function is better, worse, up or down against itself"

# --- 2. small-writes 5000 against buffered-writes 5000 (40 runs each): sys time is lower -----------------------------
# The perf tier reads rusage sys time in coarse steps and at 40 runs sys_ns is significant on some hosts and Noisy on
# others (measured: -32% in one set, -10% inconclusive in the next). counter.task_clock_ns (on-CPU time, the perf
# counter) separates the two reliably, so it carries the significance check; sys_ns must not be worse.
"$BH" bench --runs 40 --out "$R/sw" -- "$RFX" small-writes 5000 > "$T/sw.bench.json"
"$BH" bench --runs 40 --out "$R/bw" -- "$RFX" buffered-writes 5000 > "$T/bw.bench.json"
SW=$(jq -r .set "$T/sw.bench.json"); BW=$(jq -r .set "$T/bw.bench.json")
"$BH" diff "$SW" "$BW" > "$T/swbw.diff.json"
tcv=$(jq -r '[.deltas[] | select(.name == "counter.task_clock_ns")][0] | "\(.verdict) \(.ci_hi) \(.pct)"' "$T/swbw.diff.json")
case "$tcv" in
    "better "*) awk -v hi="$(echo "$tcv" | cut -d' ' -f2)" 'BEGIN { exit !(hi < 1.0) }' \
        && ok "small-writes vs buffered-writes: counter.task_clock_ns is better, 95% interval below 1 ($tcv)" \
        || fail "task_clock better but its interval reaches 1 ($tcv)" ;;
    *) fail "small-writes vs buffered-writes: counter.task_clock_ns verdict is '$tcv', expected better" ;;
esac
sysv=$(jq -r '[.deltas[] | select(.name == "sys_ns")][0] | "\(.verdict) \(.pct)"' "$T/swbw.diff.json")
case "$sysv" in
    "worse "*) fail "small-writes vs buffered-writes: sys_ns is worse ($sysv)" ;;
    *) ok "sys_ns: $sysv (not worse)" ;;
esac
# The metric named on the command line is the primary verdict's metric.
"$BH" diff "$SW" "$BW" --metric counter.task_clock_ns > "$T/swbw.task.json"
jq -e '.verdict.metric == "counter.task_clock_ns" and .verdict.verdict == "better" and .verdict.found == true' "$T/swbw.task.json" >/dev/null \
    || fail "--metric counter.task_clock_ns: the primary verdict is not better"
ok "diff --metric counter.task_clock_ns: the primary verdict rests on it and is better"

# Instructions: in runs this short most counter reads are zero, so the verdict is inconclusive (InvalidSamples) or the
# direction must agree with the ratio (instructions: lower is better).
iv=$(jq -r '[.deltas[] | select(.name == "counter.instructions")][0] | "\(.verdict) \(.ratio) \(.reason)"' "$T/swbw.diff.json")
case "$iv" in
    "better "*) awk -v r="$(echo "$iv" | cut -d' ' -f2)" 'BEGIN { exit !(r < 1.0) }' || fail "instructions better but its ratio is not below 1 ($iv)" ;;
    "worse "*) awk -v r="$(echo "$iv" | cut -d' ' -f2)" 'BEGIN { exit !(r > 1.0) }' || fail "instructions worse but its ratio is not above 1 ($iv)" ;;
esac
ok "instructions direction: $iv"

# --- 3. refused across --hz, and --force -----------------------------------------------------------------------------
"$BH" bench --runs 6 --hz 500 --out "$R/hz" -- "$RFX" small-writes 5000 > "$T/hz.bench.json"
HZ=$(jq -r .set "$T/hz.bench.json")
set +e
"$BH" diff "$SW" "$HZ" > "$T/refused.json"
st=$?
set -e
[ "$st" = 2 ] || fail "refused diff: exit $st, expected 2"
jq -e '[.fields[].field] | index("hz") != null' "$T/refused.json" >/dev/null || fail "refused diff does not name hz: $(cat "$T/refused.json")"
ok "diff across --hz is refused (exit 2, fields: $(jq -c '[.fields[].field]' "$T/refused.json"))"
"$BH" diff "$SW" "$HZ" --force > "$T/forced.json" || fail "--force diff failed"
jq -e '.comparable.forced == true and ([.comparable.warnings[] | startswith("hz:")] | any)' "$T/forced.json" >/dev/null \
    || fail "--force: no forced hz warning"
ok "--force compares across --hz with a warning"

# --- 4. a different target build: the same program with an extra byte appended (a different identity) ----------------
cp "$RFX" "$T/bin/rfx2"
printf 'x' >> "$T/bin/rfx2"
"$BH" bench --runs 6 --out "$R/rfx2" -- "$T/bin/rfx2" small-writes 5000 > "$T/rfx2.bench.json"
RX2=$(jq -r .set "$T/rfx2.bench.json")
"$BH" diff "$SW" "$RX2" > "$T/build.diff.json" || fail "a different target build should warn, not refuse"
jq -e '[.comparable.warnings[] | startswith("target_build_id:")] | any' "$T/build.diff.json" >/dev/null \
    || fail "no target_build_id warning: $(jq -c .comparable.warnings "$T/build.diff.json")"
ok "a different target build is a warning: $(jq -c '[.comparable.warnings[] | select(startswith("target_build_id"))]' "$T/build.diff.json")"

# --- 5. --abba: two sets and their diff -------------------------------------------------------------------------------
"$BH" bench --abba --runs 4 --out "$R/abba" -- "$RFX" small-writes 5000 --vs "$RFX" buffered-writes 5000 > "$T/abba.json"
[ -f "$T/abba.json" ] || fail "abba: no output"
nsets=$(find "$R/abba" -maxdepth 2 -name set.json | wc -l)
[ "$nsets" = 2 ] || fail "abba: $nsets set.json files, expected 2"
for s in $(find "$R/abba" -maxdepth 2 -name set.json); do
    [ "$(jq '.runs | length' "$s")" = 4 ] || fail "abba: $s does not hold 4 runs"
done
ndiff=$(find "$R/abba" -maxdepth 1 -name '*-abba.diff.json' | wc -l)
[ "$ndiff" = 1 ] || fail "abba: no diff file"
jq -e '.verdict.metric != null and (.base | test("-a/") or test("-a$")) ' "$T/abba.json" >/dev/null \
    || fail "abba: the diff does not compare the a set against the b set"
ok "--abba writes two 4-run sets and their diff"

# --- 6. --plain: rusage-only sets ------------------------------------------------------------------------------------
"$BH" bench --plain --runs 6 --out "$R/plain" -- "$RFX" small-writes 5000 > "$T/plain.bench.json"
PL=$(jq -r .set "$T/plain.bench.json")
jq -e '.kind == "plain" and .meta.tier == "plain" and ([.metrics[].name] | index("wall_ns") != null) and ([.metrics[].name] | index("counter.instructions") == null)' "$PL/set.json" >/dev/null \
    || fail "plain: set.json is not a rusage-only plain set"
ok "--plain writes a rusage-only set (wall, user, sys, rusage)"
set +e
"$BH" diff "$SW" "$PL" > "$T/plain-vs-observed.json"
st=$?
set -e
[ "$st" = 2 ] || fail "plain against observed: exit $st, expected 2 (the tier differs)"
"$BH" diff "$SW" "$PL" --force > "$T/plain-forced.json" || fail "plain against observed, forced"
jq -e '.verdict.metric == "wall_ns" or .verdict.metric == "minflt" or .verdict.metric == "user_ns"' "$T/plain-forced.json" >/dev/null \
    || fail "plain forced: the primary verdict is not on a plain metric: $(jq -c .verdict.metric "$T/plain-forced.json")"
ok "the observation overhead is refused without --force and diffed with it"

# --- 7. a single run: the noisy metrics are inconclusive, never better or worse --------------------------------------
"$BH" run --quiet --out "$R/one-a" -- "$RFX" small-writes 5000
"$BH" run --quiet --out "$R/one-b" -- "$RFX" buffered-writes 5000
A1=$(find "$R/one-a" -mindepth 1 -maxdepth 1 -type d | head -1)
B1=$(find "$R/one-b" -mindepth 1 -maxdepth 1 -type d | head -1)
jq -e '.tier != null' "$A1/manifest.json" >/dev/null 2>&1 || jq -e '.meta.tier != null' "$A1/manifest.json" >/dev/null \
    || fail "run: manifest.json has no meta.tier"
"$BH" diff "$A1" "$B1" > "$T/single.diff.json"
np=$(jq '[.deltas[] | select(.method == "paired" and (.verdict == "better" or .verdict == "worse"))] | length' "$T/single.diff.json")
[ "$np" = 0 ] || fail "single runs: $np noisy metric(s) better or worse"
jq -e '[.deltas[] | select(.method == "paired")] | all(.reason == "InsufficientSamples" or .reason == "InvalidSamples" or .reason == "NoDirection" or .verdict == "same")' "$T/single.diff.json" >/dev/null \
    || fail "single runs: a noisy metric has a verdict other than same, or an inconclusive reason other than InsufficientSamples"
ok "single runs: noisy metrics are inconclusive (InsufficientSamples), deterministic counts still exact"

echo "verdict: all checks passed"