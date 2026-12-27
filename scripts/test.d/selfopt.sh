#!/usr/bin/env bash
# The self-optimization harness, smoke test (docs/self-optimization.md, protocol v2). Run from the repo root in the devshell
# (just test-scripts does). It checks the harness, not the speed of anything:
#   - scripts/selfopt/build makes the working tree's profiling build, with symbols, DWARF and inlined code;
#   - the frozen inputs (main and held-out) exist (made once by scripts/selfopt/inputs) and their sha256s verify;
#   - scripts/selfopt/harness --check passes; a tampered HARNESS sums file, and one with a line removed, are refused;
#   - workload-a passes on that build for both sets against the reference; a wrong build fails the main set (exit 1);
#   - measure-a refuses the wrong build (exit 1, verdict refused, no speed judged) and gives a verdict line for the build
#     against a copy of itself: two byte-identical sides, judged as an A/A pair (never faster or slower).
# measure-c is not run here (about 90 s at N=6); its calibration is in docs/self-optimization.md.
# Artefacts are under out/selfopt/test/. Exits non-zero on any failure.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
T=out/selfopt/test
rm -rf "$T" && mkdir -p "$T"
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "selfopt: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }

# 1. The profiling build and its check (scripts/selfopt/build exits non-zero when the check fails).
BIN=$ROOT_DIR/$T/bloodhound
if scripts/selfopt/build "$BIN" > "$T/build.log" 2>&1; then
    ok "build: $(grep -o '[0-9]* FUNC symbols, [0-9]* inlined subroutines' "$T/build.log" | tail -n 1)"
else
    bad "build: see $T/build.log"; cat "$T/build.log" >&2; exit 1
fi

# 2. The frozen inputs: made if absent, verified if present.
if scripts/selfopt/inputs > "$T/inputs.log" 2>&1; then
    ok "inputs: $(tail -n 1 "$T/inputs.log")"
else
    bad "inputs: see $T/inputs.log"; cat "$T/inputs.log" >&2; exit 1
fi
scripts/selfopt/inputs --check > "$T/inputs-check.log" 2>&1 && ok "inputs: $(tail -n 1 "$T/inputs-check.log")" || bad "inputs: sha256 check failed"

# 3. The harness pin: it matches, and a changed or short sums file is refused.
scripts/selfopt/harness --check > "$T/harness.log" 2>&1 && ok "harness: $(tail -n 1 "$T/harness.log")" || bad "harness: does not match HARNESS.sha256"
sed '1s/^[0-9a-f]\{64\}/0000000000000000000000000000000000000000000000000000000000000000/' scripts/selfopt/HARNESS.sha256 > "$T/tampered.sha256"
if scripts/selfopt/harness --check "$T/tampered.sha256" > /dev/null 2>&1; then bad "harness: a tampered sums file passed"; else ok "harness: a tampered sums file is refused"; fi
sed '1d' scripts/selfopt/HARNESS.sha256 > "$T/short.sha256"
if scripts/selfopt/harness --check "$T/short.sha256" > /dev/null 2>&1; then bad "harness: a sums file with a line missing passed"; else ok "harness: a sums file with a line missing is refused"; fi

# 4. Workload A passes on the build for both sets; a wrong build fails the main set.
for set in main heldout; do
    if SELFOPT_KEEP=0 scripts/selfopt/workload-a "$BIN" "$set" > "$T/workload-a-$set.log" 2>&1; then
        ok "workload-a: passes on the build, $set set ($(grep -c ' ok (' "$T/workload-a-$set.log") inputs match the reference)"
    else
        bad "workload-a: fails on the build, $set set"; cat "$T/workload-a-$set.log" >&2
    fi
done
# A wrong build: its top drops the first row, so the top-3 functions differ from the reference.
printf '%s\n' '#!/usr/bin/env bash' "R=$BIN" 'if [ "$1" = top ]; then "$R" "$@" | jq -c ".rows |= .[1:]"; else exec "$R" "$@"; fi' > "$T/wrong-bin"
chmod +x "$T/wrong-bin"
if scripts/selfopt/workload-a "$ROOT_DIR/$T/wrong-bin" main > "$T/wrong-workload.log" 2>&1; then
    bad "workload-a: passed a wrong build"
else
    rc=$?
    if (( rc == 1 )) && grep -q 'top-3 functions' "$T/wrong-workload.log"; then
        ok "workload-a: a wrong build fails (exit 1, top-3 named)"
    else
        bad "workload-a: wrong build exit $rc without the top-3 message"
    fi
fi

# 5. measure-a: the wrong build is refused (bench refuses its non-zero exits); the build against itself gets a verdict line.
rc=0
scripts/selfopt/measure-a "$BIN" "$T/wrong-bin" 6 > "$T/measure-refused.json" 2> "$T/measure-refused.err" || rc=$?
if (( rc == 1 )) && jq -e '.verdict == "refused" and .refused == true' "$T/measure-refused.json" > /dev/null 2>&1; then
    ok "measure-a: refuses the wrong build (exit 1)"
else
    bad "measure-a: wrong build not refused (exit $rc): $(head -c 300 "$T/measure-refused.json") $(head -c 300 "$T/measure-refused.err")"
fi
rc=0
cp "$BIN" "$T/bloodhound-copy" && chmod 755 "$T/bloodhound-copy"
scripts/selfopt/measure-a "$BIN" "$T/bloodhound-copy" 6 > "$T/measure.json" 2> "$T/measure.err" || rc=$?
if (( rc == 0 )) && jq -e '.lane == "A" and (.verdict.combined == "same" or .verdict.combined == "inconclusive") and .keep == false' "$T/measure.json" > /dev/null 2>&1; then
    ok "measure-a: a build against its copy is not faster or slower (main, heldout, combined): $(jq -c '{ratio, noise_floor_pct, verdict}' "$T/measure.json")"
else
    bad "measure-a: no verdict line on the build (exit $rc): $(head -c 300 "$T/measure.json") $(head -c 300 "$T/measure.err")"
fi

if (( fails != 0 )); then
    echo "selfopt: FAILED" >&2
    exit 1
fi
echo "selfopt: ok"
