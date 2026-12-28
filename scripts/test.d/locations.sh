#!/usr/bin/env bash
# Source lines of inlined code, end to end: every sampled pc of bloodhound's own release build is symbolized by
# bh_dwarf_tool and by llvm-symbolizer --inlining. Where llvm has a line, ours must be the same file:line and not
# approximate; where llvm has line 0, ours is either 0 too, or approximate (line_approx true) with a line.
# Outputs under out/locations/. Run from the repo root in the devshell (just test-scripts does this).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "locations: btrfs space warning is set, not compiling:" >&2
    cat "$WARN" >&2
    exit 1
fi

O=out/locations
rm -rf "$O"
mkdir -p "$O"
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

BH=$ROOT/out/bin/bloodhound
blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$O/build-bloodhound.log" 2>&1 || { cat "$O/build-bloodhound.log"; exit 1; }
blood build bh_dwarf_tool.main --release -o "$O/dwarf_tool" > "$O/build-dwarf_tool.log" 2>&1 || { cat "$O/build-dwarf_tool.log"; exit 1; }

# --- line-0 inline cases against llvm-symbolizer ----------------------------------------------------------
cat > "$O/llvm_frames.awk" <<'AWK'
# llvm-symbolizer output: a function line and a file:line:col line per frame, then a blank line per address.
# Prints "idx<TAB>frame<TAB>function<TAB>file<TAB>line".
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

# ours.tsv: idx, frame, file, line, line_approx. llvm.tsv: idx, frame, function, file, line.
cat > "$O/inline.awk" <<'AWK'
BEGIN { FS = "\t"; bad = 0 }
FNR == NR { ofile[$1 SUBSEP $2] = $3; oline[$1 SUBSEP $2] = $4 + 0; oappr[$1 SUBSEP $2] = $5; ours++; next }
{
    key = $1 SUBSEP $2
    llvm++
    if (!(key in oline)) {
        # llvm names a frame with no line (a symbol only, no DWARF): ours may have none either
        if (($5 + 0) == 0) { noline++; next }
        missing++; if (missing <= 5) print "missing frame: addr " $1 " frame " $2 " llvm " $4 ":" $5; next
    }
    if (($5 + 0) != 0) {
        nonzero++
        if (oline[key] == $5 + 0 && ofile[key] == $4 && oappr[key] == "false") agree++
        else { bad++; if (bad <= 10) print "line mismatch: addr " $1 " frame " $2 " llvm " $4 ":" $5 " ours " ofile[key] ":" oline[key] " approx " oappr[key] }
    } else {
        zero++
        if (oline[key] != 0 && oappr[key] == "true") approx++
        else if (oline[key] == 0) none++
        else { bad++; if (bad <= 10) print "unflagged line where llvm has 0: addr " $1 " frame " $2 " ours " ofile[key] ":" oline[key] }
    }
}
END {
    printf "frames: llvm %d, ours %d; llvm has a line %d (agree %d); llvm has line 0 %d: approximate here %d, no line in either %d\n", llvm, ours, nonzero, agree, zero, approx, none
    printf "frames with no line in llvm and none here: %d; missing %d, bad %d\n", noline + 0, missing + 0, bad + 0
    exit (bad + missing > 0)
}
AWK

# The sample: 12 evenly spaced pcs in every fifth function, plus its last byte.
llvm-readelf -sW "$BH" | awk '$4 == "FUNC" && $3 > 0 && $7 != "UND" { print $2, $3 }' > "$O/funcs.txt"
awk 'NR % 5 == 0 { for (i = 0; i < 12; i++) print $1, int($2 * i / 12); print $1, $2 - 1 }' "$O/funcs.txt" \
    | while read -r val off; do printf '0x%x\n' $((0x$val + off)); done > "$O/addrs"
echo "sampled $(wc -l < "$O/addrs") addresses of $(wc -l < "$O/funcs.txt") functions"

mkdir -p "$O/bh.sec"
for s in info abbrev line str line_str str_offsets addr ranges rnglists aranges loclists; do
    llvm-objcopy --dump-section ".debug_$s=$O/bh.sec/debug_$s" "$BH" 2>/dev/null || true
done
"$O/dwarf_tool" "$O/bh.sec" "@$O/addrs" > "$O/ours.json"
jq -r '.results | to_entries[] | .key as $i | (.value.frames | to_entries[])
    | [$i, .key, (.value.file // ""), (.value.line | tostring), (.value.line_approx | tostring)] | @tsv' "$O/ours.json" > "$O/ours.tsv"
llvm-symbolizer --obj="$BH" --inlining --functions=linkage --no-demangle < "$O/addrs" > "$O/llvm.txt"
awk -f "$O/llvm_frames.awk" "$O/llvm.txt" > "$O/llvm.tsv"
if awk -f "$O/inline.awk" "$O/ours.tsv" "$O/llvm.tsv" > "$O/inline.report"; then
    cat "$O/inline.report"
    grep -q 'approximate here [1-9]' "$O/inline.report" && ok "line 0 inline cases: approximate lines where llvm has line 0, and llvm's lines agree" \
        || bad "no line-0 frame was approximated: the sample has no line-0 case, so the check proves nothing"
else
    cat "$O/inline.report"
    bad "inlined callees' lines disagree with llvm-symbolizer (above)"
fi

[ "$fails" -eq 0 ] && echo "locations: all checks passed" || { echo "locations: FAILED" >&2; exit 1; }
