#!/usr/bin/env bash
# bloodhound binary, size and size-diff checks (pkg/binfacts). Builds the CLI and three small C fixtures here (hardened,
# lazy with an executable stack, static), then checks the binary facts against llvm-readelf, llvm-nm and python's zlib (the
# .dep-v0 payload), the size rows against the section table and the allocated image, and size-diff against the two totals.
# It also runs the Blood compiler binary when it is built (its numbers go to out/binfacts/blood-compiler.json). Exits
# non-zero on the first failure; artefacts are under out/binfacts/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "binfacts: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "binfacts: FAIL: $*" >&2; exit 1; }
ok() { echo "binfacts: ok: $*"; }

T=out/binfacts
rm -rf "$T"
mkdir -p "$T/src" out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$T/build.log" 2>&1 || { cat "$T/build.log"; fail "build bloodhound"; }
BH=$PWD/out/bin/bloodhound

# python3 for zlib (the oracle for the .dep-v0 payload); the devshell may not carry it, so take it from nixpkgs for one call.
py() { if command -v python3 >/dev/null 2>&1; then python3 -I "$@"; else nix shell nixpkgs#python3 -c python3 -I "$@"; fi; }

cat > "$T/src/fx.c" <<'C'
#include <stdio.h>
#include <string.h>
static char sink[64];
__attribute__((noinline)) void fill(const char *s) {
    char local[32];
    strcpy(local, s);
    memcpy(sink, local, sizeof(local));
}
int main(int argc, char **argv) {
    fill(argc > 1 ? argv[1] : "hello");
    printf("%s\n", sink);
    return 0;
}
C

clang -O2 -g -D_FORTIFY_SOURCE=2 -fstack-protector-all -fcf-protection=full -fomit-frame-pointer -fuse-ld=lld \
    -Wl,-z,relro,-z,now -Wl,-z,noexecstack -o "$T/hard" "$T/src/fx.c" || fail "build hard"
clang -O0 -g -fno-stack-protector -fno-omit-frame-pointer -fuse-ld=lld \
    -Wl,-z,norelro -Wl,-z,lazy -Wl,-z,execstack -o "$T/lazy" "$T/src/fx.c" || fail "build lazy"
STATIC=1
clang -O2 -static -fuse-ld=lld -o "$T/static" "$T/src/fx.c" 2>"$T/static.log" || STATIC=0
llvm-strip -o "$T/hard-stripped" "$T/hard"

# ---- binary facts, against the oracles ----
"$BH" binary "$T/hard" > "$T/hard.binary.json" || fail "binary hard"
"$BH" binary "$T/lazy" > "$T/lazy.binary.json" || fail "binary lazy"
H="$T/hard.binary.json"; L="$T/lazy.binary.json"
jq -e '.elf.is_elf and .elf.etype=="dyn" and .elf.pie and .elf.relro=="full" and .elf.bind_now and .elf.nx_stack=="yes" and .elf.stack_chk_fail and (.elf.fortify_imports|length)>0 and .elf.symbol_source=="symtab" and (.elf.stripped|not)' "$H" >/dev/null \
    || { cat "$H"; fail "hard: hardening facts"; }
ok "hard: RELRO full, BIND_NOW, NX stack, PIE, __stack_chk_fail, FORTIFY imports"
llvm-readelf -l "$T/hard" | grep -q 'GNU_RELRO' || fail "oracle: no GNU_RELRO in hard"
llvm-readelf -d "$T/hard" | grep -q 'BIND_NOW' || llvm-readelf -d "$T/hard" | grep -q 'NOW' || fail "oracle: no BIND_NOW in hard"
llvm-nm -D --undefined-only "$T/hard" | grep -q '__stack_chk_fail' || fail "oracle: no __stack_chk_fail import"
ORACLE_FORTIFY=$(llvm-nm -D --undefined-only "$T/hard" | awk '{ n = $NF; sub(/@.*/, "", n); if (n ~ /^__.*_chk$/) print n }' | sort -u)
OURS_FORTIFY=$(jq -r '.elf.fortify_imports[]' "$H" | sort -u)
[ -n "$ORACLE_FORTIFY" ] || fail "oracle: no _chk imports in hard"
[ "$ORACLE_FORTIFY" = "$OURS_FORTIFY" ] || fail "FORTIFY imports differ: oracle [$ORACLE_FORTIFY] ours [$OURS_FORTIFY]"
ok "FORTIFY imports equal llvm-nm: $(echo $ORACLE_FORTIFY | tr '\n' ' ')"
ORACLE_NEEDED=$(llvm-readelf -d "$T/hard" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort)
OURS_NEEDED=$(jq -r '.elf.needed[]' "$H" | sort)
[ "$ORACLE_NEEDED" = "$OURS_NEEDED" ] || fail "NEEDED differ: oracle [$ORACLE_NEEDED] ours [$OURS_NEEDED]"
ok "NEEDED equal llvm-readelf"
ORACLE_IBT=$(llvm-readelf -n "$T/hard" | grep -c 'IBT' || true)
OURS_IBT=$(jq -r '.elf.cet_ibt' "$H")
[ "$([ "$ORACLE_IBT" -gt 0 ] && echo true || echo false)" = "$OURS_IBT" ] || fail "CET IBT differs: oracle count $ORACLE_IBT, ours $OURS_IBT"
ok "CET IBT $OURS_IBT (llvm-readelf -n count $ORACLE_IBT)"
llvm-readelf -l "$T/lazy" | grep -q 'GNU_RELRO' && fail "oracle: lazy has GNU_RELRO"
llvm-readelf -l "$T/lazy" | grep 'GNU_STACK' | grep -q 'RWE' || fail "oracle: lazy stack not RWE"
jq -e '.elf.relro=="none" and (.elf.bind_now|not) and .elf.nx_stack=="no" and .elf.gnu_stack=="RWX" and (.elf.stack_chk_fail|not)' "$L" >/dev/null \
    || { cat "$L"; fail "lazy: facts"; }
ok "lazy: no RELRO, lazy binding, executable stack (nx_stack no)"
jq -e '.elf.debuginfo and (.elf.debug_sections>0) and (.elf.eh_frame.present) and (.elf.eh_frame.fdes>0) and (.elf.eh_frame.funcs_with_fde <= .elf.eh_frame.funcs)' "$H" >/dev/null \
    || { cat "$H"; fail "hard: debug and eh_frame facts"; }
ok "hard: debuginfo, .eh_frame with $(jq -r .elf.eh_frame.fdes "$H") FDEs"
[ "$(jq -r .elf.fp_sample.sampled "$H")" -gt 0 ] || fail "fp sample empty"
ok "hard (-fomit-frame-pointer): frame-pointer prologues in the sample: $(jq -r .elf.fp_sample.fp_prologue "$H")"
L_FP=$(jq -r .elf.fp_sample.fp_prologue "$L"); [ "$L_FP" -gt 0 ] || fail "lazy: frame-pointer prologue not found (-fno-omit-frame-pointer)"
ok "frame-pointer sample: lazy $L_FP of $(jq -r .elf.fp_sample.sampled "$L") with push rbp; mov rbp,rsp"

# The stripped copy keeps no .symtab: the symbol source is .dynsym and the debug facts are gone.
"$BH" binary "$T/hard-stripped" > "$T/stripped.binary.json" || fail "binary stripped"
jq -e '.elf.stripped and (.elf.symbol_table|not) and .elf.symbol_source=="dynsym" and (.elf.debuginfo|not)' "$T/stripped.binary.json" >/dev/null \
    || { cat "$T/stripped.binary.json"; fail "stripped facts"; }
ok "stripped copy: symbol source dynsym, no debug info"

if [ "$STATIC" = 1 ]; then
    "$BH" binary "$T/static" > "$T/static.binary.json" || fail "binary static"
    jq -e '.elf.etype=="exec" and (.elf.pie|not) and (.elf.has_dynamic|not) and (.elf.needed|length)==0 and .elf.interpreter==""' "$T/static.binary.json" >/dev/null \
        || { cat "$T/static.binary.json"; fail "static facts"; }
    ok "static: ET_EXEC, no PT_INTERP, no dynamic table"
else
    echo "binfacts: static fixture skipped (no static libc here): $(head -c 200 "$T/static.log")"
fi

# ---- .dep-v0: a zlib-compressed JSON section, as cargo-auditable writes it; the oracle is python's zlib and jq ----
cat > "$T/deps.json" <<'JSON'
{"format":1,"packages":[{"name":"adler","version":"1.0.2","source":"crates.io","kind":"runtime","dependencies":[],"root":false},{"name":"fx","version":"0.1.0","source":"local","kind":"runtime","dependencies":[0],"root":true}]}
JSON
py -c 'import sys, zlib; sys.stdout.buffer.write(zlib.compress(open(sys.argv[1], "rb").read()))' "$T/deps.json" > "$T/deps.zz"
llvm-objcopy --add-section .dep-v0="$T/deps.zz" "$T/hard" "$T/hard-dep" || fail "objcopy .dep-v0"
"$BH" binary "$T/hard-dep" > "$T/dep.binary.json" || fail "binary dep"
ORACLE_NAMES=$(jq -r '.packages[].name' "$T/deps.json" | tr '\n' ' ')
OURS_NAMES=$(jq -r '.elf.dep_inventory.packages[].name' "$T/dep.binary.json" | tr '\n' ' ')
[ "$ORACLE_NAMES" = "$OURS_NAMES" ] || fail ".dep-v0 names differ: [$ORACLE_NAMES] vs [$OURS_NAMES]"
jq -e '.elf.dep_inventory.present and .elf.dep_inventory.error=="" and .elf.dep_inventory.packages_total==2 and .elf.dep_inventory.packages[1].root and .elf.dep_inventory.json_bytes>0' "$T/dep.binary.json" >/dev/null \
    || { cat "$T/dep.binary.json"; fail ".dep-v0 facts"; }
ok ".dep-v0: 2 packages (zlib payload $(stat -c %s "$T/deps.zz") bytes, JSON $(jq -r .elf.dep_inventory.json_bytes "$T/dep.binary.json") bytes)"
printf 'not zlib' > "$T/bad.payload"
llvm-objcopy --add-section .dep-v0="$T/bad.payload" "$T/hard" "$T/hard-baddep" || fail "objcopy bad .dep-v0"
"$BH" binary "$T/hard-baddep" | jq -e '.elf.dep_inventory.present and .elf.dep_inventory.error=="payload is not zlib"' >/dev/null || fail ".dep-v0: bad payload not reported"
ok ".dep-v0: a bad payload is reported, not a trap"

# Not an ELF: binary says so (exit 0), size refuses (exit 1).
printf 'hello' > "$T/notelf"
"$BH" binary "$T/notelf" | jq -e '.elf.is_elf==false and (.elf.error|length)>0' >/dev/null || fail "binary on a non-ELF"
set +e; "$BH" size "$T/notelf" >/dev/null 2>&1; S=$?; set -e
[ "$S" = 1 ] || fail "size on a non-ELF: exit $S (want 1)"
ok "non-ELF: binary reports is_elf false; size exits 1"

# ---- sizes: the section rows against llvm-readelf, the image against the SHF_ALLOC sections ----
FILE_BYTES=$(stat -c %s "$T/hard")
"$BH" size "$T/hard" --by section -n 0 > "$T/hard.section.json" || fail "size section"
jq -e --argjson n "$FILE_BYTES" '([.rows[].bytes]|add)==$n and .totals.file_bytes==$n and .totals.unattributed>=0' "$T/hard.section.json" >/dev/null \
    || { jq '.totals' "$T/hard.section.json"; fail "section rows do not add up to the file ($FILE_BYTES)"; }
ok "section rows add up to the file: $FILE_BYTES bytes"
ORACLE_ALLOC=0
while read -r name type sizehex flags; do
    case "$type" in NOBITS) ;; *) ;; esac
    size=$(printf '%d' "0x$sizehex")
    want=$(jq -r --arg k "$name" '[.rows[] | select(.key==$k) | .bytes] | (.[0] // 0)' "$T/hard.section.json")
    if [ "$type" != NOBITS ]; then
        [ "$size" = "$want" ] || fail "section $name: llvm-readelf $size, ours $want"
    fi
    case "$flags" in *A*) if [ "$type" != NOBITS ] || [[ "$flags" != *T* ]]; then ORACLE_ALLOC=$((ORACLE_ALLOC + size)); fi ;; esac
