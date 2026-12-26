#!/usr/bin/env bash
# LLVM oracle for pkg/elf: bh_elf_tool's answers on real files, checked against llvm-readelf,
# llvm-objcopy, clang, gzip and the zstd CLI. Run from the repo root inside the devshell
# (`just test-scripts`). Builds under out/elf; exits non-zero on any mismatch.
set -euo pipefail
cd "$(dirname "$0")/../.."

OUT=out/elf
FX=pkg/elf/fixtures
W=$OUT/work
rm -rf "$OUT"
mkdir -p "$W"
failed=0

# hex(s): a hex string (0x optional) as a number, for awk programs.
HEX='function hex(s,  i,v,c){ s=tolower(s); sub(/^0x/,"",s); v=0; for(i=1;i<=length(s);i++){ c=index("0123456789abcdef", substr(s,i,1))-1; v=v*16+c } return v }'

ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; failed=1; }

# same LABEL REF GOT: both (sorted) files hold the same lines.
same() {
  if cmp -s "$2" "$3"; then
    ok "$1 ($(wc -l < "$2") lines)"
  else
    bad "$1"
    diff "$2" "$3" | head -20 || true
  fi
}

zstd_cmd() {
  if command -v zstd >/dev/null; then zstd "$@"; else nix shell nixpkgs#zstd -c zstd "$@"; fi
}

echo "== building bh_elf_tool and fixtures"
blood build bh_elf_tool.main --release --symbols -o "$OUT/bh_elf_tool" >/dev/null
TOOL=$OUT/bh_elf_tool
F=$FX/fx.c
clang -g -O1 -no-pie -Wl,--build-id=sha1 -o "$OUT/exec" "$F"
clang -g -O1 -fPIE -pie -Wl,--build-id=sha1 -o "$OUT/pie" "$F"
clang -g -O1 -shared -fPIC -Wl,--build-id=sha1 -o "$OUT/so.so" "$F"
clang -g -O1 -gz=zlib -no-pie -o "$OUT/zlib" "$F"
clang -O1 -s -no-pie -o "$OUT/stripped" "$F"
# the Nix clang wrapper adds x86-only hardening flags (zerocallusedregs); turn them off for BPF
NIX_HARDENING_ENABLE= clang -O2 -target bpf -c -o "$OUT/prog.o" "$FX/bpf.c"

# This toolchain's ld and lld cannot write zstd debug sections (and llvm-objcopy cannot read them),
# so the zstd fixture is built by hand: a real zstd frame (the zstd CLI) behind a hand-written
# Elf64_Chdr (ch_type 2), added as .debug_zs, with SHF_COMPRESSED (0x800) set on its header.
seq 1 2000 > "$W/dbg.txt"
zstd_cmd -q -f -c "$W/dbg.txt" > "$W/dbg.zst"
le64() { local v=$1 i; for i in 0 1 2 3 4 5 6 7; do printf "\\x$(printf %02x $(( (v >> (8*i)) & 255 )))"; done; }
size=$(stat -c %s "$W/dbg.txt")
{ printf '\x02\x00\x00\x00\x00\x00\x00\x00'; le64 "$size"; le64 1; cat "$W/dbg.zst"; } > "$W/chdr.bin"
llvm-objcopy --add-section .debug_zs="$W/chdr.bin" "$OUT/exec" "$OUT/zstd"
shoff=$(llvm-readelf -h "$OUT/zstd" | awk '/Start of section headers/ {print $5}')
zidx=$("$TOOL" info "$OUT/zstd" | awk '$1=="section" && $3==".debug_zs" {print $2}')
flagbyte=$(( shoff + zidx * 64 + 9 ))
cur=$(od -An -tu1 -j "$flagbyte" -N1 "$OUT/zstd" | tr -d ' ')
printf "\\x$(printf %02x $(( cur | 8 )))" | dd of="$OUT/zstd" bs=1 seek="$flagbyte" conv=notrunc status=none

# Sections, LOAD segments, kind and entry, against llvm-readelf.
check_layout() {
  local f=$1 tag=$2
  "$TOOL" info "$f" | awk '$1=="section" && $2!=0 {print $3, $6, $7, $8}' | sort > "$W/$tag.tsec"
  llvm-readelf -SW "$f" | sed 's/\[ */[/; s/ *\]/]/' \
    | awk "$HEX"'$1 ~ /^\[[0-9]+\]$/ && $1 != "[0]" {print $2, hex($4), hex($5), hex($6)}' | sort > "$W/$tag.rsec"
  same "$tag sections (name addr offset size)" "$W/$tag.rsec" "$W/$tag.tsec"

  "$TOOL" info "$f" | awk '$1=="segment" && $2==1 {print $3, $4, $5, $6}' | sort > "$W/$tag.tseg"
  llvm-readelf -lW "$f" | awk "$HEX"'$1=="LOAD" {print hex($2), hex($3), hex($5), hex($6)}' | sort > "$W/$tag.rseg"
  same "$tag LOAD segments (offset vaddr filesz memsz)" "$W/$tag.rseg" "$W/$tag.tseg"

  local k_ref k_tool e_ref e_tool
  k_ref=$(llvm-readelf -h "$f" | awk '/Type:/ {print tolower($2)}')
  k_tool=$("$TOOL" info "$f" | awk '$1=="kind" {print $2}')
  if [ "$k_ref" = "$k_tool" ]; then ok "$tag kind $k_tool"; else bad "$tag kind: ref $k_ref, tool $k_tool"; fi
  e_ref=$(llvm-readelf -h "$f" | awk "$HEX"'/Entry point/ {print hex($NF)}')
  e_tool=$("$TOOL" info "$f" | awk '$1=="entry" {print $2}')
  if [ "$e_ref" = "$e_tool" ]; then ok "$tag entry $e_tool"; else bad "$tag entry: ref $e_ref, tool $e_tool"; fi
}

