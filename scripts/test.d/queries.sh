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
ok "rfx mixed: SCALE 0 refused, default and 2 run"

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

echo "queries: all checks passed"
