#!/usr/bin/env bash
# Drill-down checks on the host (perf tier, unprivileged): explain, hot-path, hist, top's function_id and stack_id,
# and the windows (--from-ms/--to-ms), against the runs' own tables (pyarrow, through uv). Then the latency of every
# drill-down command on a 10 s run (rfx mixed, ten times in a shell), each reported and required to be under 1 s.
# Runs rfx hot and bfx hot under bloodhound. Exits non-zero on the first failure; artefacts are under out/drill.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "drill: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "drill: FAIL: $*" >&2; exit 1; }

T=out/drill
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=out/bin/bloodhound

# run_one NAME ARGS...: observe a command under bloodhound (its own --out root); prints its run directory.
run_one() {
    local name=$1; shift
    local root="$T/$name-runs"
    "$BH" run --quiet --out "$root" -- "$@" > /dev/null 2>&1 || true
    [ -f "$root/last" ] || fail "$name: no runs/last"
    echo "$root/$(cat "$root/last")"
}

cat > "$T/hist_check.py" <<'PY'
# /// script
# dependencies = ["pyarrow"]
# ///
# Checks hist's JSON against the spans table of its run: count, total, min and max exact, and each quantile between
# the exact quantiles 2 rank points either side (the KLL sketch's error at k = 200 is well inside that).
import json, math, sys
import pyarrow.ipc as ipc

run, kind, name, hist_path = sys.argv[1:5]
spans = ipc.open_file(f"{run}/tables/spans.arrow").read_all()
rows = zip(spans["kind"].to_pylist(), spans["name"].to_pylist(), spans["dur_ns"].to_pylist())
durs = sorted(d for k, n, d in rows if k == kind and n == name)
h = json.load(open(hist_path))
bad = []

def check(cond, msg):
    if not cond:
        bad.append(msg)

def exact(q):
    return durs[min(len(durs) - 1, max(0, math.ceil(q * len(durs)) - 1))]

check(durs, f"no {kind} spans named {name}")
if durs:
    check(h["count"] == len(durs), f"count {h['count']} != {len(durs)}")
    check(h["total_ns"] == sum(durs), f"total {h['total_ns']} != {sum(durs)}")
    check(h["min_ns"] == durs[0] and h["max_ns"] == durs[-1], f"min/max {h['min_ns']}/{h['max_ns']} != {durs[0]}/{durs[-1]}")
    for key, q in (("p50_ns", 0.5), ("p90_ns", 0.9), ("p99_ns", 0.99), ("p999_ns", 0.999)):
        lo, hi = exact(max(0.0, q - 0.02)), exact(min(1.0, q + 0.02))
        check(lo <= h[key] <= hi, f"{key} {h[key]} outside the exact range [{lo}, {hi}]")
if bad:
    print("drill: FAIL hist " + "; ".join(bad))
    sys.exit(1)
print(f"drill: ok hist {kind} {name}: count {h['count']}, total {h['total_ns']} ns, p50 {h['p50_ns']:.0f} ns, p99 {h['p99_ns']:.0f} ns, source {h['source']}")
PY

HOT=$(run_one rfx-hot out/fixtures/rfx hot)
BFX=$(run_one bfx-hot out/fixtures/bfx hot)

# explain: the top stack of rfx hot ends in hot_spin at src/main.rs; the node's counts are shares of the on-CPU total.
TOP=$("$BH" top "$HOT" -n 1 | jq -r '.rows[0].stack_id')
"$BH" explain "$HOT" "$TOP" | jq -e '.frames[-1].function == "rfx::hot_spin"
    and (.frames[-1].user_file | endswith("src/main.rs")) and .self_count > 0 and .total_pct >= .self_pct' > /dev/null \
    || fail "explain of the top stack of rfx hot does not end in rfx::hot_spin at src/main.rs"
echo "drill: ok explain $TOP: $("$BH" explain "$HOT" "$TOP" | jq -c '{function: .frames[-1].function, at: "\(.user_file):\(.user_line)", self_pct, total_pct}')"

# top rows carry function_id and stack_id; explain of a function row's stack_id ends in that function.
"$BH" top "$HOT" -n 10 | jq -e '.rows | length > 0 and all(has("function_id") and has("stack_id"))' > /dev/null \
    || fail "top rows lack function_id or stack_id"
while read -r name stack; do
    leaf=$("$BH" explain "$HOT" "$stack" | jq -r '.frames[-1].function')
    [ "$leaf" = "$name" ] || fail "top row $name: stack $stack explains as $leaf"
done < <("$BH" top "$HOT" -n 10 | jq -r '.rows[] | select(.stack_id != 0) | "\(.name) \(.stack_id)"')
echo "drill: ok top rows: function_id and stack_id on every row; each stack explains as its function"

