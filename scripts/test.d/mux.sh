#!/usr/bin/env bash
# bh_perf counter multiplexing checks (docs/tables.md "counters"). A plain run of rfx hot 300 must:
#   - carry counter.NAME.mux in (0,1] and counter.NAME.raw for every counter it reports;
#   - keep cycles and instructions as one group: equal mux ratios, both at >= 0.99 (the pair is pinned, so it holds the
#     PMU whenever it fits);
#   - set counters_multiplexed in metrics.json and headline.counters_multiplexed (true when a hardware counter ran for
#     less than 0.95 of its enabled time), with headline.counter_mux_min the lowest hardware mux ratio;
#   - write time_enabled_ns and time_running_ns to the counters table: 0 < running <= enabled on every perf row, 0 on
#     rss_kb, and the same times for cycles and instructions at each tick (one group);
#   - show an A/A instruction ratio within 1 +/- 0.01 (bench --abba, N=20, the same binary on both sides).
# Artefacts are under out/mux-test/. Exits non-zero on the first failure. Run from the repo root in the devshell
# (just test-scripts does).
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "mux: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "mux: FAIL: $*" >&2; exit 1; }
ok() { echo "mux: ok: $*"; }

T=out/mux-test
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound
RFX=$PWD/out/fixtures/rfx

"$BH" run --out "$T/run" --quiet -- "$RFX" hot 300 >/dev/null 2>"$T/run.err" \
    || fail "run exited non-zero (see $T/run.err)"
D="$T/run/$(cat "$T/run/last")"
M="$D/metrics.json"
S="$D/summary.json"

