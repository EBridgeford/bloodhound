#!/usr/bin/env bash
# bloodhound off-CPU checks (perf tier, unprivileged, on this host): preempted and blocked time are separate, the
# split reaches top --off and the summary's off-CPU rows, and per-thread voluntary and involuntary switches are
# present. The perf tier cannot name the blocking call: its switch-outs carry no user stack unprivileged (see
# docs/tables.md "samples"), so a blocked span with no stack is counted in the headline and not in the rows. The eBPF
# tier's checks (prev_state kinds, the blocking syscall) run in the VM, scripts/test.d/e2e/check.py.
# Exits non-zero on the first failure; artefacts are under out/offcpu.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "offcpu: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "offcpu: FAIL: $*" >&2; exit 1; }
ok() { echo "offcpu: ok: $*"; }

T=out/offcpu
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound
RFX=$PWD/out/fixtures/rfx

"$BH" run --quiet --out "$T/hot" -- "$RFX" hot 300 >/dev/null || fail "rfx hot: run failed"
"$BH" run --quiet --out "$T/sleepy" -- "$RFX" sleepy 3 50 >/dev/null || fail "rfx sleepy: run failed"
"$BH" run --quiet --out "$T/bash" -- bash -c 'sleep 0.3' >/dev/null || fail "bash sleep: run failed"
hot=$T/hot/$(cat "$T/hot/last")
sleepy=$T/sleepy/$(cat "$T/sleepy/last")
bash_run=$T/bash/$(cat "$T/bash/last")

# 1. A CPU-bound target's off-CPU time is preempted (runnable), not blocked: the blocked rows hold under 5 % of it.
off_hot=$(jq -r '.headline.off_cpu_ms' "$hot/summary.json")
"$BH" top "$hot" --kind off_cpu --off preempted -n 400 > "$T/hot-preempted.json"
"$BH" top "$hot" --kind off_cpu --off blocked -n 400 > "$T/hot-blocked.json"
pre_rows=$(jq '[.rows[].value] | add // 0' "$T/hot-preempted.json")
blk_rows=$(jq '[.rows[].value] | add // 0' "$T/hot-blocked.json")
awk -v p="$pre_rows" -v b="$blk_rows" -v o="$off_hot" 'BEGIN { exit !(p > 0 && b <= 0.05 * o) }' \
    || fail "rfx hot: preempted $pre_rows ms, blocked $blk_rows ms of $off_hot ms off-CPU (want preempted > 0 and blocked <= 5 %)"
ok "rfx hot: preempted $pre_rows ms, blocked $blk_rows ms of $off_hot ms"

# 2. rfx sleepy 3 50 blocks for at least 150 ms (headline), and the rows carry the split.
off_sleepy=$(jq -r '.headline.off_cpu_ms' "$sleepy/summary.json")
awk -v o="$off_sleepy" 'BEGIN { exit !(o >= 150) }' || fail "rfx sleepy: off-CPU $off_sleepy ms, want >= 150"
ok "rfx sleepy: off-CPU $off_sleepy ms"

# 3. Every off-CPU row names its split and its leaf's module and offset; value is the sum of the split.
"$BH" top "$bash_run" --kind off_cpu -n 20 > "$T/bash-off.json"
jq -e 'all(.rows[]?; (.preempted_ms + .blocked_ms - .value | fabs) < 0.001)' "$T/bash-off.json" >/dev/null \
    || fail "bash sleep: a row's value is not preempted_ms + blocked_ms"
jq -e '(.off_cpu | all(.module != null and (.offset|type) == "number" and .blocking_syscall == "unknown"))' \
    "$bash_run/summary.json" >/dev/null || fail "bash sleep: summary off-CPU rows lack module, offset or blocking_syscall"
bash_blocked=$(jq -r '.headline.off_cpu_ms' "$bash_run/summary.json")
awk -v o="$bash_blocked" 'BEGIN { exit !(o >= 250) }' || fail "bash sleep 0.3: off-CPU $bash_blocked ms, want >= 250"
ok "bash sleep 0.3: off-CPU $bash_blocked ms, rows carry the split, module, offset and blocking_syscall"

# 4. Per-thread switches: the threads table has voluntary and involuntary counts, and the sleeping thread has
# at least as many voluntary switches as sleeps (sleepy 3 50 switches out three times, and the sleep wakes it).
uv run --with pyarrow python3 - "$sleepy" <<'PY' || fail "per-thread switch columns missing or wrong"
import sys, pyarrow.ipc as ipc
run = sys.argv[1]
th = ipc.open_file(run + "/tables/threads.arrow").read_all().to_pydict()
for col in ("switches_voluntary", "switches_involuntary"):
    if col not in th: raise SystemExit("threads.arrow has no " + col)
rows = [(c, v, i) for c, v, i in zip(th["comm"], th["switches_voluntary"], th["switches_involuntary"]) if c == "rfx"]
if not rows or rows[0][1] < 3: raise SystemExit("rfx thread: voluntary switches %r, want >= 3" % rows)
print("threads ok:", rows[0])
PY
ok "per-thread switches: voluntary and involuntary present in threads.arrow"

echo "offcpu: all checks passed"