# hot-path, default 80 %: the time splits at rfx::hot (hot_spin is 70 % of it), so the path ends there and the fan-out
# lists the three functions below it: hot_spin 70 %, hot_path_parent (and warm_spin under it) 20 %, cold_spin 10 %.
"$BH" hot-path "$HOT" > "$T/hot-path.json"
jq -e '.path[-1].function == "rfx::hot" and .fanout[0].function == "rfx::hot_spin"
    and (.fanout[0].pct_of_parent > 60 and .fanout[0].pct_of_parent < 80)
    and any(.fanout[]; .function == "rfx::hot_path_parent" and .pct_of_parent > 15 and .pct_of_parent < 25)' \
    "$T/hot-path.json" > /dev/null || fail "hot-path on rfx hot (default 80 %): $(jq -c '{stop: .path[-1].function, fanout: [.fanout[] | {function, pct_of_parent}]}' "$T/hot-path.json")"
echo "drill: ok hot-path rfx hot: stops at rfx::hot, fan-out hot_spin $(jq -r '.fanout[0].pct_of_parent | floor' "$T/hot-path.json") %"
# With --min-pct 60 the walk goes through rfx::hot to rfx::hot_spin.
"$BH" hot-path "$HOT" --min-pct 60 | jq -e '.path[-1].function == "rfx::hot_spin" and any(.path[]; .function == "rfx::hot")' > /dev/null \
    || fail "hot-path rfx hot --min-pct 60 does not reach rfx::hot_spin"
echo "drill: ok hot-path rfx hot --min-pct 60 reaches rfx::hot_spin"

# bfx hot: the same walk on the Blood fixture.
"$BH" hot-path "$BFX" --min-pct 50 | jq -e '.path | length > 0' > /dev/null || fail "hot-path on bfx hot has no path"
echo "drill: ok hot-path bfx hot --min-pct 50: $("$BH" hot-path "$BFX" --min-pct 50 | jq -c '[.path[].function] | .[-3:]')"

# hist: the target phase of the host run against the spans table (exact count, total, min, max; quantiles in range).
"$BH" hist "$HOT" target --kind phase > "$T/hist-target.json" || fail "hist target"
uv run --quiet "$T/hist_check.py" "$HOT" phase target "$T/hist-target.json" || fail "hist target phase"
"$BH" hist "$HOT" setup > "$T/hist-setup.json" || fail "hist setup (kinds searched in order)"
jq -e '.kind == "phase" and .count == 1' "$T/hist-setup.json" > /dev/null || fail "hist setup did not find the phase"

# Windows: the whole run as a window gives the whole run's rows; a window of the first 15 ms holds some of them.
"$BH" top "$HOT" -n 5 > "$T/top-whole.json"
"$BH" top "$HOT" -n 5 --from-ms 0 --to-ms 100000000 > "$T/top-window.json"
cmp -s "$T/top-whole.json" "$T/top-window.json" || fail "top over the whole run as a window differs from the whole run"
whole=$(jq '.total_count' "$T/hot-path.json")
first=$("$BH" hot-path "$HOT" --from-ms 0 --to-ms 15 | jq '.total_count')
[ "$first" -gt 0 ] && [ "$first" -lt "$whole" ] || fail "a 15 ms window holds $first samples of $whole"
echo "drill: ok windows: whole-run window equals the whole run; the first 15 ms hold $first of $whole on-CPU samples"

# Latency: every drill-down command on a 10 s run (rfx mixed, ten times under sh).
BIG=$(run_one big sh -c 'for i in 1 2 3 4 5 6 7 8 9 10; do out/fixtures/rfx mixed; done')
wall=$(jq -r '.run.wall_ms' "$BIG/summary.json")
echo "drill: 10 s run: $BIG (wall $wall ms)"
timed() {
    local label=$1; shift
    local s e
    s=$(date +%s%N)
    "$@" > "$T/timed.out" || fail "$label exited non-zero"
    e=$(date +%s%N)
    local ms=$(( (e - s) / 1000000 ))
    echo "drill: latency $label: $ms ms"
    [ "$ms" -lt 1000 ] || fail "$label took $ms ms (the bound is 1 s)"
}
timed "top" "$BH" top "$BIG" -n 10
timed "top --by total" "$BH" top "$BIG" --by total -n 10
timed "top --kind off_cpu" "$BH" top "$BIG" --kind off_cpu -n 10
timed "top --from-ms 0 --to-ms 2000" "$BH" top "$BIG" --from-ms 0 --to-ms 2000 -n 10
BIGTOP=$("$BH" top "$BIG" -n 1 | jq -r '.rows[0].stack_id')
timed "explain" "$BH" explain "$BIG" "$BIGTOP"
timed "hot-path" "$BH" hot-path "$BIG"
timed "hot-path --from-ms 1000 --to-ms 3000" "$BH" hot-path "$BIG" --from-ms 1000 --to-ms 3000
timed "hist phase target" "$BH" hist "$BIG" target --kind phase
timed "hist phase target (windowed)" "$BH" hist "$BIG" target --kind phase --from-ms 0 --to-ms 5000
timed "report" "$BH" report "$BIG"

echo "drill: all checks passed"
