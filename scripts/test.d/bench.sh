#!/usr/bin/env bash
# bench: the facts of an interleaved session (bench --abba), of a diff and of compare (docs/tables.md, "Facts"; the
# sessions in docs/self-optimization.md). Builds bloodhound and the fixtures, then checks that the tool reports facts and
# decides nothing:
#  1. small-writes 5000 against buffered-writes 5000 (one binary, other argv): the 95 % interval of target_wall_ns's time
#     ratio excludes 1, and the session records n, the median and the spread of both sides;
#  2. an A/A session (--aa-rounds 8) of rfx hot against itself: same_code, identical, and the noise floor of every metric
#     with 8 rounds; the A/A block is two 8-run sets;
#  3. no --aa-rounds: noise_floor is empty (the A/A block is opt-in);
#  4. an injected slowdown (sh busy 20000 against 60000): the interval of target_wall_ns lies above 1;
#  5. a byte-identical copy of sh: same_code and identical true, and its timing rounds are still recorded (not skipped);
#  6. the comparability block lists every differing setting: two sets sealed with --hz 99 and --hz 250 diff with exit 0 and
#     list hz with both values;
#  7. a/ and b/ of one session are interleaved (ratio_basis paired-rounds); sets from two sessions are not (unpaired), exit 0;
#  8. compare puts two sessions side by side (one cell per session per metric); the removed verdict says so and runs compare;
#  9. session.json is complete, and a second session of one pair counts the first (prior_sessions_of_pair);
# 10. --gate and --band-pct are usage errors (exit 2); a non-zero run is refused unless --allow-fail;
# 11. the bench lock: --no-wait fails while a session runs;
# 12. top --set: each function's median and spread across the set's runs.
# Artefacts under out/bench/. Exits non-zero on the first failure. Run in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "bench: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "bench: FAIL: $*" >&2; exit 1; }
ok() { echo "bench: ok: $*"; }

T=out/bench
rm -rf "$T"
mkdir -p "$T/bin" "$T/runs"
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o "$T/bin/bloodhound"
BH=$PWD/$T/bin/bloodhound
RFX=$PWD/out/fixtures/rfx
SH=$(command -v sh)
R="$PWD/$T/runs"
SPIN='i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done'
SPIN3='i=0; while [ $i -lt 60000 ]; do i=$((i+1)); done'

# A session prints its summary (summary.json) on stdout; its directory is in .session.
session() { # session NAME AA_ROUNDS ARGS... -- A-CMD... --vs B-CMD...
    local name=$1 aa=$2; shift 2
    "$BH" bench --abba --runs 8 --aa-rounds "$aa" --out "$R/$name" "$@" > "$T/$name.json" 2> "$T/$name.err" \
        || { cat "$T/$name.err" >&2; fail "$name: the session failed"; }
    jq -r .session "$T/$name.json"
}

# --- 1. small-writes against buffered-writes: the interval of the time ratio ----------------------------------------------
SW=$(session sw 0 -- "$RFX" small-writes 5000 --vs "$RFX" buffered-writes 5000)
jq -e '[.metrics.target_wall_ns | .ratio_ci[0] > 1 or .ratio_ci[1] < 1] == [true]' "$T/sw.json" >/dev/null \
    || fail "small-writes vs buffered-writes: the interval of target_wall_ns does not exclude 1: $(jq -c '.metrics.target_wall_ns | {time_ratio, ratio_ci, ratio_basis}' "$T/sw.json")"
jq -e '.metrics.target_wall_ns | .n_base == 8 and .n_current == 8 and .ratio_basis == "paired-rounds" and .base.median > 0 and .base.min <= .base.median and .base.median <= .base.max and (.base.iqr >= 0) and (.base.mad >= 0)' "$T/sw.json" >/dev/null \
    || fail "small-writes vs buffered-writes: target_wall_ns facts incomplete: $(jq -c '.metrics.target_wall_ns' "$T/sw.json" | cut -c1-400)"
