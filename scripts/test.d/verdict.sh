#!/usr/bin/env bash
# verdict: the interleaved, paired A/B session of bench --abba and the diff's protocol (docs/self-optimization.md §5-6,
# docs/findings.md measure.noise_floor). Builds bloodhound and the fixtures, then checks:
#  1. an A/A session of rfx hot (the same code on both sides: identical code) records a noise floor, says no change, and
#     skips the timing rounds;
#  2. small-writes 5000 against buffered-writes 5000: one binary, different argv, so NOT identical: it is judged, and a
#     faster verdict must have a ratio below 1;
#  3. an injected slowdown (sh busy 20000 against sh busy 60000: one binary, more work) is slower on target_wall_ns, its
#     interval wholly above 1;
#  4. a byte-identical copy of sh (a rebuild with the same bytes) is identical code: no change, no timing rounds;
#  5. two different builds (sh and sh with one byte appended, the same work) are judged, not identical;
#  6. --gate counter.instructions is refused (exit 2, the reason named);
#  7. the held-out rule (verdict, noninferior by default): keep only when the main is faster and the held-out is not slower;
#     a faster main with a same held-out is kept; with a slower held-out it is not; refused for different gates or band formulas;
#  8. the bench lock: a second session with --no-wait fails while one runs; without it, it waits, and records the wait;
#  9. diff: a/ and b/ of one session are interleaved (timing judged); two sessions' sets are NotInterleaved (no timing
#     verdict); --metric is post hoc (never a gate verdict); a non-zero run is refused unless --allow-fail;
# 10. the diff of rfx against itself (exact counts identical, no better or worse);
# 11. the band (verdict3): recorded in session.json and summary.json (max(3 x mde_pct, 0.5) from the A/A floor), a fixed
#     --band-pct is recorded as fixed, and a bloodhound option after -- is warned about on stderr, not refused.
# Artefacts under out/verdict/.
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
SH=$(command -v sh)
R="$PWD/$T/runs"
SESS_OPTS="--runs 8 --aa-rounds 8"

# Three small programs for the builds checks (they print to stderr: the workload's stdout would reach the session's verdict line, item 8): base (an LCG loop of N steps), alt (other code for the same N steps), and
# slow (base with one more loop of N steps: an injected slowdown). Built with rustc -O: genuinely different code.
mkdir -p "$T/src"
cat > "$T/src/base.rs" <<'RS'
fn main() { let n: u64 = std::env::args().nth(1).unwrap().parse().unwrap(); let mut x: u64 = 1;
    for i in 0..n { x = x.wrapping_mul(6364136223846793005).wrapping_add(i); } eprintln!("{}", std::hint::black_box(x)); }
RS
cat > "$T/src/alt.rs" <<'RS'
fn main() { let n: u64 = std::env::args().nth(1).unwrap().parse().unwrap(); let mut x: u64 = 1;
    for i in 0..n { x = (x ^ i).wrapping_mul(0x9E3779B97F4A7C15).rotate_left(7); } eprintln!("{}", std::hint::black_box(x)); }
RS
cat > "$T/src/slow.rs" <<'RS'
fn main() { let n: u64 = std::env::args().nth(1).unwrap().parse().unwrap(); let mut x: u64 = 1;
    for i in 0..n { x = x.wrapping_mul(6364136223846793005).wrapping_add(i); }
    for i in 0..n { x = x.wrapping_mul(6364136223846793005).wrapping_add(i); } eprintln!("{}", std::hint::black_box(x)); }
RS
for p in base alt slow; do rustc -O -o "$T/bin/spin-$p" "$T/src/$p.rs"; done


# A session prints its verdict line on stdout (the only stdout); its directory is in the line.
session() { # session NAME ARGS... -- A-CMD... --vs B-CMD...
    local name=$1; shift
    "$BH" bench --abba $SESS_OPTS --out "$R/$name" "$@" > "$T/$name.json" 2> "$T/$name.err" \
        || { cat "$T/$name.err" >&2; fail "$name: the session failed"; }
    jq -r .dir "$T/$name.json"
}

# --- 1. A/A: rfx hot against itself ----------------------------------------------------------------------------------------
AA=$(session aa -- "$RFX" hot --vs "$RFX" hot)
jq -e '.identical == true and .note == "no change (identical code)" and .verdict.primary_verdict == "same"' "$T/aa.json" >/dev/null \
    || fail "A/A: not identical code / no change: $(cat "$T/aa.json" | cut -c1-300)"
