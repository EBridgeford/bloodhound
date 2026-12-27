#!/usr/bin/env bash
# bloodhound disasm checks (docs/tables.md, "### disasm"; pkg/disasm). On bfx's hot_spin: the JSON invariants (the bytes
# sum to the symbol's size, the counts add up, the samples add to the symbol's samples, every branch target is named),
# the --text view, and the usage errors. Then the mnemonic oracle (llvm-objdump -d -M intel over each function's range)
# on bfx.hot_spin, on the top functions of bloodhound's own run, and on the top functions of a release build of bfx
# under bloodhound (the compiler's code generation, profiled). The gate fails on a decoded mnemonic that disagrees with
# llvm, or on an address one side lists and the other does not. It reports the agreement rate with its base, and the
# instructions with no text here (unknown: VEX map 3, EVEX), which are facts, not failures. Artefacts go under out/disasm/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "disasm: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "disasm: FAIL: $*" >&2; exit 1; }
ok() { echo "disasm: ok: $*"; }

T=out/disasm
rm -rf "$T"
mkdir -p "$T/runs" out/bin out/fixtures
blood build bfx.main --release --symbols -o out/fixtures/bfx >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
BH=$PWD/out/bin/bloodhound
BFX=$PWD/out/fixtures/bfx
ORACLE=scripts/test.d/disasm_oracle.py

# One oracle pass over the top N functions of RUN (the module of each function is the one its JSON names).
# Writes $OUT/*.json (disasm), $OUT/*.oracle.json and $OUT/summary.json; fails on a real disagreement or a desync.
verify_top() {
    local run=$1 out=$2 n=$3
    rm -rf "$out"; mkdir -p "$out"
    "$BH" top "$run" --kind function -n "$n" | jq -r '.rows[].name' > "$out/names.txt"
    local i=0 refused=0 name f lo hi mod
    while IFS= read -r name; do
        case "$name" in "[unknown]"|"") continue ;; esac
        i=$((i + 1)); f=$out/$i
        if ! "$BH" disasm "$run" "$name" > "$f.json" 2> "$f.err"; then
            refused=$((refused + 1)); printf '%s\t%s\n' "$name" "$(head -c 200 "$f.err")" >> "$out/refused.txt"
            rm -f "$f.json"; continue
        fi
        lo=$(jq -r .addr "$f.json"); hi=$(jq -r .end "$f.json"); mod=$(jq -r .module "$f.json")
        llvm-objdump -d -M intel --no-show-raw-insn --start-address="$lo" --stop-address="$hi" "$mod" > "$f.objdump" 2>/dev/null \
            || fail "llvm-objdump on $mod ($name)"
        python3 -I "$ORACLE" "$f.objdump" "$f.json" > "$f.oracle.json" || fail "the oracle on $name"
    done < "$out/names.txt"
    local decoded=$((i - refused))
    [ "$decoded" -gt 0 ] || fail "no function of $run decoded"
    jq -s '{
        functions: length,
        matched_addresses: (map(.matched_addresses) | add),
        mnemonic_agree: (map(.mnemonic_agree) | add),
        agreement_pct: (if (map(.matched_addresses) | add) > 0 then 100.0 * (map(.mnemonic_agree) | add) / (map(.matched_addresses) | add) else 0 end),
        agreement_base: "addresses both disassemblers list (matched_addresses)",
        our_instructions: (map(.our_instructions) | add),
        llvm_instructions: (map(.llvm_instructions) | add),
        only_ours: (map(.only_ours | length) | add),
        only_llvm: (map(.only_llvm | length) | add),
        decoded_disagreements: ([.[] | .disagreements[] | select(.ours != "(unknown)")] | length),
        unknown_no_text: ([.[] | .disagreements[] | select(.ours == "(unknown)")] | length)
    }' "$out"/*.oracle.json > "$out/summary.json"
    jq -e '.only_ours == 0 and .only_llvm == 0 and .decoded_disagreements == 0' "$out/summary.json" >/dev/null \
        || fail "$(basename "$out"): the oracle disagrees: $(head -c 800 "$out/summary.json")"
    jq -c . "$out/summary.json"
    echo "refused (no sized symbol in the module, or no frames): $refused"
}

# 1. bfx's hot_spin under the perf tier, then its JSON invariants and the --text view.
"$BH" run --out "$T/runs" --quiet -- "$BFX" hot >/dev/null 2>&1 \
    || "$BH" run --out "$T/runs" --quiet --cpu-clock -- "$BFX" hot >/dev/null
