#!/usr/bin/env bash
# The programs with known answers (docs/profiler-spec.md section 8): builds fixtures/known and compares what
# bloodhound reports with what each program says about itself (scripts/known/check.py). Left out, because their
# limits (1 % of a lifetime or of running time, shares of runs under 10 ms) hold only on a quiet machine:
# crowd and shorts. Run them by hand: scripts/known/check.py crowd shorts. Skips where an ordinary user may not
# open kernel events.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "known: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi
if [ "$(cat /proc/sys/kernel/perf_event_paranoid)" -gt 2 ] && [ "$(id -u)" -ne 0 ]; then
    echo "known: SKIP: perf_event_paranoid > 2"
    exit 0
fi

mkdir -p out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
scripts/known/build >/dev/null
BLOODHOUND=$PWD/out/bin/bloodhound scripts/known/check.py \
    split tiny waits pingpong memory recurse deaths io nofp tree calls_more full_disk missing