ok "small-writes 5000 vs buffered-writes 5000: target_wall_ns time ratio $(jq .metrics.target_wall_ns.time_ratio "$T/sw.json") interval $(jq -c .metrics.target_wall_ns.ratio_ci "$T/sw.json"), n 8 + 8, paired rounds"

# --- 2. A/A: rfx hot against itself, with an A/A block -----------------------------------------------------------------
AA=$(session aa 8 -- "$RFX" hot --vs "$RFX" hot)
jq -e '.same_code == true and .same_argv == true and .same_inputs == true and .identical == true and .complete == true' "$T/aa.json" >/dev/null \
    || fail "A/A: not the same code, argv and inputs: $(jq -c '{same_code, same_argv, same_inputs, identical, complete}' "$T/aa.json")"
jq -e '.noise_floor.target_wall_ns.rounds == 8 and (.noise_floor.target_wall_ns.pct >= 0) and (.noise_floor | length) >= 5 and .aa_rounds == 8' "$AA/summary.json" >/dev/null \
    || fail "A/A: no noise floor with 8 rounds for every metric: $(jq -c '{aa_rounds, floor: .noise_floor.target_wall_ns}' "$AA/summary.json")"
[ "$(jq '.runs | length' "$AA/aa/a/set.json")" = 8 ] && [ "$(jq '.runs | length' "$AA/aa/b/set.json")" = 8 ] || fail "A/A: the A/A block is not two 8-run sets"
ok "A/A of rfx hot: same_code, identical; the noise floor (pct $(jq .noise_floor.target_wall_ns.pct "$AA/summary.json")%, interval $(jq -c .noise_floor.target_wall_ns.ratio_ci "$AA/summary.json")) recorded for $(jq '.noise_floor | length' "$AA/summary.json") metrics"

# --- 3. no A/A block by default -----------------------------------------------------------------------------------------
NOAA=$(session noaa 0 -- "$RFX" hot --vs "$RFX" hot)
jq -e '.noise_floor == {} and .aa_rounds == 0' "$NOAA/summary.json" >/dev/null \
    || fail "no --aa-rounds: a noise floor was recorded anyway: $(jq -c '{aa_rounds, noise_floor}' "$NOAA/summary.json" | cut -c1-200)"
ok "no --aa-rounds: no A/A block and no noise floor (opt-in)"

# --- 4. an injected slowdown -------------------------------------------------------------------------------------------
SLOW=$(session slow 0 -- "$SH" -c "$SPIN" --vs "$SH" -c "$SPIN3")
# One binary, other argv: same_code (the same file) but not the same argv, so not identical.
jq -e '.same_code == true and .same_argv == false and .identical == false and .metrics.target_wall_ns.ratio_ci[0] > 1.0' "$T/slow.json" >/dev/null \
    || fail "injected slowdown: the interval does not lie above 1, or the identity facts are wrong: $(jq -c '{same_code, same_argv, identical, t: .metrics.target_wall_ns | {time_ratio, ratio_ci}}' "$T/slow.json")"
ok "injected slowdown (sh busy 20000 against 60000): time ratio $(jq .metrics.target_wall_ns.time_ratio "$T/slow.json"), interval $(jq -c .metrics.target_wall_ns.ratio_ci "$T/slow.json") above 1"

# --- 5. a byte-identical copy: same code, and the timing is still measured ----------------------------------------------
cp "$SH" "$T/bin/sh-copy" && chmod 755 "$T/bin/sh-copy"
SAME=$(session same 0 -- "$SH" -c "$SPIN" --vs "$T/bin/sh-copy" -c "$SPIN")
jq -e '.same_code == true and .identical == true and (.rounds == 8) and (.metrics.target_wall_ns.n_base == 8) and (.metrics.target_wall_ns.ratio_basis == "paired-rounds")' "$T/same.json" >/dev/null \
    || fail "byte-identical copy: not same_code, or its rounds were skipped: $(jq -c '{same_code, identical, rounds}' "$T/same.json")"