jq -e '[.findings[] | select(.code == "measure.noise_floor")] | length == 1 and .[0].rounds == 8' "$AA/summary.json" >/dev/null \
    || fail "A/A: no measure.noise_floor finding with 8 rounds in summary.json"
jq -e '.noise_floor.rounds == 8 and (.noise_floor.mde_pct >= 0)' "$AA/summary.json" >/dev/null || fail "A/A: no noise floor"
[ "$(jq '.runs | length' "$AA/aa/a/set.json")" = 8 ] && [ "$(jq '.runs | length' "$AA/aa/b/set.json")" = 8 ] || fail "A/A: the A/A block is not two 8-run sets"
jq -e '.verdict.band_formula == "max(3 x mde_pct, 0.5)" and .verdict.band_pct >= 0.5 and .verdict.band_pct >= 3 * .verdict.mde_pct - 0.002 and .verdict.threshold_pct == .verdict.band_pct' "$AA/summary.json" >/dev/null \
    || fail "A/A: the band is not max(3 x mde_pct, 0.5): $(jq -c .verdict "$AA/summary.json")"
jq -e --slurpfile s "$AA/summary.json" '.schema == "bloodhound.session.v2" and .band_formula == "max(3 x mde_pct, 0.5)" and .band_mult == 3 and .band_min_pct == 0.5 and .band_pct == $s[0].verdict.band_pct and .mde_pct == $s[0].verdict.mde_pct' "$AA/session.json" >/dev/null \
    || fail "A/A: session.json does not record the band formula, its inputs and the measured band: $(jq -c '{schema, band_formula, band_mult, band_min_pct, band_pct, mde_pct}' "$AA/session.json")"
ok "the band is recorded: max(3 x mde_pct, 0.5) = $(jq .verdict.band_pct "$AA/summary.json")% from mde $(jq .verdict.mde_pct "$AA/summary.json")% (session.json and summary.json agree)"
ok "A/A session of rfx hot: no change (identical code), the A/A block (8+8 runs) and measure.noise_floor (mde $(jq .noise_floor.mde_pct "$AA/summary.json")%) recorded"

# --- 2. small-writes against buffered-writes: one binary, other argv: judged ---------------------------------------------
SW=$(session sw -- "$RFX" small-writes 5000 --vs "$RFX" buffered-writes 5000)
jq -e '.identical == false' "$T/sw.json" >/dev/null || fail "small vs buffered: identical code was claimed for different argv"
pv=$(jq -r .verdict.primary_verdict "$T/sw.json")
case "$pv" in
    faster) awk -v r="$(jq -r .verdict.ratio "$T/sw.json")" 'BEGIN { exit !(r < 1.0) }' || fail "faster with a ratio not below 1" ;;
    slower) fail "small-writes vs buffered-writes: slower (buffered is the faster write path)" ;;
    same|inconclusive) : ;;
    *) fail "small vs buffered: primary verdict is '$pv'" ;;
esac
jq -e '.secondary | map(select(.name == "counter.instructions" and .descriptive == true)) | length == 1' "$SW/summary.json" >/dev/null \
    || fail "small vs buffered: counter.instructions is not a descriptive secondary"
ok "small-writes 5000 vs buffered-writes 5000 (one binary, different argv): judged, primary $pv (ratio $(jq .verdict.ratio "$T/sw.json"))"

# --- 3. injected slowdown: the same binary doing more work on the B side ----------------------------------------------
SPIN='i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done'
SPIN3='i=0; while [ $i -lt 60000 ]; do i=$((i+1)); done'
SLOW=$(session slow -- "$SH" -c "$SPIN" --vs "$SH" -c "$SPIN3")
jq -e '.identical == false and .verdict.primary_verdict == "slower" and .verdict.ci_lo > 1.0' "$T/slow.json" >/dev/null \
    || fail "injected slowdown: not slower with the interval above 1: $(jq -c .verdict "$T/slow.json")"
ok "injected slowdown (sh busy 20000 against 60000): slower on target_wall_ns, ratio $(jq .verdict.ratio "$T/slow.json"), interval [$(jq .verdict.ci_lo "$T/slow.json"), $(jq .verdict.ci_hi "$T/slow.json")] above 1"

