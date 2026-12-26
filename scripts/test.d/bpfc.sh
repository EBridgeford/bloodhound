#!/usr/bin/env bash
# Rebuilds the probe objects with bpfc and fails when the committed objects are stale:
# pkg/probes/objects/*.o and *.lst, and pkg/probe_objects/objects.blood (the embedded copy).
set -euo pipefail
cd "$(dirname "$0")/../.."

blood build bpfc.main --release -o out/bpfc

check=out/bpfc-check
rm -rf "$check"
mkdir -p "$check"
out/bpfc build pkg/probes --out "$check" --embed "$check/objects.blood"

stale=0
for p in syscalls sched uprobe; do
    for ext in o lst; do
        if ! cmp -s "$check/$p.$ext" "pkg/probes/objects/$p.$ext"; then
            echo "bpfc: pkg/probes/objects/$p.$ext is stale; rebuild with: out/bpfc build pkg/probes --out pkg/probes/objects --embed pkg/probe_objects/objects.blood" >&2
            stale=1
        fi
    done
done
if ! cmp -s "$check/objects.blood" pkg/probe_objects/objects.blood; then
    echo "bpfc: pkg/probe_objects/objects.blood is stale" >&2
    stale=1
fi
if [ "$stale" -ne 0 ]; then
    exit 1
fi
echo "bpfc: probe objects are current"
