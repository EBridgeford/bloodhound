#!/usr/bin/env bash
# identity: the cross-build function key (the functions table's key, bh_demangle.function_key) and `bloodhound diff`'s
# pairing on it. Builds the rfx fixture as legacy and as v0 Rust, each twice (the second copy with an unrelated
# edit, in its own target directory), and bfx three times (the second with an unrelated edit, the third with an
# edit to warm_spin's body). Runs each under `bloodhound run` (hot scenario) and checks that diff pairs the hot
# functions across the builds with no key collision and no note, and that legacy pairs with v0.
# Artefacts go under out/identity/. Run in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd -P)
I="$ROOT/out/identity"
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "identity: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
rm -rf "$I"
mkdir -p "$I/runs"
B="$I/bin/bloodhound"
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

# 1. The CLI (its own output, so it does not disturb out/bin).
mkdir -p "$I/bin"
blood build bloodhound.main --release --symbols -o "$B"

# 2. rfx, legacy and v0. The second of each pair gets two unrelated edits: an error path's string (enoent's
#    path, which the scenarios run) and an unused function (dead code: it adds no symbol, but it changes the source).
#    Legacy names need -Zunstable-options on this toolchain; its default mangling is v0.
RUST_LEGACY="-Zunstable-options -Csymbol-mangling-version=legacy -Cforce-frame-pointers=yes"
RUST_V0="-Csymbol-mangling-version=v0 -Cforce-frame-pointers=yes"
rfx_copy() {
    mkdir -p "$I/$1"
    cp -r fixtures/rust/Cargo.toml fixtures/rust/Cargo.lock fixtures/rust/src fixtures/rust/.cargo "$I/$1/"
}
rfx_edit() {
    sed -i 's#/nonexistent/bh-fixtures/#/nonexistent/bh-fixtures-probe/#' "$I/$1/src/main.rs"
    printf '\n// Identity probe: unused by every scenario.\n#[inline(never)]\nfn identity_unused() -> &'"'"'static str { "identity-probe" }\n' >> "$I/$1/src/main.rs"
    grep -q 'bh-fixtures-probe' "$I/$1/src/main.rs" || { echo "identity: the rfx edit did not apply" >&2; exit 1; }
}
rfx_build() {
    (cd "$I/$1" && RUSTFLAGS="$2" forge build --release > "$I/$1.build.log" 2>&1) || { cat "$I/$1.build.log" >&2; exit 1; }
}
rfx_copy rfx-a;   rfx_build rfx-a "$RUST_LEGACY"
rfx_copy rfx-b;   rfx_edit rfx-b;   rfx_build rfx-b "$RUST_LEGACY"
rfx_copy rfx-v0;  rfx_build rfx-v0 "$RUST_V0"
rfx_copy rfx-v0b; rfx_edit rfx-v0b; rfx_build rfx-v0b "$RUST_V0"
RFX_A="$I/rfx-a/target/release/rfx"; RFX_B="$I/rfx-b/target/release/rfx"
RFX_V0="$I/rfx-v0/target/release/rfx"; RFX_V0B="$I/rfx-v0b/target/release/rfx"

# The mangling each build really has (the flags are the proof, not the names).
count_syms() { nm "$1" | awk '{print $3}' | grep -cE "$2" || true; }
[[ $(count_syms "$RFX_A" '^_ZN3rfx') -gt 0 ]] && ok "rfx-a is legacy Rust (_ZN3rfx symbols)" || bad "rfx-a has no legacy _ZN3rfx symbols"
[[ $(count_syms "$RFX_V0" '^_RNv') -gt 0 && $(count_syms "$RFX_V0" '^_ZN3rfx') -eq 0 ]] && ok "rfx-v0 is v0 Rust (_RNv symbols, no legacy ones)" || bad "rfx-v0 is not pure v0"

# The legacy hash of each unchanged hot function, across the unrelated edit. Either outcome is recorded; the key does not
# depend on it.
RFX_HASH_RE='^_ZN3rfx(8hot_spin|9warm_spin|9cold_spin|15hot_path_parent)17h'
legacy_hashes() { nm "$1" | awk '{print $3}' | grep -E "$RFX_HASH_RE" | sort || true; }
legacy_hashes "$RFX_A" > "$I/legacy-hashes-a.txt"
legacy_hashes "$RFX_B" > "$I/legacy-hashes-b.txt"
if cmp -s "$I/legacy-hashes-a.txt" "$I/legacy-hashes-b.txt"; then
    ok "legacy hashes of hot_spin, warm_spin, cold_spin and hot_path_parent are unchanged across the unrelated edit ($(wc -l < "$I/legacy-hashes-a.txt") symbols; the hash does not see an edit to another function)"