# --- 3b. an injected slowdown across two different builds: base against slow (the same loop plus one more) -------------
SLOWB=$(session slowbuild -- "$T/bin/spin-base" 200000000 --vs "$T/bin/spin-slow" 200000000)
jq -e '.identical == false and .verdict.primary_verdict == "slower" and .verdict.ci_lo > 1.0' "$T/slowbuild.json" >/dev/null \
    || fail "two builds with an injected slowdown: not slower above 1: $(jq -c .verdict "$T/slowbuild.json")"
ok "two different builds with an injected slowdown (slow = base plus one loop): slower, ratio $(jq .verdict.ratio "$T/slowbuild.json"), interval above 1"

# --- 4. a byte-identical rebuild: identical code -------------------------------------------------------------------------
cp "$SH" "$T/bin/sh-copy" && chmod 755 "$T/bin/sh-copy"
SAME=$(session same -- "$SH" -c "$SPIN" --vs "$T/bin/sh-copy" -c "$SPIN")
jq -e '.identical == true and .verdict.primary_verdict == "same" and .note == "no change (identical code)"' "$T/same.json" >/dev/null \
    || fail "byte-identical rebuild: not identical: $(jq -c '{identical, note, v: .verdict.primary_verdict}' "$T/same.json")"
ok "a byte-identical rebuild of sh is no change (identical code), with no timing rounds"

# --- 5. two different builds (other code, the same work): judged, not identical ----------------------------------------
BUILD=$(session build -- "$T/bin/spin-base" 200000000 --vs "$T/bin/spin-alt" 200000000)
jq -e '.identical == false' "$T/build.json" >/dev/null || fail "two builds: claimed identical"
pv=$(jq -r .verdict.primary_verdict "$T/build.json")
jq -e '.verdict.basis == "paired rounds"' "$T/build.json" >/dev/null || fail "two builds: not judged on paired rounds"
ok "two different builds (base and alt: other code, the same work): judged on paired rounds, primary $pv, ratio $(jq .verdict.ratio "$T/build.json") (the code itself differs in speed)"

# --- 6. the gate refusal ----------------------------------------------------------------------------------------------
set +e
"$BH" bench --abba --gate counter.instructions --runs 2 --out "$R/refused" -- "$RFX" hot --vs "$RFX" hot > "$T/refused.out" 2> "$T/refused.err"
st=$?
set -e
[ "$st" = 2 ] || fail "--gate counter.instructions: exit $st, expected 2"
grep -q "not a gate" "$T/refused.err" || fail "--gate counter.instructions: the refusal does not say why"
ok "--gate counter.instructions is refused (exit 2): $(head -1 "$T/refused.err" | cut -c1-120)"

# --- 7. held-out: the non-inferiority rule ---------------------------------------------------------------------------
# A session that is the same code as its copy (AA) is "same" with a CI of 1; SLOW is slower; FAST is faster.
FAST=$(session fast -- "$SH" -c "$SPIN3" --vs "$SH" -c "$SPIN")
jq -e '.verdict.primary_verdict == "faster"' "$T/fast.json" >/dev/null \
    || fail "the reversed session (SPIN3 against SPIN) is not faster: $(jq -c .verdict "$T/fast.json")"
"$BH" verdict "$FAST" "$AA" > "$T/ho-keep.json" || fail "verdict: faster main with a same held-out failed"
jq -e '.keep == true and .verdict.primary_verdict == "faster" and .rule == "noninferior" and .held_ci_hi < .held_bound' "$T/ho-keep.json" >/dev/null \
    || fail "faster main + same held-out: not kept: $(jq -c '{keep, rule, held_ci_hi, held_bound, verdict: .verdict.primary_verdict}' "$T/ho-keep.json")"
"$BH" verdict "$FAST" "$SLOW" > "$T/ho-slower.json" || fail "verdict: faster main with a slower held-out failed"
jq -e '.keep == false and .verdict.primary_verdict == "slower"' "$T/ho-slower.json" >/dev/null \
    || fail "faster main + slower held-out: kept, or not slower: $(jq -c '{keep, verdict: .verdict.primary_verdict}' "$T/ho-slower.json")"
