#!/usr/bin/env bash
# bloodhound lines checks (docs/tables.md, "Query output: lines"): the per-line self counts of one function, on bfx's
# spin (one statement dominates: its line 74 is the LCG step, line 73 the loop). Checks the sums (the self lines add to
# the self count; call_site and inlined_own each add to the inlined count; the pcs add to pc_count), the bases, the
# order, the -n cut, source text, call-site attribution on the caller hot_spin (spin is inlined there), the usage errors,
# a perf + llvm-symbolizer oracle (cycles:u, as bloodhound samples; cpu-clock:u where the PMU is absent), and, when
# present, read-only W4 checks on the prover kernel (sssp.blood:174). Exits non-zero on the first failure.
# Artefacts go under out/lines/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "lines: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "lines: FAIL: $*" >&2; exit 1; }
ok() { echo "lines: ok: $*"; }

T=out/lines
rm -rf "$T"
mkdir -p "$T/runs" out/bin out/fixtures
blood build bfx.main --release --symbols -o out/fixtures/bfx >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
BH=$PWD/out/bin/bloodhound
BFX=$PWD/out/fixtures/bfx
PERF="nix shell nixpkgs#linuxPackages.perf nixpkgs#python3 -c"

# The sampling event: bloodhound takes cycles:u when the PMU is there, else cpu-clock:u; the oracle records the same.
EV=cycles:u
FLAG=""
if ! $PERF perf record -q -e cycles:u -o "$T/probe.data" -- true >/dev/null 2>&1; then
    EV=cpu-clock:u
    FLAG=--cpu-clock
fi
echo "lines: event $EV"

# One bfx hot run under bloodhound (perf tier), and its perf twin.
"$BH" run --out "$T/runs" --quiet $FLAG -- "$BFX" hot >/dev/null
RUN=$T/runs/$(cat "$T/runs/last")
"$BH" lines "$RUN" bfx.spin -n 0 > "$T/spin.json" || fail "lines bfx.spin"
"$BH" top "$RUN" --kind function --by self -n 400 > "$T/top.json"
ok "run $RUN"

# The sums, bases and order of the self lines of bfx.spin.
jq -e '
  ([.lines[].self_count] | add) == .self_count
  and ([.lines[].call_site_count] | add) == .inlined_count
  and ([.lines[].inlined_own_count] | add) == .inlined_count
  and ([.pcs[].count] | add) == .pc_count
  and (.self_count > 0)
  and (.self_of_kind_pct == (.self_count * 100 / .kind_total))
  and (.bases.self_pct == "self_count")
  and ((.pcs | map(.addr)) as $a | ($a | sort) == $a)
  and (.lines[0].line == 74)
  and (.lines[0].source | test("black_box"))
  and (.lines[0].self_pct > 70)
' "$T/spin.json" >/dev/null || fail "sums, bases or the dominant line in bfx.spin: $(cat "$T/spin.json" | head -c 600)"
ok "sums and bases: self lines add to $(jq .self_count "$T/spin.json") samples; line 74 is $(jq -r '.lines[0].self_pct' "$T/spin.json" | cut -c1-5)% of them"

# bfx.spin's self row in top is the same count (its share of the kind's total, the same base).
jq -e --slurpfile s "$T/spin.json" '
  (.rows[] | select(.name == "bfx.spin") | .value) as $v
  | (($v - $s[0].self_of_kind_pct) | fabs) < 0.000001
' "$T/top.json" >/dev/null || fail "top's bfx.spin self share differs from lines' self_of_kind_pct"
ok "top's bfx.spin self share agrees with lines' self_of_kind_pct"

# -n cuts the lines, keeps the total, and the cut is the heaviest.
"$BH" lines "$RUN" bfx.spin -n 1 > "$T/spin1.json"
jq -e '(.lines | length) == 1' "$T/spin1.json" >/dev/null \
    || fail "-n 1 keeps one line"
jq -e --slurpfile a "$T/spin.json" '.lines[0].line == $a[0].lines[0].line and .lines_total == $a[0].lines_total' "$T/spin1.json" >/dev/null \
    || fail "-n 1 is not the heaviest line of -n 0"