# FUNC/IFUNC symbols of .symtab and .dynsym, entry counts, and function lookups. The lookup check
# takes every $step-th function address and expects the name to be one of the names defined there;
# with step 1 it also checks the last byte of each sized function.
check_symbols() {
  local f=$1 tag=$2 step=$3
  "$TOOL" syms "$f" | awk '($5==2 || $5==10) && $7!=0 && $3!=0 {print $1, $3, $4, $8}' | sort > "$W/$tag.tfn"
  llvm-readelf -sW "$f" | awk "$HEX"'
    /^Symbol table/ { tab = ($3 ~ /symtab/) ? "symtab" : "dynsym" }
    $1 ~ /^[0-9]+:$/ && ($4=="FUNC" || $4=="IFUNC" || $4=="GNU_IFUNC") && $7!="UND" && hex($2)!=0 {
      print tab, hex($2), $3, $8 }' | sort > "$W/$tag.rfn"
  same "$tag function symbols (table value size name)" "$W/$tag.rfn" "$W/$tag.tfn"

  llvm-readelf -sW "$f" | awk '/^Symbol table/ {print ($3 ~ /symtab/ ? "symtab" : "dynsym"), $5}' | sort > "$W/$tag.rcount"
  "$TOOL" syms "$f" | awk '{n[$1]++} END {for (t in n) print t, n[t]}' | sort > "$W/$tag.tcount"
  same "$tag symbol counts" "$W/$tag.rcount" "$W/$tag.tcount"

  awk '{print $2, $4}' "$W/$tag.rfn" | sort -u > "$W/$tag.names"
  awk '{print $1}' "$W/$tag.names" | sort -un | awk -v s="$step" 'NR % s == 0' > "$W/$tag.addrs"
  "$TOOL" lookup "$f" $(cat "$W/$tag.addrs") > "$W/$tag.got"
  paste -d' ' "$W/$tag.addrs" "$W/$tag.got" > "$W/$tag.pairs"
  if [ "$(wc -l < "$W/$tag.pairs")" -eq "$(wc -l < "$W/$tag.addrs")" ] \
     && awk 'NR == FNR { ok[$0] = 1; next } !($0 in ok) { print "unexpected: " $0; bad = 1 } END { exit bad }' \
          "$W/$tag.names" "$W/$tag.pairs"; then
    ok "$tag lookup at $(wc -l < "$W/$tag.addrs") function addresses"
  else
    bad "$tag lookup at function addresses"
  fi

  if [ "$step" -eq 1 ]; then
    # the last byte of each sized function still resolves to that function
    awk '$3 > 0 {print $2, $2 + $3 - 1}' "$W/$tag.rfn" | sort -un > "$W/$tag.last"
    cut -d' ' -f2 "$W/$tag.last" > "$W/$tag.lastaddrs"
    "$TOOL" lookup "$f" $(cat "$W/$tag.lastaddrs") > "$W/$tag.lastgot"
    paste -d' ' <(cut -d' ' -f1 "$W/$tag.last") "$W/$tag.lastgot" > "$W/$tag.lastpairs"
    if awk 'NR == FNR { ok[$0] = 1; next } !($0 in ok) { print "unexpected: " $0; bad = 1 } END { exit bad }' \
         "$W/$tag.names" "$W/$tag.lastpairs"; then
      ok "$tag lookup at the last byte of sized functions"
    else
      bad "$tag lookup at the last byte of sized functions"
    fi
  fi
}

echo "== layout and symbols"
for spec in "exec 1" "pie 1" "so.so 1" "zlib 1" "zstd 1" "stripped 1"; do
  set -- $spec
  check_layout "$OUT/$1" "$1"
  check_symbols "$OUT/$1" "$1" "$2"
done