# 1. every counter has a mux ratio in (0,1] and a raw count.
bad=$(jq -r '
  . as $m
  | (keys[] | select(test("^counter\\.[a-z0-9_]+$"))) as $n
  | ($n + ".mux") as $mk
  | ($n + ".raw") as $rk
  | if ($m[$mk] == null) then "missing \($mk)"
    elif ($m[$mk] <= 0 or $m[$mk] > 1) then "out of (0,1]: \($mk) = \($m[$mk])"
    elif ($m[$rk] == null) then "missing \($rk)"
    else empty end' "$M")
[ -z "$bad" ] || fail "counter mux fields: $bad"
n=$(jq '[keys[] | select(test("^counter\\.[a-z0-9_]+\\.mux$"))] | length' "$M")
[ "$n" -ge 10 ] || fail "only $n counter mux fields (expected the perf counters)"
ok "$n counter mux ratios in (0,1], each with a raw count"

# 2. cycles and instructions are one group, and the pinned pair holds the PMU.
pc=$(jq -r '."counter.cycles.mux"' "$M")
pi=$(jq -r '."counter.instructions.mux"' "$M")
[ "$pc" = "$pi" ] || fail "cycles and instructions are not one group: mux $pc and $pi"
awk -v p="$pi" 'BEGIN { exit !(p >= 0.99) }' || fail "the pinned cycles+instructions pair is multiplexed ($pi)"
ok "cycles and instructions share one group, mux $pi"

# 3. the run-level flag: true exactly when a hardware counter is below 0.95; headline.counter_mux_min is the lowest.
want=$(jq -r '
  ["task_clock_ns","context_switches","cpu_migrations","page_faults","minor_faults","major_faults","alignment_faults"] as $sw
  | [to_entries[] | select(.key | test("^counter\\.[a-z0-9_]+\\.mux$"))
      | select((.key | sub("^counter\\."; "") | sub("\\.mux$"; "")) as $nm | ($sw | index($nm)) == null) | .value] as $hw
  | if ($hw | length) == 0 then "true_none" elif ($hw | min) < 0.95 then "true" else "false" end' "$M")
[ "$want" != "true_none" ] || fail "no hardware counter mux ratio in metrics.json"
flag_m=$(jq -r '.counters_multiplexed == 1' "$M")
flag_h=$(jq -r '.headline.counters_multiplexed' "$S")
[ "$flag_m" = "$want" ] || fail "metrics.json counters_multiplexed is $flag_m, the hardware mux ratios say $want"
[ "$flag_h" = "$want" ] || fail "headline.counters_multiplexed is $flag_h, the hardware mux ratios say $want"
hmin=$(jq -r '.headline.counter_mux_min' "$S")
wmin=$(jq -r '
  ["task_clock_ns","context_switches","cpu_migrations","page_faults","minor_faults","major_faults","alignment_faults"] as $sw
  | [to_entries[] | select(.key | test("^counter\\.[a-z0-9_]+\\.mux$"))
      | select((.key | sub("^counter\\."; "") | sub("\\.mux$"; "")) as $nm | ($sw | index($nm)) == null) | .value] | min' "$M")
awk -v a="$hmin" -v b="$wmin" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.0006) }' \
    || fail "headline.counter_mux_min $hmin is not the lowest hardware mux ratio $wmin"
ok "counters_multiplexed = $want (headline and metrics agree), counter_mux_min $hmin"

# 4. the counters table: the times of every perf row, and one group at each tick.
cat > "$T/check_counters.py" <<'PY'
# /// script
# dependencies = ["pyarrow"]
# ///
import sys
import pyarrow.ipc as ipc

run = sys.argv[1]
t = ipc.open_file(f"{run}/tables/counters.arrow").read_all()
for col in ("ts_ns", "name", "value", "time_enabled_ns", "time_running_ns"):
    if col not in t.column_names:
        sys.exit(f"mux: counters table has no {col} column")
names = t.column("name").to_pylist()
ts = t.column("ts_ns").to_pylist()
en = t.column("time_enabled_ns").to_pylist()
rn = t.column("time_running_ns").to_pylist()
bad = []
pair = {}
for nm, at, e, r in zip(names, ts, en, rn):
    if nm == "rss_kb":
        if e != 0 or r != 0:
            bad.append(f"rss_kb row at {at} has times {e} {r}")
        continue
    if not (e > 0 and 0 < r <= e):
        bad.append(f"{nm} at {at}: enabled {e}, running {r}")
    if nm in ("cycles", "instructions"):
        pair.setdefault(at, {})[nm] = (e, r)
split = [at for at, p in pair.items() if len(p) == 2 and p["cycles"] != p["instructions"]]
if bad:
    sys.exit("mux: counters table: " + "; ".join(bad[:5]))
if split:
    sys.exit(f"mux: cycles and instructions have different times at {len(split)} ticks")
pairs = sum(1 for p in pair.values() if len(p) == 2)
if pairs == 0:
    sys.exit("mux: no cycles/instructions rows in the counters table")
print(f"mux: ok: counters table: {len(names)} rows with times, {pairs} ticks with cycles and instructions in one group")
PY
uv run "$T/check_counters.py" "$D" || fail "the counters table check failed"

# 5. A/A: the same binary on both sides of bench --abba, N=20, on the fixture. The instruction ratio must be 1 +/- 0.01.
"$BH" bench --abba --runs 20 --warmup 1 --out "$T/aa" --label mux-aa -- "$RFX" hot 300 --vs "$RFX" hot 300 \
    > "$T/aa.json" 2> "$T/aa.err" || fail "bench --abba exited non-zero (see $T/aa.err)"
# The session's verdict is on target_wall_ns; counter.instructions is a secondary (descriptive) row.
read -r ratio verdict < <(jq -r '.secondary[] | select(.name == "counter.instructions") | "\(.ratio) \(.verdict)"' "$T/aa.json")
awk -v r="$ratio" 'BEGIN { d = r - 1; if (d < 0) d = -d; exit !(d <= 0.01) }' \
    || fail "A/A counter.instructions ratio $ratio is outside 1 +/- 0.01 ($verdict)"
case "$verdict" in
    better|worse) fail "A/A verdict is $verdict with ratio $ratio" ;;
esac
ok "A/A counter.instructions ratio $ratio ($verdict), N=20"
echo "mux: ok: all checks passed"