else
    echo "NOTE legacy hashes of the hot functions differ across the unrelated edit:"
    diff "$I/legacy-hashes-a.txt" "$I/legacy-hashes-b.txt" || true
fi

# 3. bfx: the Blood twin. b edits a non-hot string (enoent's path, a live symbol); c edits warm_spin's body.
blood build bfx.main --release --symbols -o "$I/bfx-a/bfx" >/dev/null 2>&1 || { echo "identity: bfx build failed" >&2; exit 1; }
bfx_variant() {  # name, sed expression for the edit, the grep that proves it
    rm -rf "$I/$1-src"
    cp -r fixtures/blood/bfx "$I/$1-src"
    sed -i "$2" "$I/$1-src/scenarios.blood"
    grep -q "$3" "$I/$1-src/scenarios.blood" || { echo "identity: the $1 edit did not apply" >&2; exit 1; }
    (cd "$I/$1-src" && mkdir -p "../$1" && blood build bfx.main --release --symbols -o "../$1/bfx") > "$I/$1.build.log" 2>&1 || { cat "$I/$1.build.log" >&2; exit 1; }
}
bfx_variant bfx-b 's#/nonexistent/bfx/\$i#/nonexistent/bfx-probe/$i#' 'bfx-probe'
bfx_variant bfx-c 's/0xC2B2AE3D27D4EB4Fu64/0xC2B2AE3D27D4EB50u64/' 'EB50u64'
# d edits buffered_writes' own body (its push_byte), so only that function's machine code moves.
bfx_variant bfx-d 's/buf.push_byte(0u8)/buf.push_byte(1u8)/' 'push_byte(1u8)'
BFX_A="$I/bfx-a/bfx"; BFX_B="$I/bfx-b/bfx"; BFX_C="$I/bfx-c/bfx"; BFX_D="$I/bfx-d/bfx"

# The content hashes (the `$<32 hex>` in each Blood symbol) of the functions the scenarios run, across the edits.
BFX_RE='^blood[$]bfx_bfx[.](hot_spin|warm_spin|cold_spin|hot_path_parent|main|enoent_[0-9a-f]+)[$]'
bfx_syms() { nm "$1" | awk '{print $3}' | grep -E "$BFX_RE" | sort || true; }
bfx_syms "$BFX_A" > "$I/bfx-syms-a.txt"; bfx_syms "$BFX_B" > "$I/bfx-syms-b.txt"; bfx_syms "$BFX_C" > "$I/bfx-syms-c.txt"
if cmp -s "$I/bfx-syms-a.txt" "$I/bfx-syms-b.txt"; then
    ok "bfx content hashes of the scenario functions are unchanged across the unrelated edit ($(wc -l < "$I/bfx-syms-a.txt") symbols)"
else
    bad "bfx content hashes moved across the unrelated edit:"; diff "$I/bfx-syms-a.txt" "$I/bfx-syms-b.txt" >&2 || true
fi
if ! cmp -s "$BFX_A" "$BFX_C"; then
    if cmp -s "$I/bfx-syms-a.txt" "$I/bfx-syms-c.txt"; then
        ok "bfx content hash does not move with warm_spin's own body (the edit changed its machine code, not its declaration)"
    else
        bad "bfx content hashes moved with warm_spin's body:"; diff "$I/bfx-syms-a.txt" "$I/bfx-syms-c.txt" >&2 || true
    fi
else
    bad "bfx-c is byte-identical to bfx-a: the body edit did not take"
fi

# The Blood name suffixes (the `_<hex>` in bfx.buffered_writes_05f19218…, std.os.settle_0f0b…) are part of the key, so they must not
# move with an edit to the body of the function they name: every Blood symbol name is the same in both builds.
nm "$BFX_A" | awk '{print $3}' | grep '^blood' | sort > "$I/bfx-names-a.txt"
nm "$BFX_D" | awk '{print $3}' | grep '^blood' | sort > "$I/bfx-names-d.txt"
if cmp -s "$I/bfx-names-a.txt" "$I/bfx-names-d.txt"; then
    ok "bfx: every Blood symbol name, with its _hash suffix, is unchanged across an edit to buffered_writes' body ($(wc -l < "$I/bfx-names-a.txt") names)"