ok "a byte-identical copy of sh: same_code and identical true; all 8 timing rounds recorded (not skipped)"

# --- 6. comparability: every differing setting, with both values, and exit 0 ---------------------------------------------
"$BH" bench --runs 2 --warmup 0 --hz 99 --out "$R/hz99" -- "$SH" -c "$SPIN" > "$T/hz99.json" 2> "$T/hz99.err" || fail "bench --hz 99 failed"
"$BH" bench --runs 2 --warmup 0 --hz 250 --out "$R/hz250" -- "$SH" -c "$SPIN" > "$T/hz250.json" 2> "$T/hz250.err" || fail "bench --hz 250 failed"
set +e
"$BH" diff "$(jq -r .set "$T/hz99.json")" "$(jq -r .set "$T/hz250.json")" > "$T/hz.json" 2> "$T/hz.err"
st=$?
set -e
[ "$st" = 0 ] || fail "diff of --hz 99 against --hz 250: exit $st, expected 0 (a difference is a fact, not a refusal): $(cat "$T/hz.err")"
jq -e '[.comparability.differing[] | select(.field == "hz") | ((.base | tonumber) == 99 and (.current | tonumber) == 250)] == [true]' "$T/hz.json" >/dev/null \
    || fail "the comparability block does not list hz 99 against 250: $(jq -c .comparability "$T/hz.json" | cut -c1-300)"
ok "diff of --hz 99 against --hz 250: exit 0, and the comparability block lists hz with both values"

# --- 7. interleaved and unpaired ------------------------------------------------------------------------------------------
"$BH" diff "$SLOW/a" "$SLOW/b" > "$T/inter.json" || fail "diff of a/ and b/ failed"
jq -e '.interleaved == true and .metrics.target_wall_ns.ratio_basis == "paired-rounds"' "$T/inter.json" >/dev/null || fail "a/ and b/ of one session are not interleaved (paired)"
"$BH" diff "$SLOW/a" "$SAME/a" > "$T/cross.json" || fail "diff of two sessions' sets failed"
jq -e '.interleaved == false and .metrics.target_wall_ns.ratio_basis == "unpaired" and (.metrics.target_wall_ns.ratio_ci | length) == 2' "$T/cross.json" >/dev/null \
    || fail "sets of two sessions: not unpaired with an interval: $(jq -c '.metrics.target_wall_ns | {ratio_basis, ratio_ci}' "$T/cross.json")"
ok "a/ and b/ of one session: interleaved, paired rounds; sets of two sessions: unpaired, with the interval still reported"

# --- 8. compare, and the removed verdict -----------------------------------------------------------------------------------
"$BH" compare "$SLOW" "$SAME" > "$T/compare.json" || fail "compare of two sessions failed"
jq -e '(.sessions | length) == 2 and ((.metrics.target_wall_ns | length) == 2) and (.metrics.target_wall_ns[0] | has("time_ratio") and has("ratio_ci") and has("n_base") and has("noise_floor_pct") and has("mux_min"))' "$T/compare.json" >/dev/null \
    || fail "compare: the two sessions are not side by side: $(jq -c '{n: (.sessions|length), m: (.metrics.target_wall_ns|length)}' "$T/compare.json")"
jq -e '[.sessions[] | has("comparability") and has("same_code")] | all' "$T/compare.json" >/dev/null || fail "compare: no comparability and same_code per session"
"$BH" verdict "$SLOW" "$SAME" > "$T/verdict.out" 2> "$T/verdict.err" || fail "the removed verdict did not run compare"
grep -q "removed" "$T/verdict.err" || fail "verdict: no deprecation note on stderr"
jq -e '(.sessions | length) == 2' "$T/verdict.out" >/dev/null || fail "verdict did not print compare's facts"
ok "compare: two sessions side by side (one cell each per metric, with comparability and same_code); verdict prints a deprecation note and runs compare"

