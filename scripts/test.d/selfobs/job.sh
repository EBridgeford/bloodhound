#!/usr/bin/env bash
# Runs as root in the KVM test VM, from the worktree (scripts/test.d/selfobs.sh starts it with scripts/vm-run).
# Args: PINNED_BLOODHOUND OUT_DIR. Three cases, each with eBPF on at every level:
#   nested:   pinned bloodhound run (outer) -> working-tree bloodhound run (inner) -> rfx small-writes 5000
#   pair:     two unrelated bloodhound runs side by side: rfx small-writes 3000 and rfx small-writes 7000
#   children: a compiler-like driver (sh -> clang -> cc1 and ld.lld) under eBPF, against strace -f -c of the same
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

# children: the generated C unit and the compile+link a driver does (clang shells out to cc1 and ld.lld).
C="$V/children"
rm -rf "$C"
mkdir -p "$C"
{ for i in $(seq 1 2000); do echo "int f$i(int x) { int s = 0; for (int k = 0; k < x; k++) s += k * $i; return s; }"; done; echo "int main(void) { return f1(3) & 1; }"; } > "$C/gen.c"
CMD="clang -O1 -c $C/gen.c -o $C/gen.o && clang -fuse-ld=lld $C/gen.o -o $C/gen"
strace -f -c -o "$V/children.strace" sh -c "$CMD" > /dev/null 2>&1
echo "strace children exit $?"
"$B" run --out "$V/children-run" --quiet -- sh -c "$CMD" > "$V/children.target" 2>&1
echo "case children: exit $?"