ok "-n keeps the heaviest lines and the total"

# The caller: spin is inlined into bfx.hot_spin, so hot_spin's lines hold the call site (line 81) and spin's own lines.
"$BH" lines "$RUN" bfx.hot_spin -n 0 > "$T/hot_spin.json"
jq -e '
  .self_count == 0
  and .inlined_count > 0
  and ([.lines[].call_site_count] | add) == .inlined_count
  and ([.lines[].inlined_own_count] | add) == .inlined_count
  and (.lines[] | select(.line == 81) | .call_site_count) > 0
  and (.lines[] | select(.line == 74) | .inlined_own_count) > 0
  and (.pcs | length) > 0
' "$T/hot_spin.json" >/dev/null || fail "call-site and own-line attribution in bfx.hot_spin: $(head -c 600 "$T/hot_spin.json")"
ok "call sites: hot_spin's call_site at line 81 and its inlined_own at spin's line 74"

# Usage and absence: an unknown function exits 1, a missing operand exits 2.
set +e
"$BH" lines "$RUN" no.such.fn >/dev/null 2>"$T/err.txt"; st=$?
"$BH" lines "$RUN" >/dev/null 2>&1; st2=$?
set -e
[ "$st" -eq 1 ] || fail "an unknown function exits $st, not 1"
[ "$st2" -eq 2 ] || fail "a missing FUNCTION exits $st2, not 2"
grep -q "no samples of no.such.fn" "$T/err.txt" || fail "the unknown-function message: $(cat "$T/err.txt")"
ok "unknown function exits 1; missing operand exits 2"

# The perf oracle: the same binary under perf, its innermost source line per sample, against bloodhound's shares.
$PERF perf record -q -e "$EV" -F 999 -o "$T/perf.data" -- "$BFX" hot >/dev/null 2>&1 \
    || fail "perf record ($EV) failed"
LLVM_SYMBOLIZER=$(command -v llvm-symbolizer) LLVM_READELF=$(command -v llvm-readelf) \
    $PERF python3 -I scripts/test.d/lines_oracle.py "$T/perf.data" "$BFX" "$T/spin.json" > "$T/oracle.json" \
    || fail "the perf oracle disagrees: $(cat "$T/oracle.json" 2>/dev/null | head -c 400)"
ok "perf oracle ($EV): $(jq -c '{perf_spin_leaves, bloodhound_self_count}' "$T/oracle.json"); shares (tolerance 12 points): $(jq -c '[.rows[] | {line, perf_pct, bloodhound_pct}]' "$T/oracle.json" | head -c 300)"

# W4 (read only, when present): the prover kernel's diff_bounds_spfa_with_adj, sssp.blood:174.
W4=$(ls -d "$HOME"/.cache/bloodhound/bloodc/runs/w4/w4-trace-r1-* 2>/dev/null | head -1 || true)
if [ -n "$W4" ] && [ -d "$W4/tables" ]; then
    "$BH" lines "$W4" blood.prove.diff_bounds_spfa_with_adj -n 0 > "$T/w4.json"
    jq -e '
      ([.lines[].self_count] | add) == .self_count
      and ([.lines[].call_site_count] | add) == .inlined_count
      and ([.lines[].inlined_own_count] | add) == .inlined_count
      and ([.pcs[].count] | add) == .pc_count
      and (.lines[0].file | endswith("sssp.blood"))
      and (.lines[0].line == 174)
    ' "$T/w4.json" >/dev/null || fail "W4 sums or the dominant line: $(head -c 400 "$T/w4.json")"
    ok "W4 $(basename "$W4"): line 174 is $(jq -r '.lines[0].self_count' "$T/w4.json") of $(jq -r .self_count "$T/w4.json") self samples ($(jq -r '.lines[0].self_pct' "$T/w4.json" | cut -c1-5)%)"
else
    echo "lines: W4 run absent under ~/.cache/bloodhound/bloodc/runs/w4; skipped"
fi

echo "lines: ok"