echo "== BPF relocations (.relclassifier)"
bpf_rel=$("$TOOL" info "$OUT/prog.o" | awk '$1=="section" && $3==".relclassifier" {print $2}')
"$TOOL" syms "$OUT/prog.o" | awk '$1=="symtab" {print $2, $8}' > "$W/bpf.symnames"
"$TOOL" relocs "$OUT/prog.o" "$bpf_rel" | awk 'NR==FNR {nm[$1]=$2; next} {print $1, $2, nm[$3]}' "$W/bpf.symnames" - | sort > "$W/bpf.tRel"
llvm-readelf -rW "$OUT/prog.o" | awk "$HEX"'
  /^Relocation section/ { on = index($0, ".relclassifier") > 0 }
  on && $1 ~ /^[0-9a-f]+$/ && $3 ~ /^R_BPF_/ {
    t = ($3 == "R_BPF_64_64") ? 1 : (($3 == "R_BPF_64_32") ? 10 : -1)
    print hex($1), t, $5 }' | sort > "$W/bpf.rRel"
same "BPF relocations (offset type symbol)" "$W/bpf.rRel" "$W/bpf.tRel"

echo "== decompressed debug sections"
# zlib: every .debug_* section's bytes against llvm-objcopy's decompressed copy.
llvm-objcopy --decompress-debug-sections "$OUT/zlib" "$W/zlib.dec"
n_ok=0
for n in $("$TOOL" info "$OUT/zlib" | awk '$1=="section" && $3 ~ /^\.debug_/ {print $3}'); do
  llvm-objcopy --dump-section "$n=$W/ref.bin" "$W/zlib.dec" "$W/scratch.elf"
  "$TOOL" dump "$OUT/zlib" "$n" > "$W/got.bin"
  if cmp -s "$W/ref.bin" "$W/got.bin"; then n_ok=$((n_ok + 1)); else bad "zlib $n bytes differ"; fi
done
ok "zlib: $n_ok .debug_* sections match llvm-objcopy's decompressed bytes"
raw=$("$TOOL" info "$OUT/zlib" | awk '$1=="section" && $3 ~ /^\.debug_/ {s += $8} END {print s + 0}')
dec=$(cat "$W/zlib.dec" | wc -c)
if [ "$raw" -lt "$dec" ]; then ok "zlib sections are compressed ($raw bytes on disk for the debug sections)"
else bad "zlib fixture is not compressed"; fi

# zstd: the hand-built section decompresses to the file it was made from.
if cmp -s "$W/dbg.txt" <("$TOOL" dump "$OUT/zstd" .debug_zs); then
  ok "zstd .debug_zs decompresses to the $size bytes it was compressed from"
else
  bad "zstd .debug_zs bytes differ"
fi

echo "== build id and debuglink"
for tag in exec so.so pie; do
  ref=$(llvm-readelf -n "$OUT/$tag" | awk '/Build ID:/ {print $3}')
  got=$("$TOOL" notes "$OUT/$tag" | awk '$1=="build-id" {print $2}')
  if [ -n "$ref" ] && [ "$ref" = "$got" ]; then ok "$tag build-id $got"; else bad "$tag build-id: ref '$ref', tool '$got'"; fi
done
cp "$OUT/exec" "$W/dl"
printf 'debug file\n' > "$W/dl.debug"
llvm-objcopy --add-gnu-debuglink="$W/dl.debug" "$W/dl"
got=$("$TOOL" notes "$W/dl" | awk '$1=="debuglink" {print $2, $3}')
if command -v gzip >/dev/null; then
  crc=$(gzip -c "$W/dl.debug" | tail -c 8 | head -c 4 | od -An -tu4 | tr -d ' ')
  if [ "$got" = "dl.debug $crc" ]; then ok "debuglink $got (crc32 from gzip's trailer)"
  else bad "debuglink: tool '$got', expected 'dl.debug $crc'"; fi
else
  if [ "${got%% *}" = "dl.debug" ]; then ok "debuglink name $got (gzip not available: crc unchecked)"
  else bad "debuglink: tool '$got'"; fi
fi

echo "== large binaries (performance and sampled lookups)"
# Real binaries of 36 MB and 80 MB from this environment: the Cargo binary and llvm-exegesis.
cargo_dir=$(dirname "$(readlink -f "$(command -v cargo)")")
llvm_dir=$(dirname "$(readlink -f "$(command -v llvm-readelf)")")
for BIG in "$cargo_dir/.cargo-wrapped" "$llvm_dir/llvm-exegesis"; do
  if [ ! -f "$BIG" ]; then bad "missing large binary $BIG"; continue; fi
  tag=$(basename "$BIG" | tr -d '.')
  size_big=$(stat -c %s "$BIG")
  t0=$(date +%s%N)
  "$TOOL" bench "$BIG" > "$W/$tag.bench"
  t1=$(date +%s%N)
  ms=$(( (t1 - t0) / 1000000 ))
  echo "      $tag: $size_big bytes; parse + function table in ${ms} ms; $(cat "$W/$tag.bench")"
  if [ "$ms" -lt 1000 ]; then ok "$tag parses and tabulates in under a second (${ms} ms)"
  else bad "$tag took ${ms} ms"; fi
  check_layout "$BIG" "$tag"
  check_symbols "$BIG" "$tag" 97
done

if [ "$failed" -ne 0 ]; then echo "elf oracle: FAILED"; exit 1; fi
echo "elf oracle: all checks passed"