#!/usr/bin/env bash
# identity: "f12 is the same function in every run" (docs/profiler-design.md), on real builds. Builds the rfx
# fixture with legacy and with v0 Rust names, a copy with unrelated edits, and bfx three times (an unrelated edit;
# an edit to warm_spin's body), records the hot scenario of each, and checks that the hot functions keep their IDs
# and that diff puts two builds side by side. Artefacts go under out/identity/.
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
mkdir -p "$I/bin"
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

B="$I/bin/bloodhound"
blood build bloodhound.main --release --symbols -o "$B" >/dev/null
export BLOODHOUND_HOME=$I/home

# rfx. The copy gets two unrelated edits: a path enoent opens and an unused function.
RUST_LEGACY="-Zunstable-options -Csymbol-mangling-version=legacy -Cforce-frame-pointers=yes"
RUST_V0="-Csymbol-mangling-version=v0 -Cforce-frame-pointers=yes"
rfx_build() { # name, flags, edit (0 or 1)
    mkdir -p "$I/$1"
    cp -r fixtures/rust/Cargo.toml fixtures/rust/Cargo.lock fixtures/rust/src fixtures/rust/.cargo "$I/$1/"
    if [[ $3 == 1 ]]; then
        sed -i 's#/nonexistent/bh-fixtures/#/nonexistent/bh-fixtures-probe/#' "$I/$1/src/main.rs"
        printf '\n#[inline(never)]\nfn identity_unused() -> u64 { 1 }\n' >> "$I/$1/src/main.rs"
        grep -q 'bh-fixtures-probe' "$I/$1/src/main.rs" || { echo "identity: the rfx edit did not apply" >&2; exit 1; }
    fi
    (cd "$I/$1" && RUSTFLAGS="$2" forge build --release > "$I/$1.build.log" 2>&1) || { cat "$I/$1.build.log" >&2; exit 1; }
    mkdir -p "$I/out/$1"
    cp "$I/$1/target/release/rfx" "$I/out/$1/rfx"
}
rfx_build rfx-a "$RUST_LEGACY" 0
rfx_build rfx-b "$RUST_LEGACY" 1
rfx_build rfx-v0 "$RUST_V0" 0

count_syms() { llvm-nm "$1" | awk '{print $3}' | grep -cE "$2" || true; }
[[ $(count_syms "$I/out/rfx-a/rfx" '^_ZN3rfx') -gt 0 ]] && ok "rfx-a has legacy names" || bad "rfx-a has no legacy names"
[[ $(count_syms "$I/out/rfx-v0/rfx" '^_RNv') -gt 0 && $(count_syms "$I/out/rfx-v0/rfx" '^_ZN3rfx') -eq 0 ]] \
    && ok "rfx-v0 has v0 names only" || bad "rfx-v0 is not v0 only"

# bfx: b edits a string another scenario uses, c edits warm_spin's body.
bfx_build() { # name, sed expression, the text that proves the edit
    rm -rf "$I/$1-src"
    cp -r fixtures/blood/bfx "$I/$1-src"
    if [[ -n $2 ]]; then
        sed -i "$2" "$I/$1-src/scenarios.blood"
        grep -q "$3" "$I/$1-src/scenarios.blood" || { echo "identity: the $1 edit did not apply" >&2; exit 1; }
    fi
    mkdir -p "$I/out/$1"
    (cd "$I/$1-src" && blood build bfx.main --release --symbols -o "$I/out/$1/bfx") > "$I/$1.build.log" 2>&1 \
        || { cat "$I/$1.build.log" >&2; exit 1; }
}
bfx_build bfx-a "" ""
bfx_build bfx-b 's#/nonexistent/bfx/\$i#/nonexistent/bfx-probe/$i#' 'bfx-probe'
bfx_build bfx-c 's/0xC2B2AE3D27D4EB4Fu64/0xC2B2AE3D27D4EB50u64/' 'EB50u64'

# Records build NAME (runs r1, r2, ... in this order), then prints "name<TAB>id" for its sampled functions.
n=0
record() {
    "$B" run "$I/out/$1/${1%%-*}" hot >/dev/null 2>"$I/$1.run" || { cat "$I/$1.run" >&2; exit 1; }
    n=$((n + 1))
    "$B" query --json r$n "SELECT f.name, f.id FROM cpu c JOIN functions f ON f.id = c.function" \
        | jq -r '.rows[] | @tsv' > "$I/$1.ids"
}
for b in rfx-a rfx-b rfx-v0 bfx-a bfx-b bfx-c; do record "$b"; done

same() { # first build, other build, function names
    local a=$1 b=$2 name x y; shift 2
    for name in "$@"; do
        x=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$I/$a.ids")
        y=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$I/$b.ids")
        [[ -n $x && $x == "$y" ]] && ok "$a, $b: $name is $x in both" || bad "$a, $b: $name is '$x' and '$y'"
    done
}
for other in rfx-b rfx-v0; do same rfx-a $other rfx::hot_spin rfx::warm_spin rfx::cold_spin; done
for other in bfx-b bfx-c; do same bfx-a $other bfx.hot_spin bfx.warm_spin bfx.cold_spin; done
"$B" diff r4 r6 > "$I/diff.txt" || bad "diff of two builds failed"

[[ $fails -eq 0 ]] && echo "identity: all checks passed" || { echo "identity: FAILED" >&2; exit 1; }