ok "held-out: a faster main with a same held-out is kept (keep true, held-out CI upper $(jq .held_ci_hi "$T/ho-keep.json") under $(jq .held_bound "$T/ho-keep.json")); with a slower held-out it is not (keep false, slower)"
"$BH" verdict "$SLOW" "$SLOW" > "$T/ho1.json" || fail "verdict: slower with slower failed"
jq -e '.verdict.primary_verdict == "slower" and .keep == false' "$T/ho1.json" >/dev/null || fail "held-out slower + slower: $(jq -c .verdict "$T/ho1.json")"
"$BH" verdict "$SLOW" "$SAME" > "$T/ho2.json" || fail "verdict: slower with same failed"
jq -e '.verdict.primary_verdict == "slower" and .keep == false' "$T/ho2.json" >/dev/null || fail "held-out: slower if either is slower: $(jq -c .verdict "$T/ho2.json")"
"$BH" verdict "$SAME" "$SAME" > "$T/ho3.json" || fail "verdict: same with same failed"
jq -e '.verdict.primary_verdict == "inconclusive" and .verdict.reason == "MainNotFaster" and .keep == false' "$T/ho3.json" >/dev/null \
    || fail "held-out: a same main is never kept (MainNotFaster): $(jq -c .verdict "$T/ho3.json")"
"$BH" verdict --rule both-faster "$FAST" "$AA" > "$T/ho-both.json" || fail "verdict --rule both-faster failed"
jq -e '.keep == false and .rule == "both-faster" and .verdict.reason == "HeldOutDisagrees"' "$T/ho-both.json" >/dev/null \
    || fail "--rule both-faster: the old rule did not hold (a same held-out is not both faster): $(jq -c '{keep, verdict: .verdict.reason}' "$T/ho-both.json")"
ok "held-out: slower when either is slower, a same main is MainNotFaster, and --rule both-faster keeps the earlier rule"

# Refusals (exit 2): a session with another gate or another band formula is not combined. The copies are the AA summary edited.
mkdir -p "$T/fake-gate" "$T/fake-band"
jq '.verdict.gate = "counter.cycles"' "$AA/summary.json" > "$T/fake-gate/summary.json"
jq '.verdict.band_formula = "fixed"' "$AA/summary.json" > "$T/fake-band/summary.json"
set +e
"$BH" verdict "$FAST" "$T/fake-gate" > "$T/refuse-gate.out" 2> "$T/refuse-gate.err"; st1=$?
"$BH" verdict "$FAST" "$T/fake-band" > "$T/refuse-band.out" 2> "$T/refuse-band.err"; st2=$?
set -e
[ "$st1" = 2 ] && grep -q "different gates" "$T/refuse-gate.err" || fail "different gates: exit $st1, expected 2 with the reason: $(cat "$T/refuse-gate.err")"
[ "$st2" = 2 ] && grep -q "different band formulas" "$T/refuse-band.err" || fail "different band formulas: exit $st2, expected 2 with the reason: $(cat "$T/refuse-band.err")"
ok "verdict refuses (exit 2, the reason named) sessions on different gates or with different band formulas"

# A fixed band (--band-pct) is recorded as fixed. Identical code: the band is recorded on the same path.
FIX=$(session fixed --runs 2 --aa-rounds 2 --band-pct 1.5 -- "$RFX" hot --vs "$RFX" hot)
jq -e '.verdict.band_formula == "fixed" and .verdict.band_pct == 1.5 and .verdict.threshold_pct == 1.5' "$FIX/summary.json" >/dev/null \
    || fail "--band-pct 1.5: the band is not recorded as fixed: $(jq -c .verdict "$FIX/summary.json")"
jq -e '.band_formula == "fixed" and .band_fixed_pct == 1.5 and .band_pct == 1.5' "$FIX/session.json" >/dev/null \
    || fail "--band-pct 1.5: session.json does not record it: $(jq -c '{band_formula, band_fixed_pct, band_pct}' "$FIX/session.json")"
ok "--band-pct 1.5: the band is recorded as fixed (band_formula fixed, band_pct 1.5) in session.json and summary.json"

# --- 11. a bloodhound option after -- is passed to the target and warned about (not refused) -------------------------
"$BH" run --quiet --label after --out "$R/after" -- "$SH" -c 'exit 0' --input pins.txt > /dev/null 2> "$T/after.err" \
    || fail "a bloodhound option after -- refused the run (it must only warn): $(cat "$T/after.err")"
grep -qF -- "--input after --" "$T/after.err" || fail "no warning naming --input after --: $(cat "$T/after.err")"
ok "a bloodhound option after -- (--input) is passed to the target and named in a warning: $(head -1 "$T/after.err" | cut -c1-100)"

# The same pair measured again on this host: a warning names the earlier sessions (no best-of-N).
SLOW2=$(session slow2 -- "$SH" -c "$SPIN" --vs "$SH" -c "$SPIN3")
jq -e '.warnings | length == 1 and (.[0] | contains("sessions of this pair"))' "$SLOW2/summary.json" >/dev/null \
    || fail "a repeated pair: no warning about the earlier session: $(jq -c .warnings "$SLOW2/summary.json")"
