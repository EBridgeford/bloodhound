#!/usr/bin/env bash
# stackhash: stable stack identity (stacks.hash, stacks.path_hash; bh_model.StackTrie.hashes) and the stack diff (bh_analyze.
# diff_stacks). Builds rfx legacy twice, the second with an unrelated edit (in its own directory), and runs rfx hot: once under
# setarch -R (no ASLR), once without, and once from the edited build. Checks that the two runs of one build give equal hashes
# for their top stacks, that diff pairs them on hash, that the rebuild pairs its top stacks by path_hash, and that pyarrow reads
# both columns. Artefacts go under out/stackhash/. Run in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd -P)
S="$ROOT/out/stackhash"
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "stackhash: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
rm -rf "$S"
mkdir -p "$S/bin" "$S/runs"
B="$S/bin/bloodhound"
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

# 1. The CLI (its own output, so it does not disturb out/bin).
blood build bloodhound.main --release --symbols -o "$B"

# 2. rfx legacy, twice: rfx-a as it is, rfx-b with an unused function added (the same edit identity.sh makes).
RUST_LEGACY="-Zunstable-options -Csymbol-mangling-version=legacy -Cforce-frame-pointers=yes"
rfx_copy() {
    mkdir -p "$S/$1"
    cp -r fixtures/rust/Cargo.toml fixtures/rust/Cargo.lock fixtures/rust/src fixtures/rust/.cargo "$S/$1/"
}
rfx_edit() {
    # The same two edits as identity.sh: an error path's string (it changes the binary; the dead function alone does not, as
    # rustc drops it) and an unused function (it changes the source only).
    sed -i 's#/nonexistent/bh-fixtures/#/nonexistent/bh-fixtures-probe/#' "$S/$1/src/main.rs"
    printf '\n// Stackhash probe: unused by every scenario.\n#[inline(never)]\nfn stackhash_unused() -> &'"'"'static str { "stackhash-probe" }\n' >> "$S/$1/src/main.rs"
    grep -q 'bh-fixtures-probe' "$S/$1/src/main.rs" && grep -q 'stackhash_unused' "$S/$1/src/main.rs" || { echo "stackhash: the rfx edit did not apply" >&2; exit 1; }
}
rfx_build() {
    (cd "$S/$1" && RUSTFLAGS="$2" forge build --release > "$S/$1.build.log" 2>&1) || { cat "$S/$1.build.log" >&2; exit 1; }
}
rfx_copy rfx-a; rfx_build rfx-a "$RUST_LEGACY"
rfx_copy rfx-b; rfx_edit rfx-b; rfx_build rfx-b "$RUST_LEGACY"
RFX_A="$S/rfx-a/target/release/rfx"
RFX_B="$S/rfx-b/target/release/rfx"
[[ -x "$RFX_A" && -x "$RFX_B" ]] || { echo "stackhash: rfx did not build" >&2; exit 1; }
cmp -s "$RFX_A" "$RFX_B" && { echo "stackhash: rfx-b is byte-identical to rfx-a: the edit did not take" >&2; exit 1; }

# 3. Runs. a1 is under setarch -R (ASLR off for it and the target it execs); a2 is the same build with ASLR on; b1 is the rebuild.
if ! p=$(setarch -R cat /proc/self/personality 2>/dev/null) || (( (0x${p} & 0x0040000) == 0 )); then
    echo "stackhash: setarch -R does not turn ASLR off here (personality: ${p:-none})" >&2
    exit 1
fi
run_under() {  # name, then the command that runs bloodhound (setarch -R or not), then the program and its arguments
    local name=$1; shift
    mkdir -p "$S/runs/$name"
    if ! "$@" > "$S/runs/$name.log" 2>&1; then bad "run $name: bloodhound run failed (see $S/runs/$name.log)"; fi
}
run_dir() { echo "$S/runs/$1/$(cat "$S/runs/$1/last" 2>/dev/null || true)"; }
run_under a1 setarch -R "$B" run --out "$S/runs/a1" --quiet -- "$RFX_A" hot
run_under a2 "$B" run --out "$S/runs/a2" --quiet -- "$RFX_A" hot
run_under b1 "$B" run --out "$S/runs/b1" --quiet -- "$RFX_B" hot
A1=$(run_dir a1); A2=$(run_dir a2); B1=$(run_dir b1)

# 4. Stacks: the top stacks of a1 and a2 carry the same hash and leaf, and the rebuild's share the path_hash; pyarrow reads
# both columns (scripts/test.d/stackhash_check.py, run with uv).
if [[ -d "$A1" && -d "$A2" && -d "$B1" ]]; then
    if uv run --quiet --script "$ROOT/scripts/test.d/stackhash_check.py" "$A1" "$A2" "$B1" > "$S/check.txt" 2>&1; then
        cat "$S/check.txt"; ok "stacks: hashes and path_hashes match across runs (see above)"
    else
        cat "$S/check.txt" >&2; bad "stacks: the hash or path_hash checks failed (see above)"
    fi
else
    bad "a run directory is missing"
fi

# 5. Diff. Two runs of one build pair on hash; the rebuild pairs on path_hash, with its top stack paired.
"$B" diff "$A1" "$A2" > "$S/diff-same-build.json" || bad "diff of the same build failed"
"$B" diff "$A1" "$B1" > "$S/diff-rebuild.json" || bad "diff of the rebuild failed"
if [[ -s "$S/diff-same-build.json" ]] && jq -e '.stacks.method == "hash" and .stacks.note == "" and .stacks.paired >= 3' "$S/diff-same-build.json" > /dev/null; then
    ok "diff: two runs of one build pair their stacks on hash ($(jq -r '.stacks.paired' "$S/diff-same-build.json") paired, $(jq -r '.stacks.added' "$S/diff-same-build.json") added, $(jq -r '.stacks.removed' "$S/diff-same-build.json") removed)"
else
    bad "diff: same build does not pair on hash: $(jq -c '.stacks | del(.stacks)' "$S/diff-same-build.json" 2>/dev/null || echo unreadable)"
fi
if [[ -s "$S/diff-rebuild.json" ]] && jq -e '.stacks.method == "path_hash" and .stacks.note == "" and .stacks.paired >= 3 and ([.stacks.stacks[] | select(.base_pct > 0)] | max_by(.base_pct) | .status) == "paired"' "$S/diff-rebuild.json" > /dev/null; then
    ok "diff: the rebuild pairs its top stacks by path_hash ($(jq -r '.stacks.paired' "$S/diff-rebuild.json") paired)"
else
    bad "diff: the rebuild does not pair its top stack by path_hash: $(jq -c '.stacks | del(.stacks)' "$S/diff-rebuild.json" 2>/dev/null || echo unreadable)"
fi

if [[ $fails -eq 0 ]]; then
    echo "stackhash: all checks passed (artefacts in out/stackhash/)"
else
    echo "stackhash: FAILED" >&2
    exit 1
fi
