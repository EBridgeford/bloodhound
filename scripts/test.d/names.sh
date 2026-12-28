#!/usr/bin/env bash
# bh_names checks: builds the fixtures (Rust, C in several DWARF forms, a Blood binary), resolves random code
# addresses of each and of the system libc with names_tool and compares every frame (function, file, line,
# declaration) with llvm-symbolizer --inlining. Then the cache: a second run answers from it, a cut or changed
# cache file is rebuilt, a stripped file gives symbols only or says there are none.
# Run from the repo root inside the devshell (just test does this).
set -euo pipefail
cd "$(dirname "$0")/../.."

WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "names: btrfs space warning is set, not compiling:" >&2
    cat "$WARN" >&2
    exit 1
fi

OUT=out/names
rm -rf "$OUT"
mkdir -p "$OUT"
fail() { echo "names: FAIL: $*" >&2; exit 1; }

echo "== build"
blood build bh_names_tool.main --release --symbols -o "$OUT/names_tool" > /dev/null
TOOL="$OUT/names_tool"
(cd fixtures/rust && forge build --release > /dev/null 2>&1) || fail "forge build of fixtures/rust"
# Copies are compared: the originals may be rebuilt by another check.
cp fixtures/rust/target/release/rfx "$OUT/rfx"
rustc -g -O -o "$OUT/rust-inline" pkg/dwarf_fixture/rust/main.rs
rustc -g -O -C lto -C codegen-units=1 -o "$OUT/rust-lto" pkg/dwarf_fixture/rust/main.rs
clang -g -O2 -gdwarf-4 -o "$OUT/c-dwarf4" pkg/dwarf_fixture/c/inline.c
clang -g -O2 -gdwarf-5 -gdwarf-aranges -o "$OUT/c-dwarf5" pkg/dwarf_fixture/c/inline.c
gcc -g -O2 -gz=zlib -o "$OUT/c-gcc-zlib" pkg/dwarf_fixture/c/inline.c
LIBC=$(ldd "$(command -v bash)" | awk '$1 == "libc.so.6" { print $3 }')

# Random addresses inside the functions of $1 (its .symtab, else .dynsym), at most $2 of them.
sample() {
    llvm-readelf -sW "$1" | python3 -I -c '
import random, sys
spans = {}
for line in sys.stdin:
    p = line.split()
    if len(p) >= 8 and p[3] in ("FUNC", "IFUNC") and p[6] != "UND" and p[2] != "0":
        spans[int(p[1], 16)] = int(p[2], 0)
r = random.Random(7)
starts, sizes = zip(*sorted(spans.items()))
picked = set()
for i in r.choices(range(len(starts)), weights=sizes, k=int(sys.argv[1])):
    picked.add(starts[i] + r.randrange(sizes[i]))
for a in sorted(picked):
    print("0x%x" % a)
' "$2"
}

# $1 label, $2 binary, $3 addresses wanted, $4 lowest agreement in percent
compare() {
    echo "== $1"
    sample "$2" "$3" > "$OUT/$1.addrs"
    "$TOOL" "$2" "$OUT/cache" "$OUT/$1.addrs" > "$OUT/$1.tsv"
    python3 -I pkg/names/check/compare.py "$2" "$OUT/$1.addrs" "$OUT/$1.tsv" --min "$4" || fail "$1 disagrees with llvm-symbolizer"
    # The same answers from the cache.
    "$TOOL" "$2" "$OUT/cache" "$OUT/$1.addrs" > "$OUT/$1.again.tsv" 2> "$OUT/$1.again.log"
    cmp -s "$OUT/$1.tsv" "$OUT/$1.again.tsv" || fail "$1: the cached answers differ"
    grep -q "units_parsed 0 " "$OUT/$1.again.log" || fail "$1: the second run read units again: $(cat "$OUT/$1.again.log")"
}

compare rfx "$OUT/rfx" 3000 100
compare rust-inline "$OUT/rust-inline" 3000 100
compare rust-lto "$OUT/rust-lto" 3000 100
# The Rust comparisons above hold only for Rust's library code if they met it: file and line of inlined std.
for t in rfx rust-inline; do
    std=$(awk -F '\t' '$5 ~ /\/library\// && $6 > 0' "$OUT/$t.tsv" | wc -l)
    [ "$std" -ge 50 ] || fail "$t: only $std frames with a file and line in Rust's library"
    echo "names: $t: $std frames with a file and line in Rust's library, compared above"
done
compare c-dwarf4 "$OUT/c-dwarf4" 500 100
compare c-dwarf5 "$OUT/c-dwarf5" 500 100
compare c-gcc-zlib "$OUT/c-gcc-zlib" 500 100
compare blood "$TOOL" 5000 100
compare libc "$LIBC" 5000 100

echo "== a damaged cache is rebuilt"
rm -rf "$OUT/cache"
"$TOOL" "$OUT/rfx" "$OUT/cache" "$OUT/rfx.addrs" > "$OUT/clean.tsv"
entry=$(echo "$OUT"/cache/*)
damage() {
    "$TOOL" "$OUT/rfx" "$OUT/cache" "$OUT/rfx.addrs" > "$OUT/damaged.tsv" 2> "$OUT/damaged.log"
    cmp -s "$OUT/clean.tsv" "$OUT/damaged.tsv" || fail "$1 changed the answers"
}
# One byte of the file flipped at the given fraction of its length.
flip() {
    python3 -I -c '
import sys
p, frac = sys.argv[1], float(sys.argv[2])
b = bytearray(open(p, "rb").read())
b[int((len(b) - 1) * frac)] ^= 0x55
open(p, "wb").write(b)
' "$1" "$2"
}
for frac in 0 0.01 0.3 0.6 0.99; do
    flip "$entry/base" "$frac"
    damage "a changed base ($frac)"
    for f in "$entry"/*.u; do flip "$f" "$frac"; done
    damage "a changed chunk ($frac)"
    grep -q "units_parsed 0 " "$OUT/damaged.log" && fail "a changed chunk ($frac) was trusted"
done
truncate -s 40 "$entry/base"
damage "a cut base"
for f in "$entry"/*.u; do truncate -s -1 "$f"; done
damage "a cut chunk"
for f in "$entry"/*.u; do : > "$f"; done
damage "an empty chunk"

echo "== stripped files"
llvm-strip --strip-all -o "$OUT/c-stripped" "$OUT/c-dwarf4"
"$TOOL" "$OUT/c-stripped" "$OUT/cache" "$OUT/c-dwarf4.addrs" > "$OUT/stripped.tsv"
grep -q "no symbols cover the address" "$OUT/stripped.tsv" || fail "a stripped executable does not say it has no symbols"
grep -q "inline.c" "$OUT/stripped.tsv" && fail "a stripped executable gave a source file"
llvm-strip --strip-debug -o "$OUT/c-nodebug" "$OUT/c-dwarf4"
"$TOOL" "$OUT/c-nodebug" "$OUT/cache" "$OUT/c-dwarf4.addrs" > "$OUT/nodebug.tsv"
grep -q "no line information for the address" "$OUT/nodebug.tsv" || fail "a file without DWARF does not say so"
grep -q "inline.c" "$OUT/nodebug.tsv" && fail "a file without DWARF gave a source file"
echo "names: ok"