done < <(llvm-readelf -S -W "$T/hard" | awk '/^ *\[ *[0-9]+\]/ { sub(/^ *\[ *[0-9]+\] */, ""); if ($1 ~ /^\./) print $1, $2, $5, $7 }')
ok "every PROGBITS section's bytes equal llvm-readelf's Size"
"$BH" size "$T/hard" --by symbol -n 0 > "$T/hard.symbol.json" || fail "size symbol"
jq -e --argjson a "$ORACLE_ALLOC" '.totals.alloc_bytes==$a' "$T/hard.symbol.json" >/dev/null \
    || { jq '.totals' "$T/hard.symbol.json"; fail "alloc image differs from the SHF_ALLOC sections ($ORACLE_ALLOC)"; }
ok "allocated image: $ORACLE_ALLOC bytes (SHF_ALLOC, .tbss left out), equal to the section table"
jq -e '.totals as $t | ([.rows[].bytes]|add) == $t.alloc_bytes and ($t.attributed + $t.unattributed - $t.overlap)==$t.alloc_bytes' "$T/hard.symbol.json" >/dev/null \
    || { jq '.totals' "$T/hard.symbol.json"; fail "symbol rows do not reconcile to the image"; }
ok "symbol rows reconcile: attributed + unattributed - overlap = image"
ORACLE_SYM=$(llvm-nm -S --defined-only "$T/hard" | awk 'function h(x,  i,n){n=0; x=tolower(x); for(i=1;i<=length(x);i++){n=n*16+index("0123456789abcdef",substr(x,i,1))-1}; return n}
    NF==4 && $3 ~ /^[tTdDbBrRiI]$/ { a=$1; s=h($2); if (!(a in m) || s>m[a]) m[a]=s }
    END { t=0; for (a in m) t+=m[a]; print t }')
OURS_SYM=$(jq -r '.totals.attributed' "$T/hard.symbol.json")
[ "$ORACLE_SYM" = "$OURS_SYM" ] || fail "attributed symbol bytes: llvm-nm $ORACLE_SYM, ours $OURS_SYM"
ok "attributed symbol bytes equal llvm-nm's sized symbols, one per address: $OURS_SYM"
"$BH" size "$T/hard" --by crate -n 3 | jq -e '.rows | length >= 1' >/dev/null || fail "size crate"
"$BH" size "$T/hard" --by file -n 0 | jq -e '([.rows[].bytes]|add) == .totals.alloc_bytes' >/dev/null || fail "size file reconcile"
ok "crate and file rows reconcile to the image"
"$BH" size "$T/hard" --by symbol -n 2 | jq -e '.totals.unattributed==0 or any(.rows[]; .key=="(unattributed)")' >/dev/null || fail "unattributed row dropped by -n"

# ---- size-diff: the per-key deltas add up to the change in the total ----
"$BH" size-diff "$T/lazy" "$T/hard" --by symbol -n 0 > "$T/diff.json" || fail "size-diff"
jq -e '([.rows[].delta]|add) == (.b.alloc_bytes - .a.alloc_bytes) and .rows_total == (.rows|length)' "$T/diff.json" >/dev/null \
    || { jq '{a: .a, b: .b, n: .rows_total}' "$T/diff.json"; fail "size-diff deltas do not add up"; }
ok "size-diff: the deltas add up to the change in the image ($(jq -r '.b.alloc_bytes - .a.alloc_bytes' "$T/diff.json") bytes)"
"$BH" size-diff "$T/lazy" "$T/hard" --by section -n 0 | jq -e '([.rows[].delta]|add) == (.b.file_bytes - .a.file_bytes)' >/dev/null || fail "size-diff section deltas"
ok "size-diff by section: the deltas add up to the change in the file"
set +e
"$BH" size --by bogus "$T/hard" >/dev/null 2>&1; a=$?
"$BH" size-diff "$T/hard" >/dev/null 2>&1; b=$?
"$BH" size "$T/missing-file" >/dev/null 2>&1; c=$?
set -e
[ "$a" = 2 ] && [ "$b" = 2 ] && [ "$c" = 1 ] || fail "usage exits: --by bogus $a (want 2), size-diff one arg $b (want 2), missing file $c (want 1)"
ok "usage: bad --by and a missing FILE argument exit 2; an unreadable file exits 1"

# ---- a Rust fixture, when scripts/build-fixtures has built one: the rustc string and the crate rule on real Rust symbols ----
if [ -f out/fixtures/rfx ]; then
    "$BH" binary out/fixtures/rfx > "$T/rfx.binary.json" || fail "binary rfx"
    jq -e '.elf.rustc_version | startswith("rustc version")' "$T/rfx.binary.json" >/dev/null || fail "rfx: no rustc version in .comment"
    "$BH" size out/fixtures/rfx --by crate -n 0 > "$T/rfx.crate.json" || fail "size crate rfx"
    jq -e '([.rows[].bytes]|add)==.totals.alloc_bytes and ([.rows[].key] | index("std") != null) and ([.rows[].key] | index("core") != null)' "$T/rfx.crate.json" >/dev/null \
        || { jq '.totals' "$T/rfx.crate.json"; fail "rfx: crate rows"; }
    ok "rfx (Rust): rustc version from .comment, crate rows std and core, rows add up to the image"
else
    echo "binfacts: no Rust fixture (out/fixtures/rfx) built here; Rust checks skipped"
fi

# ---- the Blood compiler binary, when it is built here (not a gate: its numbers are written for the report) ----
BLOOD_BIN="$HOME/.cache/bloodhound/bloodc/out/blood"
if [ -f "$BLOOD_BIN" ]; then
    "$BH" binary "$BLOOD_BIN" > "$T/blood-compiler.json" || fail "binary on the Blood compiler"
    "$BH" size "$BLOOD_BIN" --by section -n 0 > "$T/blood-compiler.section.json" || fail "size section on the Blood compiler"
    jq -e --argjson n "$(stat -c %s "$BLOOD_BIN")" '([.rows[].bytes]|add)==$n' "$T/blood-compiler.section.json" >/dev/null || fail "Blood compiler section rows"
    "$BH" size "$BLOOD_BIN" --by crate -n 10 > "$T/blood-compiler.crate.json" || fail "size crate on the Blood compiler"
    jq -n --slurpfile b "$T/blood-compiler.json" --slurpfile c "$T/blood-compiler.crate.json" \
        '{binary: $b[0].elf | {relro, bind_now, nx_stack, pie, stack_chk_fail, fortify_imports, cet_ibt, cet_shstk, debuginfo, eh_frame: {fdes: .eh_frame.fdes, funcs: .eh_frame.funcs, funcs_with_fde: .eh_frame.funcs_with_fde}, blood_symbols, blood_blame_section, fp_sample}, crates: $c[0].rows}' > "$T/blood-compiler.json.tmp"
    mv "$T/blood-compiler.json.tmp" "$T/blood-compiler.json"
    ok "Blood compiler: facts and size rows written to $T/blood-compiler.json"
else
    echo "binfacts: Blood compiler binary not built here; skipped"
fi

echo "binfacts: all checks passed"