#!/usr/bin/env bash
# Self-observation (docs/self-observation.md): bloodhound observes bloodhound.
# Host (unprivileged, fast): the pinned observer builds and is reused; the perf tier nests (a pinned outer run around
# the working tree's bloodhound around rfx); exit codes pass through; the inner's counts are rfx's shares; the
# outer's threads and off-CPU include the inner's collector and replay threads; the target's overhead is measured.
# VM (root, eBPF tier, skipped without /dev/kvm like e2e.sh): nested eBPF, and two unrelated instances side by side.
# Outputs under out/selfobs/. Run in the devshell: just test-scripts.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
S=out/selfobs
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "selfobs: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
mkdir -p "$S"
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

# The working tree's bloodhound and the fixtures (the same builds the other gates use).
mkdir -p out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$S/build.log" 2>&1 || { cat "$S/build.log"; exit 1; }
scripts/build-fixtures > "$S/fixtures.log" 2>&1 || { cat "$S/fixtures.log"; exit 1; }
B="$ROOT_DIR/out/bin/bloodhound"
# The devshell runs with address randomization off, and bloodhound's symbolizer keys mappings by address alone, so
# two PIE programs of one tree (rfx, bfx) can be named from each other's image. The observed runs start through
# aslr.py, which turns randomization back on for them (docs/self-observation.md, "address collisions").
ASLR=(python3 -I "$ROOT_DIR/scripts/test.d/selfobs/aslr.py")

# The pinned observer: built once per commit, then reused (the second call must not rebuild).
P=$(scripts/pinned-bloodhound)
P2=$(scripts/pinned-bloodhound)
mtime() { stat -c %Y "$1"; }
if [[ "$P" == "$P2" && -x "$P" && "$(mtime "$P")" == "$(mtime "$P2")" ]]; then
    ok "pinned: $(basename "$(dirname "$P")") built and reused"
else
    bad "pinned: second call did not reuse $P"
fi

# Host: exit codes through the nesting, then the nested run and the timing medians.
H="$S/host"
rm -rf "$H"
mkdir -p "$H"
rc=0; "${ASLR[@]}" $P run --out "$H/exit-ok" --quiet -- "$B" run --out "$H/exit-ok-in" --quiet -- out/fixtures/rfx noop > /dev/null 2>&1 || rc=$?
ec_ok=$rc
rc=0; "${ASLR[@]}" $P run --out "$H/exit-fail" --quiet -- "$B" run --out "$H/exit-fail-in" --quiet -- out/fixtures/rfx nosuch > /dev/null 2>&1 || rc=$?
ec_fail=$rc
echo "{\"ok\": $ec_ok, \"fail\": $ec_fail}" > "$H/exit.json"

"${ASLR[@]}" $B run --out "$H/alone" --quiet -- out/fixtures/rfx hot 300 > /dev/null 2> "$H/alone.err"
"${ASLR[@]}" $P run --out "$H/outer" --quiet -- "$B" run --out "$H/inner" --quiet -- out/fixtures/rfx hot 300 > /dev/null 2> "$H/outer.err"

# Children (perf tier): a shell pipeline (rfx, then bfx exec'd by sh) and a compiler-like driver (clang, cc1 and ld.lld
# in libLLVM): the samples follow the children, and their modules are symbolized.
mkdir -p "$S/child"
{ for i in $(seq 1 1000); do echo "int f$i(int x) { int s = 0; for (int k = 0; k < x; k++) s += k * $i; return s; }"; done; echo "int main(void) { return f1(3) & 1; }"; } > "$S/child/gen.c"
"${ASLR[@]}" $B run --out "$H/sh" --quiet -- sh -c 'out/fixtures/rfx hot 100; out/fixtures/bfx small-writes 2000' > /dev/null 2>&1
"${ASLR[@]}" $B run --out "$H/clang" --quiet -- sh -c "clang -O1 -c $S/child/gen.c -o $S/child/gen.o && clang -fuse-ld=lld $S/child/gen.o -o $S/child/gen" > /dev/null 2>&1

# Target phase (BLOODHOUND_TIMING): rfx under the inner alone and under the outer too, 3 runs each, median.
med() { sort -n | awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }'; }
tgt() { sed -n 's/.*target \([0-9]*\) ms.*/\1/p' | tail -1; }
for i in 1 2 3; do
    BLOODHOUND_TIMING=1 "${ASLR[@]}" $B run --out "$H/t-alone-$i" --quiet -- out/fixtures/rfx hot 300 2>&1 > /dev/null | tgt >> "$H/alone.ms"
    BLOODHOUND_TIMING=1 "${ASLR[@]}" $P run --out "$H/t-outer-$i" --quiet -- "$B" run --out "$H/t-inner-$i" --quiet -- out/fixtures/rfx hot 300 2>&1 > /dev/null | tgt >> "$H/nested.ms"
done
printf '{"alone": %s, "nested": %s}\n' "$(med < "$H/alone.ms")" "$(med < "$H/nested.ms")" > "$H/timing.json"

if uv run --quiet --script scripts/test.d/selfobs/check.py host "$H"; then :; else bad "host checks (see the FAIL lines above)"; fi

# VM: the eBPF tier nested, and two unrelated instances (scripts/test.d/selfobs/job.sh, checked by check.py vm).
if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "selfobs: /dev/kvm is not usable here; skipping the VM part (the eBPF checks need the KVM test VM)"
else
    scripts/vm-run --timeout 900 -- bash "$ROOT_DIR/scripts/test.d/selfobs/job.sh" "$P" "$ROOT_DIR/$S/vm" > "$S/vm.log" 2>&1 || true
    grep -E '^(strace|case) ' "$S/vm.log" || true
    if ! uv run --quiet --script scripts/test.d/selfobs/check.py vm "$S/vm"; then
        bad "VM checks (see the FAIL lines above)"
    fi
fi
[[ $fails -eq 0 ]] && echo "selfobs: all checks passed" || { echo "selfobs: FAILED" >&2; exit 1; }
