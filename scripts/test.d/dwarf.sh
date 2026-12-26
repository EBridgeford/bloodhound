#!/usr/bin/env bash
# bh_dwarf checks: builds the fixtures (C at -gdwarf-4 and -gdwarf-5, a Rust binary, a Blood binary),
# extracts their DWARF sections, symbolizes sampled .text addresses with dwarf_tool and with
# llvm-symbolizer, and compares every frame. Also times 10k lookups on the Rust binary.
# Run from the repo root inside the devshell (just test-scripts does this).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "dwarf: btrfs space warning is set, not compiling:" >&2
    cat "$WARN" >&2
    exit 1
fi

OUT=out/dwarf
rm -rf "$OUT"
mkdir -p "$OUT"

# The awk programs live in files next to the artefacts.
cat > "$OUT/llvm_frames.awk" <<'AWK'
# llvm-symbolizer output: a function line and a file:line:col line per frame, then a blank line per
# address. Prints "idx<TAB>frame<TAB>function<TAB>file<TAB>line".
BEGIN { idx = 0; fr = 0; pend = 0 }
/^$/ { idx++; fr = 0; pend = 0; next }
pend == 0 { fname = $0; pend = 1; next }
{
    pend = 0
    n = split($0, p, ":")
    file = p[1]
    for (k = 2; k < n - 1; k++) file = file ":" p[k]
    print idx "\t" fr "\t" fname "\t" file "\t" p[n - 1]
    fr++
}
AWK

cat > "$OUT/compare.awk" <<'AWK'
# Frame-by-frame comparison. FNR == NR reads dwarf_tool's frames (first file), the rest is llvm's.
# Keys are "address index, frame index". A llvm frame with line 0 has no line information: its
# name comes from the ELF symbol table, so dwarf_tool should say unknown there too. Frames with line
# information must agree on file:line and on function. llvm names a function from the ELF symbol
# table when the DWARF has no linkage name (Blood's DWARF has none), so two symbol spellings are
# recognised as the same function and counted apart from exact matches:
#   NAME.llvm.N       LLVM's suffix on local symbols (Rust, after LTO)
#   blood$PKG_NAME$HASH  the Blood symbol for NAME (design.md: blood$pkg_ns.fn$hash)
BEGIN { FS = "\\t" }
function strip_llvm(n) { if (match(n, /\.llvm\.[0-9]+$/)) return substr(n, 1, RSTART - 1); return n }
function blood_name(n,  x, k) {
    if (substr(n, 1, 6) != "blood$") return ""
    x = substr(n, 7)
    k = match(x, /\$[0-9a-f]+$/)
    if (k) x = substr(x, 1, k - 1)
    k = match(x, /_[0-9a-f]{16,}$/)
    if (k) x = substr(x, 1, k - 1)
    return x
}
function blood_match(ours, n,  x, lx, lo) {
    x = blood_name(n)
    if (x == "") return 0
    if (x == ours) return 1
    lx = length(x); lo = length(ours)
    return (lx > lo && substr(x, lx - lo + 1) == ours && substr(x, lx - lo, 1) == "_")
}
FNR == NR { k = $1 SUBSEP $2; of[k] = $3; ol[k] = $4 ":" $5; ln[k] = $5; next }
{
    k = $1 SUBSEP $2
    lk[k] = 1
    seen[$1] = 1
    if (!(k in of)) { missing++; next }
    if ($5 == 0) {
        nodwarf++
        if (ln[k] == 0) nodwarf_ok++
        else if (nn < 10) { nn++; nmis[nn] = "addr " $1 " frame " $2 " llvm=" $4 ":" $5 " ours=" ol[k] }
        if (ln[k] == 0) both[$1] = 1
        next
    }
    total++
    if (of[k] == $3) { fexact++; fok++ }
    else if (strip_llvm($3) == of[k]) { fsuffix++; fok++ }
    else if (blood_match(of[k], $3)) { fblood++; fok++ }
    else if (nf < 12) { nf++; fmis[nf] = "addr " $1 " frame " $2 " llvm=" $3 " ours=" of[k] }
    if (ol[k] == $4 ":" $5) lok++
    else if (nl < 12) { nl++; lmis[nl] = "addr " $1 " frame " $2 " llvm=" $4 ":" $5 " ours=" ol[k] }
    if (ol[k] == $4 ":" $5 && (of[k] == $3 || strip_llvm($3) == of[k] || blood_match(of[k], $3))) both[$1] = 1
}
END {
    for (k in of) if (!(k in lk)) extra++
    for (a in seen) { addrs++; if (a in both) full++ }
    if (total == 0) { printf "%s: no frames with line information\n", label; exit 3 }
    printf "%s: addresses=%d frames_with_line_info=%d\n", label, addrs, total
    printf "%s: function agree %.2f%% (%d/%d): exact %d, llvm .llvm.N suffix %d, blood symbol %d\n", \
        label, 100 * fok / total, fok, total, fexact + 0, fsuffix + 0, fblood + 0
    printf "%s: file:line agree %.2f%% (%d/%d)\n", label, 100 * lok / total, lok, total
    printf "%s: frames only in llvm: %d, only in dwarf_tool: %d, llvm frames without line info: %d (dwarf_tool unknown too: %d)\n", \
        label, missing + 0, extra + 0, nodwarf + 0, nodwarf_ok + 0
    printf "%s: addresses where every frame agrees: %d of %d\n", label, full + 0, addrs
    for (i = 1; i <= nf; i++) print "  function mismatch: " substr(fmis[i], 1, 240)
    for (i = 1; i <= nl; i++) print "  file:line mismatch: " substr(lmis[i], 1, 240)
    for (i = 1; i <= nn; i++) print "  no-line mismatch: " substr(nmis[i], 1, 240)
    if (total < 200) { printf "%s: only %d frames with line information; too few to judge\n", label, total; exit 3 }
    if (fok / total < 0.99 || lok / total < 0.99) exit 3
}
AWK

WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "dwarf: btrfs space warning is set, not compiling:" >&2
    cat "$WARN" >&2
    exit 1
fi

echo "== build"
clang -g -O2 -gdwarf-4 -o "$OUT/c4.bin" pkg/dwarf_fixture/c/inline.c
clang -g -O2 -gdwarf-5 -o "$OUT/c5.bin" pkg/dwarf_fixture/c/inline.c
rustc -g -O -C force-frame-pointers=yes -o "$OUT/rust.bin" pkg/dwarf_fixture/rust/main.rs
blood build dwarf_fixture.main --release --symbols -o "$OUT/blood.bin"
blood build bh_dwarf_tool.main --release -o "$OUT/dwarf_tool"
TOOL="$OUT/dwarf_tool"

# One directory of section files per binary; a section the binary lacks is simply absent (empty).
extract() {
    local bin=$1 dir=$2 s
    mkdir -p "$dir"
    for s in info abbrev line str line_str str_offsets addr ranges rnglists aranges loclists; do
        llvm-objcopy --dump-section ".debug_$s=$dir/debug_$s" "$bin" 2>/dev/null || true
    done
}

# Function symbols of a binary as "value size name" lines.
functions() {
    llvm-readelf -sW "$1" | awk '$4 == "FUNC" && $3 > 0 && $7 != "UND" { print $2, $3, $8 }'
}

# Oracle addresses: POINTS evenly spaced offsets through every STEP-th function, plus its last byte.
sample_addrs() {
    local step=$1 bin=$2
    functions "$bin" | awk -v s="$step" -v p=12 'NR % s == 0 {
        for (i = 0; i < p; i++) print $1, int($2 * i / p)
        print $1, $2 - 1
    }' | while read -r val off; do
        printf '0x%x\n' $((0x$val + off))
    done
}

# Runs both symbolizers on the addresses in $2 for binary $1 and compares. Output goes to $3.
check_binary() {
    local bin=$1 sec=$2 name=$3 addrs="$OUT/$3.addrs" n
    sample_addrs 1 "$bin" > "$addrs"
    n=$(wc -l < "$addrs")
    "$TOOL" "$sec" "@$addrs" > "$OUT/$name.ours.json"
    jq -r '.results | to_entries[] | .key as $i
        | if (.value.frames | length) == 0 then [$i, 0, "??", "??", 0]
          else (.value.frames | to_entries[] | [$i, .key,
                (if .value.function == "" then "??" else .value.function end),
                (if .value.file == "" then "??" else .value.file end),
                .value.line]) end
        | @tsv' "$OUT/$name.ours.json" > "$OUT/$name.ours.tsv"
    llvm-symbolizer --obj="$bin" --inlining --functions=linkage --no-demangle < "$addrs" > "$OUT/$name.llvm.txt"
    awk -f "$OUT/llvm_frames.awk" "$OUT/$name.llvm.txt" > "$OUT/$name.llvm.tsv"
    awk -v label="$name ($n addresses)" -f "$OUT/compare.awk" "$OUT/$name.ours.tsv" "$OUT/$name.llvm.tsv"
}

echo "== sections"
extract "$OUT/c4.bin" "$OUT/c4.sec"
extract "$OUT/c5.bin" "$OUT/c5.sec"
extract "$OUT/rust.bin" "$OUT/rust.sec"
extract "$OUT/blood.bin" "$OUT/blood.sec"

echo "== oracle (llvm-symbolizer)"
fail=0
check_binary "$OUT/c4.bin" "$OUT/c4.sec" c4 || fail=1
check_binary "$OUT/c5.bin" "$OUT/c5.sec" c5 || fail=1
check_binary "$OUT/rust.bin" "$OUT/rust.sec" rust || fail=1
check_binary "$OUT/blood.bin" "$OUT/blood.sec" blood || fail=1

echo "== performance"
# 10k addresses spread evenly over the Rust binary's .text.
read -r text_addr text_size < <(llvm-readelf -SW "$OUT/rust.bin" | awk '{ for (i = 1; i <= NF; i++) if ($i == ".text") print $(i + 2), $(i + 4) }')
stride=$(( (0x$text_size) / 10000 ))
[ "$stride" -ge 1 ] || stride=1
awk -v a=$((0x$text_addr)) -v st="$stride" 'BEGIN { for (i = 0; i < 10000; i++) printf "0x%x\n", a + i * st }' > "$OUT/perf.addrs"
start=$(date +%s%N)
"$TOOL" "$OUT/rust.sec" "@$OUT/perf.addrs" > /dev/null
end=$(date +%s%N)
ms=$(( (end - start) / 1000000 ))
echo "dwarf_tool: load + $(wc -l < "$OUT/perf.addrs") lookups on the Rust binary (stride $stride B): ${ms} ms"
if [ "$ms" -ge 1000 ]; then
    echo "dwarf: lookups took ${ms} ms (limit 1000 ms)" >&2
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    echo "dwarf: FAILED" >&2
    exit 1
fi
echo "dwarf: ok"
