#!/usr/bin/env bash
# Runs as root in the KVM test VM, from the worktree (scripts/test.d/selfobs.sh starts it with scripts/vm-run).
# Args: PINNED_BLOODHOUND OUT_DIR. Three cases, each with eBPF on at every level:
#   nested:   pinned bloodhound run (outer) -> working-tree bloodhound run (inner) -> rfx small-writes 5000
#   pair:     two unrelated bloodhound runs side by side: rfx small-writes 3000 and rfx small-writes 7000
# strace -f -c of each rfx command runs alone first (the reference counts). The checks are in check.py.
cd "$(dirname "$0")/../../.."
PIN=$1
V=$2
B=out/bin/bloodhound
mkdir -p "$V"
rm -rf "$V/outer" "$V/inner" "$V/a" "$V/b"
strace -f -c -o "$V/rfx5000.strace" out/fixtures/rfx small-writes 5000 > /dev/null 2>&1
echo "strace rfx 5000 exit $?"
strace -f -c -o "$V/rfx3000.strace" out/fixtures/rfx small-writes 3000 > /dev/null 2>&1
echo "strace rfx 3000 exit $?"
strace -f -c -o "$V/rfx7000.strace" out/fixtures/rfx small-writes 7000 > /dev/null 2>&1
echo "strace rfx 7000 exit $?"
"$PIN" run --out "$V/outer" --quiet -- "$B" run --out "$V/inner" --quiet -- out/fixtures/rfx small-writes 5000 > "$V/nested.target" 2>&1
echo "case nested: exit $?"
"$B" run --out "$V/a" --quiet -- out/fixtures/rfx small-writes 3000 > "$V/a.target" 2>&1 &
pa=$!
"$B" run --out "$V/b" --quiet -- out/fixtures/rfx small-writes 7000 > "$V/b.target" 2>&1 &
pb=$!
wait "$pa"; ea=$?
wait "$pb"; eb=$?
echo "case pair: exit $ea $eb"
