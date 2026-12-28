#!/usr/bin/env bash
# pkg/runlog: its files against a decoder written from the format's description, and a writer killed -9 at
# 200 random moments. Run from the repo root inside the devshell (`just test-scripts`).
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "runlog: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

OUT=$PWD/out/runlog
rm -rf "$OUT"
mkdir -p "$OUT"
blood build bh_runlog_tool.main --release -o "$OUT/tool"
scripts/known/check_runlog.py "$OUT/tool"
scripts/known/check_runlog.py "$OUT/tool" --kill 200
