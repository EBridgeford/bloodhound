#!/usr/bin/env bash
# bh_perf checks: build the benchmark in release, run it (decode throughput, and the overhead of a session on
# a CPU-bound child at 999 Hz, median of 5 runs), and check that the numbers came out and the overhead is sane.
# The live tests run under `blood test`; this script covers what only a release binary can show.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "perf: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

mkdir -p out
blood build bh_perf.main --release --symbols -o out/perf-bench
out/perf-bench 2> out/perf-bench.log
cat out/perf-bench.log

grep -q '^decode: ' out/perf-bench.log || { echo "perf: no decode throughput line"; exit 1; }
pct=$(sed -n 's/.* \([-0-9.eE+]*\) %$/\1/p' out/perf-bench.log)
if [ -z "$pct" ]; then
    echo "perf: no overhead line"
    exit 1
fi
if ! awk -v p="$pct" 'BEGIN { exit !(p < 10) }'; then
    echo "perf: session overhead $pct % is not under 10 %"
    exit 1
fi
echo "perf: ok (session overhead $pct %)"