else
    bad "bfx: Blood symbol names moved with buffered_writes' body:"; diff "$I/bfx-names-a.txt" "$I/bfx-names-d.txt" >&2 || true
fi

# 4. Runs under bloodhound, the hot scenario of each build.
run_under() {  # name, then the program and its arguments
    local name=$1; shift
    rm -rf "$I/runs/$name"; mkdir -p "$I/runs/$name"
    if ! "$B" run --out "$I/runs/$name" --quiet -- "$@" > "$I/runs/$name.log" 2>&1; then
        bad "run $name: bloodhound run failed (see $I/runs/$name.log)"
    fi
}
run_dir() { echo "$I/runs/$1/$(cat "$I/runs/$1/last" 2>/dev/null || true)"; }
run_under rfx-a "$RFX_A" hot
run_under rfx-b "$RFX_B" hot
run_under rfx-v0 "$RFX_V0" hot
run_under rfx-v0b "$RFX_V0B" hot
run_under bfx-a "$BFX_A" hot
run_under bfx-b "$BFX_B" hot
run_under bfx-c "$BFX_C" hot
run_under bfx-d "$BFX_D" hot

# 5. diff pairs on key. Each pair: no key collision, no note, and each expected key appears once, paired with a verdict.
pair() {  # label, base run dir, current run dir, then the expected keys
    local label=$1 base=$2 cur=$3; shift 3
    local out="$I/diff-$label.json"
    if [[ ! -d "$base" || ! -d "$cur" ]]; then bad "$label: a run directory is missing"; return; fi
    if ! "$B" diff "$base" "$cur" > "$out"; then bad "$label: bloodhound diff failed"; return; fi
    local ncol note
    ncol=$(jq '.functions.collisions | length' "$out")
    note=$(jq -r '.functions.note' "$out")
    if [[ "$ncol" == 0 ]]; then ok "$label: no key collisions"; else bad "$label: $ncol key collision(s): $(jq -c '.functions.collisions' "$out")"; fi
    if [[ -z "$note" ]]; then ok "$label: both runs have a keyed functions table"; else bad "$label: $note"; fi
    local key st
    for key in "$@"; do
        st=$(jq -r --arg k "$key" '[.functions.functions[] | select(.key == $k)] | if length == 1 then .[0].status + "/" + .[0].verdict + " self " + (.[0].base_self_pct|tostring) + " -> " + (.[0].cur_self_pct|tostring) + ", total " + (.[0].base_total_pct|tostring) + " -> " + (.[0].cur_total_pct|tostring) else "missing" end' "$out")
        case "$st" in
            paired/same*|paired/up*|paired/down*) ok "$label: $key pairs ($st)" ;;
            *) bad "$label: $key does not pair: $st" ;;
        esac
    done
}
RFX_KEYS=(rfx!rfx::hot_spin rfx!rfx::warm_spin rfx!rfx::cold_spin rfx!rfx::hot_path_parent)
BFX_KEYS=(bfx!bfx.hot_spin bfx!bfx.warm_spin bfx!bfx.cold_spin bfx!bfx.main)
pair rfx-legacy-unrelated-edit "$(run_dir rfx-a)" "$(run_dir rfx-b)" "${RFX_KEYS[@]}"
pair rfx-v0-unrelated-edit "$(run_dir rfx-v0)" "$(run_dir rfx-v0b)" "${RFX_KEYS[@]}"
pair rfx-legacy-vs-v0 "$(run_dir rfx-a)" "$(run_dir rfx-v0)" "${RFX_KEYS[@]}"
pair bfx-unrelated-edit "$(run_dir bfx-a)" "$(run_dir bfx-b)" "${BFX_KEYS[@]}"
pair bfx-body-edit "$(run_dir bfx-a)" "$(run_dir bfx-c)" "${BFX_KEYS[@]}"
pair bfx-buffered-body-edit "$(run_dir bfx-a)" "$(run_dir bfx-d)" "${BFX_KEYS[@]}"

if [[ $fails -eq 0 ]]; then
    echo "identity: all checks passed (artefacts in out/identity/)"
else
    echo "identity: FAILED" >&2
    exit 1
fi
