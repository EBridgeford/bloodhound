#!/usr/bin/env bash
# Proof for pkg/unwind (bh_unwind) on real perf samples. out/unwind-tool (pkg/unwind_tool) samples a program
# with REGS_USER and a 16 KB STACK_USER snapshot, unwinds each sample with the CFI unwinder and with a
# frame-pointer walk, and compares both with the kernel's callchain. Run from the repo root in the devshell:
#   nix develop -c bash scripts/test.d/unwind.sh
# Artefacts go under out/unwind/. Needs perf_event access (perf_event_paranoid) to sample.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "unwind: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi

BLOOD_NO_VERDICT_CACHE=1 blood test pkg/unwind
blood build bh_unwind_tool.main --release --symbols -o out/unwind-tool

if [[ ! -x out/fixtures/rfx || ! -x out/fixtures/bfx ]]; then
    scripts/build-fixtures
fi
if [[ ! -x out/fixtures/rfx-nofp ]]; then
    # The same rfx crate without frame pointers, in its own target directory.
    (cd fixtures/rust && RUSTFLAGS="-C force-frame-pointers=no" forge build --release --target-dir "$ROOT/out/rfx-nofp-target")
    install -m 0755 out/rfx-nofp-target/release/rfx out/fixtures/rfx-nofp
fi

mkdir -p out/unwind
rm -f out/unwind/*.txt
out/unwind-tool -- out/fixtures/rfx hot > out/unwind/rfx-fp.txt 2>&1
out/unwind-tool -- out/fixtures/rfx-nofp hot > out/unwind/rfx-nofp.txt 2>&1
out/unwind-tool -- out/fixtures/bfx hot > out/unwind/bfx.txt 2>&1
out/unwind-tool -- out/fixtures/rfx small-writes 300000 > out/unwind/rfx-writes.txt 2>&1

report() { grep '^report ' "$1" | tail -1 | sed 's/^report //'; }
status=0
fp=$(report out/unwind/rfx-fp.txt)
nofp=$(report out/unwind/rfx-nofp.txt)
echo "rfx (frame pointers): $(echo "$fp" | jq -c '{samples, exact_pct, frames_by_cfi, frames_by_fp}')"
echo "rfx (no frame pointers): $(echo "$nofp" | jq -c '{samples, unwound_frames, frames_by_cfi, frames_by_fp, fp_only_exact_frames}')"

# 1. On the frame-pointer build the CFI unwinder matches the kernel callchain on at least 99% of frames.
if ! echo "$fp" | jq -e '.samples > 0 and .exact_pct >= 99' > /dev/null; then
    echo "unwind: rfx CFI frames match the callchain on $(echo "$fp" | jq .exact_pct)%, below 99%" >&2
    status=1
fi

# 2. Without frame pointers, CFI recovers more frames than the frame-pointer walk, which stops early.
if ! echo "$nofp" | jq -e '.samples > 0 and .frames_by_cfi > 0 and (.unwound_frames / .samples) > (.fp_only_exact_frames / .samples)' > /dev/null; then
    echo "unwind: no-frame-pointer rfx: CFI does not reach deeper than the frame-pointer walk" >&2
    status=1
fi

# 3. The deepest no-frame-pointer sample symbolizes through main to _start.
deep=$(awk '/^sample /{ if ($3 + 0 > m) { m = $3 + 0; s = $2 } } END { print s }' out/unwind/rfx-nofp.txt)
addrs=$(awk -v s="$deep" '$1 == "sample" && $2 == s && $5 ~ /rfx-nofp$/ { printf "0x%x\n", $6 }' out/unwind/rfx-nofp.txt)
names=$(printf '%s\n' "$addrs" | llvm-symbolizer -e out/fixtures/rfx-nofp -f -C | grep -v '^$' | awk 'NR % 2 == 1')
echo "deepest no-frame-pointer sample ($deep) symbolized:"; echo "$names" | sed 's/^/  /'
for want in main _start; do
    if ! echo "$names" | grep -qx "$want"; then
        echo "unwind: symbolized stack of sample $deep does not reach $want" >&2
        status=1
    fi
done

for f in out/unwind/*.txt; do
    echo "$f: $(report "$f" | jq -c '{samples, exact_pct, frames_by_cfi, frames_by_fp}' 2>/dev/null || echo no report)"
done
exit $status