RUN=$T/runs/$(cat "$T/runs/last")
"$BH" disasm "$RUN" bfx.hot_spin > "$T/hot.json" || fail "disasm bfx.hot_spin"
jq -e '
  .instructions == (.insns | length)
  and .decoded + .unknown + .bad == .instructions
  and ([.insns[].bytes | split(" ") | length] | add) == .size
  and .insns[0].addr == .addr
  and (.insns[-1].addr + (.insns[-1].bytes | split(" ") | length)) == .end
  and ([.insns[].samples] | add) == .samples
  and .samples > 0
  and (.insns | all(.target_kind == "branch" or .target_kind == "rip" or .target_kind == ""))
  and (.insns | map(select(.flow == "jcc" or .flow == "jmp")) | all(.target_in_symbol))
  and (.insns | map(select(.mnemonic == "jne")) | length) == 1
  and (.insns | map(select(.line > 0)) | length) > 0
  and (.skid | test("skid"))
' "$T/hot.json" >/dev/null || fail "the JSON invariants of bfx.hot_spin: $(head -c 400 "$T/hot.json")"
ok "bfx.hot_spin: $(jq -c '{instructions, decoded, samples, size}' "$T/hot.json"); the bytes sum to the size, the samples to the symbol's"
"$BH" disasm "$RUN" bfx.hot_spin --text > "$T/hot.txt" || fail "disasm --text"
grep -q "jne" "$T/hot.txt" || fail "the text view has no jne: $(head -c 300 "$T/hot.txt")"
ok "text view: $(grep -c '' "$T/hot.txt") lines; $(grep 'instructions:' "$T/hot.txt" | head -1)"

# 2. The usage errors: a missing FUNCTION exits 2; an unknown function exits 1.
set +e
"$BH" disasm "$RUN" >/dev/null 2>&1; s1=$?
"$BH" disasm "$RUN" no.such.fn >/dev/null 2>"$T/err.txt"; s2=$?
set -e
[ "$s1" -eq 2 ] || fail "a missing FUNCTION exits $s1, not 2"
[ "$s2" -eq 1 ] || fail "an unknown function exits $s2, not 1"
grep -q "no frames of no.such.fn" "$T/err.txt" || fail "the unknown-function message: $(cat "$T/err.txt")"
ok "usage: a missing FUNCTION exits 2, an unknown function exits 1"

# 3. The oracle on bfx.hot_spin (llvm-objdump over its range).
"$BH" lines "$RUN" bfx.hot_spin -n 0 >/dev/null
llvm-objdump -d -M intel --no-show-raw-insn --start-address="$(jq -r .addr "$T/hot.json")" \
    --stop-address="$(jq -r .end "$T/hot.json")" "$BFX" > "$T/hot.objdump"
python3 -I "$ORACLE" "$T/hot.objdump" "$T/hot.json" > "$T/hot.oracle.json"
jq -e '(.only_ours | length) == 0 and (.only_llvm | length) == 0 and .mnemonic_agree == .matched_addresses and .matched_addresses == .our_instructions' \
    "$T/hot.oracle.json" >/dev/null || fail "the oracle on bfx.hot_spin: $(head -c 600 "$T/hot.oracle.json")"
ok "oracle on bfx.hot_spin: $(jq -c '{matched_addresses, mnemonic_agree}' "$T/hot.oracle.json") (base: matched addresses)"

# 4. bloodhound's own functions: sample the CLI on a loop of its own queries, then compare its top 40 functions.
"$BH" run --hz 4999 --out "$T/runs" --quiet -- sh -c \
    'i=0; while [ $i -lt 40 ]; do out/bin/bloodhound binary out/bin/bloodhound >/dev/null; out/bin/bloodhound size out/bin/bloodhound --by symbol -n 50 >/dev/null; i=$((i+1)); done' \
    >/dev/null 2>"$T/self.err" || true
SELF=$T/runs/$(cat "$T/runs/last")
echo "disasm: bloodhound's own functions ($SELF):"
verify_top "$SELF" "$T/self" 40

# 5. The compiler's code generation: a release build of bfx under bloodhound (the compiler is the child).
BLOOD_NO_VERDICT_CACHE=1 "$BH" run --hz 4999 --out "$T/runs" --quiet -- \
    blood build bfx.main --release --symbols -o "$T/bfx-build" >/dev/null 2>"$T/compile.err" || true
COMP=$T/runs/$(cat "$T/runs/last")
echo "disasm: the compiler, profiled ($COMP):"
verify_top "$COMP" "$T/compiler" 40

echo "disasm: all checks passed"