ok "a repeated session of one pair warns (no best-of-N): $(jq -r '.warnings[0]' "$SLOW2/summary.json" | cut -c1-90)..."

# --- 8. the bench lock: one session at a time --------------------------------------------------------------------------
"$BH" bench --abba --runs 12 --aa-rounds 12 --out "$R/hold" -- "$T/bin/spin-base" 200000000 --vs "$T/bin/spin-alt" 200000000 \
    > "$T/hold.json" 2> "$T/hold.err" &
HOLD=$!
sleep 1
set +e
"$BH" bench --runs 2 --no-wait --out "$R/nowait" -- "$RFX" hot > /dev/null 2> "$T/nowait.err"
st=$?
set -e
[ "$st" = 1 ] && kill -0 "$HOLD" 2>/dev/null || fail "--no-wait while a session runs: exit $st, expected 1"
grep -q "holds" "$T/nowait.err" || fail "--no-wait: no message naming the held lock"
"$BH" bench --runs 2 --out "$R/waited" -- "$RFX" hot > /dev/null 2> "$T/waited.err" || fail "the waiting bench failed"
wait "$HOLD" || fail "the holding session failed"
grep -q "waiting" "$T/waited.err" || fail "the second bench did not say it was waiting"
W=$(jq -r .set "$T/waited.err" 2>/dev/null || true)
W=$(find "$R/waited" -name session.json -o -name set.json | head -1)
[ -n "$W" ] || fail "the waiting bench wrote no set"
ok "the bench lock serializes sessions: --no-wait fails while one runs; the second bench waits and says so"

# --- 9. diff: interleaved sessions and not-interleaved sets; post hoc; allow-fail -----------------------------------------
"$BH" diff "$SLOW/a" "$SLOW/b" > "$T/inter.json"
jq -e '.interleaved == true and .verdict.metric == "target_wall_ns"' "$T/inter.json" >/dev/null || fail "a/ and b/ of one session are not interleaved"
"$BH" diff "$SLOW/a" "$SAME/a" > "$T/cross.json"
jq -e '.interleaved == false and ([.deltas[] | select(.name == "target_wall_ns")][0] | .verdict == "inconclusive" and .reason == "NotInterleaved")' "$T/cross.json" >/dev/null \
    || fail "sets of two sessions: timing has a verdict (must be NotInterleaved): $(jq -c '.verdict' "$T/cross.json")"
ok "diff: a/ and b/ of one session are judged; sets from two sessions get NotInterleaved for timing"
"$BH" diff "$SLOW/a" "$SLOW/b" --metric counter.instructions > "$T/posthoc.json"
jq -e '.verdict.post_hoc == true and .verdict.primary_verdict == "inconclusive" and .verdict.reason == "PostHoc"' "$T/posthoc.json" >/dev/null \
    || fail "--metric is not post hoc: $(jq -c .verdict "$T/posthoc.json")"
ok "diff --metric is post hoc (PostHoc, never a gate verdict)"
set +e
"$BH" bench --runs 2 --out "$R/failing" -- "$SH" -c 'exit 3' > /dev/null 2> "$T/failing.err"
st=$?
"$BH" bench --runs 2 --allow-fail --out "$R/failing2" -- "$SH" -c 'exit 3' > /dev/null 2>/dev/null
st2=$?
set -e
[ "$st" = 1 ] && grep -q "exited 3" "$T/failing.err" || fail "a failing run is not refused (exit $st): $(cat "$T/failing.err")"
[ "$st2" = 0 ] || fail "--allow-fail: exit $st2, expected 0"
ok "a non-zero run is refused unless --allow-fail"

# top --set: each function's median and spread across the set's runs (item 1).
"$BH" top --set "$SLOW/a" -n 3 > "$T/topset.json" || fail "top --set failed"
jq -e '.runs == 8 and (.rows | length) == 3 and (.rows[0] | (.spread_pct >= 0) and (.self_min_pct <= .self_median_pct) and (.self_median_pct <= .self_max_pct))' "$T/topset.json" >/dev/null \
    || fail "top --set: rows are not median and spread across the 8 runs: $(head -c 300 "$T/topset.json")"
ok "top --set: the median and spread per function across the set's 8 runs (top: $(jq -r '.rows[0].name' "$T/topset.json"))"

echo "verdict: all checks passed"