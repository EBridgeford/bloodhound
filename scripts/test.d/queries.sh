#!/usr/bin/env bash
# Query and output checks for the queries piece: seal's run-directory and --binaries handling, hist's kind.name and
# listing, runs/last's newline, top --kind fault and --stacks, the attach phase in report and hist, and the mixed
# scale of the fixtures. Runs rfx mixed under bloodhound (perf tier, unprivileged) and reads the run directories.
# Exits non-zero on the first failure. Artefacts go under out/queries/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "queries: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "queries: FAIL: $*" >&2; exit 1; }
ok() { echo "queries: ok: $*"; }

T=out/queries
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound
RFX=out/fixtures/rfx

# 1. rfx mixed takes an optional SCALE: 0 is refused, the default still runs, and SCALE 2 runs.
if "$RFX" mixed 0 2>"$T/mixed0.err"; then fail "rfx mixed 0 was accepted"; fi
grep -q "SCALE must be at least 1" "$T/mixed0.err" || fail "rfx mixed 0: no refusal text"
"$RFX" mixed >/dev/null || fail "rfx mixed (default) failed"
"$RFX" mixed 2 >/dev/null || fail "rfx mixed 2 failed"
ok "rfx mixed: SCALE 0 refused, default and 2 run (bfx mixed has no SCALE yet: see the piece's requests)"

# 2. One observed run kept with its capture, so seal can be checked against it.
"$BH" run --quiet --label qmix --keep-raw --out "$T/runs" -- "$RFX" mixed > /dev/null 2>"$T/run.err" || fail "run rfx mixed (see $T/run.err)"
ID=$(cat "$T/runs/last")
RUN="$T/runs/$ID"
[ -f "$RUN/manifest.json" ] || fail "no manifest in $RUN"
[ -f "$RUN/capture/run.json" ] || fail "run --keep-raw kept no capture/run.json"

# 3. runs/last ends with a newline, and the id is the only line.
[ "$(tail -c 1 "$T/runs/last" | od -An -c | tr -d ' ')" = '\n' ] || fail "runs/last has no trailing newline"
[ "$(wc -l < "$T/runs/last")" = 1 ] || fail "runs/last is not one line"
ok "runs/last: one id line with a trailing newline"

# 4. hist: the kind.name form, the name with --kind, and the listing with no name.
A=$("$BH" hist "$RUN" phase.target) || fail "hist RUN phase.target"
B=$("$BH" hist "$RUN" target --kind phase) || fail "hist RUN target --kind phase"
[ "$A" = "$B" ] || fail "hist phase.target and target --kind phase differ"
C=$("$BH" hist "$RUN" phase.target --kind phase) || fail "hist RUN phase.target --kind phase"
[ "$A" = "$C" ] || fail "hist with the matching --kind differs"
echo "$A" | jq -e '.kind == "phase" and .name == "target" and .count >= 1' >/dev/null || fail "hist phase.target fields: $A"
"$BH" hist "$RUN" phase.target --kind syscall >/dev/null 2>&1 && fail "hist phase.target --kind syscall was accepted"
L=$("$BH" hist "$RUN") || fail "hist RUN (listing)"
echo "$L" | jq -e '.sketches | any(.kind == "phase" and .name == "target")' >/dev/null || fail "hist listing has no phase.target: $L"
echo "$L" | jq -e '.sketches | all(.file | endswith(".kll"))' >/dev/null || fail "hist listing: a non-sketch file"
ok "hist: kind.name, name --kind, the mismatched --kind refusal, and the listing"

# 5. seal: a run directory with its capture/ kept seals the capture; without the capture it says so.
S=$("$BH" seal "$RUN" --out "$T/resealed" 2>"$T/seal.err") || { cat "$T/seal.err" >&2; fail "seal of a run directory with its capture"; }
[ -f "$T/resealed/last" ] || fail "seal wrote no runs/last under --out"
ok "seal RUN_DIR seals its kept capture/"
mv "$RUN/capture" "$T/capture-moved"
if "$BH" seal "$RUN" --out "$T/resealed" 2>"$T/seal-nocap.err"; then fail "seal of a run directory without capture/ was accepted"; fi
grep -q "seal takes the capture/ directory" "$T/seal-nocap.err" || fail "seal without capture/: wrong message: $(cat "$T/seal-nocap.err")"
mv "$T/capture-moved" "$RUN/capture"
ok "seal RUN_DIR without capture/ says that seal takes the capture/ directory"

# 6. The attach phase: the wait for the collector's sessions is its own phase, between setup and target.
P=$("$BH" hist "$RUN" phase.attach) || fail "hist RUN phase.attach (the attach phase)"
echo "$P" | jq -e '.kind == "phase" and .name == "attach" and .count >= 1' >/dev/null || fail "hist phase.attach fields: $P"
ok "attach phase: hist phase.attach"

