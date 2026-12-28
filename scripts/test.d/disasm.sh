#!/usr/bin/env bash
# pkg/disasm against llvm-objdump: every function of bfx, of bloodhound's own release build and of a Rust
# fixture, mnemonic by mnemonic, through bh_disasm_tool. Fails on a mnemonic that differs or an instruction
# boundary llvm does not have. Instructions the decoder has no text for are counted and reported.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "disasm: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

T=out/disasm
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
blood build bh_disasm_tool.main --release -o "$T/tool" >/dev/null

rc=0
for bin in out/fixtures/bfx out/bin/bloodhound out/fixtures/rfx; do
    name=$(basename "$bin")
    "$T/tool" "$bin" > "$T/$name.ours"
    llvm-objdump -d -M intel --no-show-raw-insn --section=.text "$bin" > "$T/$name.llvm"
    printf 'disasm: %s: ' "$name"
    python3 -I scripts/test.d/disasm_oracle.py "$T/$name.llvm" "$T/$name.ours" || rc=1
done
exit "$rc"