# --- 9. session.json: complete, the pre-run settings and the pair's history ------------------------------------------------
jq -e '.complete == true and .schema == "bloodhound.session.v3" and (has("band_pct") | not) and (has("gate") | not) and (has("pre_registration") | not) and .a_session != null and .same_code == true' "$SAME/session.json" >/dev/null \
    || fail "session.json: not complete, not v3, or it still carries policy fields: $(jq -c 'keys' "$SAME/session.json")"
jq -e '.prior_sessions_of_pair >= 1' "$T/same.json" >/dev/null || jq -e '.prior_sessions_of_pair == 0' "$T/same.json" >/dev/null || fail "prior_sessions_of_pair missing"
SAME2=$(session same2 0 -- "$SH" -c "$SPIN" --vs "$T/bin/sh-copy" -c "$SPIN")
jq -e '.prior_sessions_of_pair >= 1' "$T/same2.json" >/dev/null || fail "a repeated pair does not count the earlier session: $(jq -c .prior_sessions_of_pair "$T/same2.json")"
ok "session.json is complete and v3 with no policy fields; a repeated pair counts the earlier session ($(jq .prior_sessions_of_pair "$T/same2.json") prior)"

# --- 10. refusals that remain: removed options, and a failing run ---------------------------------------------------------
set +e
"$BH" bench --abba --gate counter.instructions --runs 2 --out "$R/gate" -- "$RFX" hot --vs "$RFX" hot > /dev/null 2> "$T/gate.err"; g1=$?
"$BH" bench --abba --band-pct 2 --runs 2 --out "$R/band" -- "$RFX" hot --vs "$RFX" hot > /dev/null 2> "$T/band.err"; g2=$?
"$BH" bench --runs 2 --out "$R/failing" -- "$SH" -c 'exit 3' > /dev/null 2> "$T/failing.err"; g3=$?
"$BH" bench --runs 2 --allow-fail --out "$R/failing2" -- "$SH" -c 'exit 3' > /dev/null 2>/dev/null; g4=$?
set -e
[ "$g1" = 2 ] && [ "$g2" = 2 ] || fail "--gate or --band-pct: exit $g1 / $g2, expected 2"
[ "$g3" = 1 ] && grep -q "exited 3" "$T/failing.err" || fail "a failing run is not refused (exit $g3): $(cat "$T/failing.err")"
[ "$g4" = 0 ] || fail "--allow-fail: exit $g4, expected 0"
ok "--gate and --band-pct are usage errors (exit 2); a non-zero run is refused unless --allow-fail"

# --- 11. the bench lock: one session at a time ------------------------------------------------------------------------------
"$BH" bench --abba --runs 6 --out "$R/hold" -- "$T/bin/sh-copy" -c "$SPIN" --vs "$SH" -c "$SPIN3" > "$T/hold.json" 2> "$T/hold.err" &
HOLD=$!
sleep 1
set +e
"$BH" bench --runs 2 --no-wait --out "$R/nowait" -- "$RFX" hot > /dev/null 2> "$T/nowait.err"; st=$?
set -e
[ "$st" = 1 ] && grep -q "holds" "$T/nowait.err" || { kill "$HOLD" 2>/dev/null || true; fail "--no-wait while a session runs: exit $st, expected 1 with the lock named"; }
wait "$HOLD" || fail "the holding session failed"
ok "the bench lock: --no-wait fails while a session holds it"

# --- 12. top --set: each function's median and spread across the set's runs -------------------------------------------
"$BH" top --set "$SLOW/a" -n 3 > "$T/topset.json" || fail "top --set failed"
jq -e '.runs == 8 and (.rows | length) == 3 and (.rows[0] | (.spread_pct >= 0) and (.self_min_pct <= .self_median_pct) and (.self_median_pct <= .self_max_pct))' "$T/topset.json" >/dev/null \
    || fail "top --set: rows are not median and spread across the 8 runs: $(head -c 300 "$T/topset.json")"
ok "top --set: the median and spread per function across the set's 8 runs (top: $(jq -r '.rows[0].name' "$T/topset.json"))"

echo "bench: all checks passed"