# 7. top --kind fault: the page-faulting functions of a run kept with --fault-stacks; a run without them is refused.
F="$T/runs-fault"
"$BH" run --quiet --fault-stacks --label qfault --out "$F" -- "$RFX" mixed > /dev/null 2>"$T/fault-run.err" || fail "run --fault-stacks rfx mixed"
FRUN="$F/$(cat "$F/last")"
FT=$("$BH" top "$FRUN" --kind fault -n 5) || fail "top --kind fault"
echo "$FT" | jq -e '.kind == "fault" and (.rows | length) >= 1 and (.rows | all(.metric == "faults" and .value >= 1))' >/dev/null || fail "top --kind fault rows: $FT"
echo "$FT" | jq -e '.rows | all(.rank > 0 and .function_id >= 0)' >/dev/null || fail "top --kind fault ranks: $FT"
ok "top --kind fault: $(echo "$FT" | jq -r '.rows[0] | "\(.name) \(.value) faults"')"
if "$BH" top "$RUN" --kind fault >/dev/null 2>"$T/nofault.err"; then fail "top --kind fault on a run without fault stacks was accepted"; fi
grep -q "run --fault-stacks" "$T/nofault.err" || fail "top --kind fault: no hint: $(cat "$T/nofault.err")"
ok "top --kind fault refuses a run without fault stacks, with the hint"

# 8. top --stacks FUNCTION: the heaviest on-CPU stacks of the top function; share and hashes are set; the shares of
# all its stacks never exceed the function's total.
NAME=$("$BH" top "$FRUN" -n 1 | jq -r '.rows[0].name')
S=$("$BH" top "$FRUN" --stacks "$NAME" -n 3) || fail "top --stacks $NAME"
echo "$S" | jq -e '.function == "'"$NAME"'" and .kind == "function" and .total >= 1 and (.stacks | length) >= 1' >/dev/null || fail "top --stacks fields: $S"
echo "$S" | jq -e '.stacks | all(.count >= 1 and .share_pct > 0 and .share_pct <= 100 and (.path | length) >= 1 and .hash >= 0)' >/dev/null || fail "top --stacks rows: $S"
echo "$S" | jq -e '([.stacks[].count] | add) <= .total' >/dev/null || fail "top --stacks: counts exceed the total"
echo "$S" | jq -e '.stacks[0].count >= (.stacks[1:] | map(.count) | max // 0)' >/dev/null || fail "top --stacks: not heaviest first"
ok "top --stacks $NAME: heaviest first, shares and names set"
if "$BH" top "$FRUN" --stacks no_such_function >/dev/null 2>&1; then fail "top --stacks of an unknown function was accepted"; fi
ok "top --stacks refuses an unknown function"

# 9. seal --binaries: a capture records each mapped binary (build-id, content hash); a binary moved away is refused
# without --binaries and sealed from its new place with it (same build-id or content); a missing one is still refused.
MV="$T/moved"
mkdir -p "$T/store" "$T/elsewhere" "$T/empty"
cp -p "$RFX" "$T/store/rfx"
"$BH" run --quiet --label qmv --keep-raw --out "$MV" -- "$T/store/rfx" mixed > /dev/null 2>"$T/mv-run.err" || fail "run of the copied rfx (see $T/mv-run.err)"
MVRUN="$MV/$(cat "$MV/last")"
MVCAP="$MVRUN/capture"
[ -f "$MVCAP/binaries.txt" ] || fail "no capture/binaries.txt"
grep -q "^bin " "$MVCAP/binaries.txt" || fail "binaries.txt has no bin lines"
grep -q "$T/store/rfx" "$MVCAP/binaries.txt" || fail "binaries.txt does not name the target's path"
grep -Eq ' xxh64:[0-9a-f]{16} ' "$MVCAP/binaries.txt" || fail "binaries.txt has no content hash: $(cat "$MVCAP/binaries.txt")"
ok "capture/binaries.txt records the target by build-id and content hash"
mv "$T/store/rfx" "$T/store/rfx.gone"
if "$BH" seal "$MVCAP" --out "$T/mvout" 2>"$T/mv-gone.err"; then fail "seal of a capture whose binary moved was accepted without --binaries"; fi
grep -q "is gone" "$T/mv-gone.err" || fail "moved binary: wrong refusal: $(cat "$T/mv-gone.err")"
if "$BH" seal "$MVCAP" --out "$T/mvout" --binaries "$T/empty" 2>/dev/null; then fail "seal with an empty --binaries was accepted"; fi
ok "seal refuses a moved binary without --binaries, and with a directory that does not hold it"
cp -p "$RFX" "$T/elsewhere/rfx-moved"
"$BH" seal "$MVCAP" --out "$T/mvout" --binaries "$T/elsewhere" > "$T/mvout.json" 2>"$T/mv-found.err" || { cat "$T/mv-found.err" >&2; fail "seal --binaries of the moved binary"; }
jq -e '.functions | length >= 1' "$T/mvout.json" >/dev/null 2>&1 || jq -e '.run.id != null' "$T/mvout.json" >/dev/null || fail "seal --binaries printed no summary"
grep -q "was found at $T/elsewhere/rfx-moved" "$T/mv-found.err" || fail "seal --binaries: no note about the name it was found under: $(cat "$T/mv-found.err")"
ok "seal --binaries finds the moved binary by its recorded hash, and says which name its module takes"

echo "queries: all checks passed"
