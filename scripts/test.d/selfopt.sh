#!/usr/bin/env bash
# The self-optimization harness, smoke test (docs/self-optimization.md). Run from the repo root in the devshell
# (just test-scripts does). It checks the harness, not the speed of anything. The fresh-worktree check is of HEAD, so
# commit the pin (scripts/selfopt/inputs.pin) and the scripts before it runs. It checks:
#   - scripts/selfopt/build makes the working tree's profiling build, with symbols, DWARF and inlined code;
#   - the frozen inputs (in the shared cache, pinned by scripts/selfopt/inputs.pin) verify and are read-only, here and in a
#     fresh worktree of HEAD (the same pin, the same bytes); scripts/pinned-bloodhound there gives the same shared observer;
#   - in a copy of the shared inputs, a changed file, an added file and a tampered pin are refused by inputs --check, and
#     creating the inputs again is refused (in the copy, and in the real cache, which is not written);
#   - workload-a passes on that build for both sets against the reference; a wrong build fails the main set (exit 1);
#   - measure-a refuses the wrong build (exit 1, status refused), and prints the facts of the build against a copy of
#     itself (N=6): the same code, the A/A noise floor, and each metric's facts in both sessions (no judgement).
# measure-c is not run here. Artefacts are under out/selfopt/test/. Exits non-zero on any failure.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
T=out/selfopt/test
FRESH=$ROOT_DIR/$T/fresh
cleanup() {
    git worktree remove --force "$FRESH" > /dev/null 2>&1 || true
    git worktree prune > /dev/null 2>&1 || true
}
cleanup
rm -rf "$T" && mkdir -p "$T"
trap cleanup EXIT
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

# 2. The frozen inputs: shared, pinned, verified, read-only.
IN=$(source scripts/selfopt/common.sh && echo "$SELFOPT_IN")
PIN=$(tr -d '[:space:]' < scripts/selfopt/inputs.pin)
if scripts/selfopt/inputs --check > "$T/inputs-check.log" 2>&1; then
    ok "inputs: $(tail -n 1 "$T/inputs-check.log")"
else
    bad "inputs: check failed: $(cat "$T/inputs-check.log")"
fi
if [[ -d $IN ]] && ! touch "$IN/.probe" 2> /dev/null && [[ ! -w $IN/MANIFEST && ! -w $IN/reference.json && ! -w $IN ]]; then
    ok "read-only: $IN and its files refuse writes"
else
    rm -f "$IN/.probe"; bad "read-only: $IN accepts a write"
fi

# 3. The pin in a fresh worktree of HEAD (the committed pin names the same bytes); the observer is the same shared binary.
git worktree add --detach --quiet "$FRESH" HEAD
if (cd "$FRESH" && scripts/selfopt/inputs --check > "$ROOT_DIR/$T/fresh-inputs.log" 2>&1); then
    ok "fresh worktree of HEAD: $(tail -n 1 "$ROOT_DIR/$T/fresh-inputs.log")"
else
    bad "fresh worktree of HEAD does not verify (commit scripts/selfopt/inputs.pin first): $(cat "$ROOT_DIR/$T/fresh-inputs.log" 2> /dev/null)"
fi
OBS=$(scripts/pinned-bloodhound)
OBS_FRESH=$(cd "$FRESH" && scripts/pinned-bloodhound)
if [[ -x $OBS && $OBS == "$OBS_FRESH" ]]; then
    ok "pinned observer: the same shared binary from the fresh worktree ($OBS)"
else
    bad "pinned observer: $OBS against $OBS_FRESH"
fi

# 4. A copy of the shared inputs: a change, an addition and a tampered pin are refused; creating again is refused.
C=$ROOT_DIR/$T/cache
copy() { rm -rf "$C" && mkdir -p "$C/inputs" && cp -r --reflink=auto "$IN" "$C/inputs/$PIN" && chmod -R u+w "$C/inputs/$PIN"; }
copy
if env SELFOPT_CACHE="$C" scripts/selfopt/inputs --check > /dev/null 2>&1; then
    ok "copy: verifies before any change"
else
    bad "copy: does not verify before any change"
fi
printf 'x' >> "$C/inputs/$PIN/reference.json"
if env SELFOPT_CACHE="$C" scripts/selfopt/inputs --check > "$T/tamper-inputs.log" 2>&1; then
    bad "inputs: a changed file passed"
else
    ok "inputs: a changed file is refused ($(head -n 1 "$T/tamper-inputs.log"))"
fi
copy
touch "$C/inputs/$PIN/extra"
if env SELFOPT_CACHE="$C" scripts/selfopt/inputs --check > "$T/added-inputs.log" 2>&1; then
    bad "inputs: an added file passed"
else
    ok "inputs: an added file is refused ($(head -n 1 "$T/added-inputs.log"))"
fi
copy
printf '%064d\n' 0 > "$T/tampered.pin"
if env SELFOPT_CACHE="$C" SELFOPT_PIN="$ROOT_DIR/$T/tampered.pin" scripts/selfopt/inputs --check > "$T/tampered-pin.log" 2>&1; then
    bad "inputs: a tampered pin passed"
else
    ok "inputs: a tampered pin is refused ($(head -n 1 "$T/tampered-pin.log"))"
fi
if env SELFOPT_CACHE="$C" scripts/selfopt/inputs > "$T/recreate-copy.log" 2>&1; then
    bad "inputs: creating again (in the copy) was not refused"
else
    grep -q 'creating again is refused' "$T/recreate-copy.log" && ok "inputs: creating again is refused (in the copy)" || bad "inputs: refused in the copy, but not for the reason: $(cat "$T/recreate-copy.log")"
fi
if scripts/selfopt/inputs > "$T/recreate.log" 2>&1; then
    bad "inputs: creating again (the real cache) was not refused"
else
    grep -q 'creating again is refused' "$T/recreate.log" && ok "inputs: creating again is refused (the real cache, not written)" || bad "inputs: refused for another reason: $(cat "$T/recreate.log")"
fi
rm -rf "$C"

# 5. Workload A passes on the build for both sets; a wrong build fails the main set.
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
rc=0
scripts/selfopt/workload-a "$ROOT_DIR/$T/wrong-bin" main > "$T/wrong-workload.log" 2>&1 || rc=$?
if (( rc == 1 )) && grep -q 'top-3 functions' "$T/wrong-workload.log"; then
    ok "workload-a: a wrong build fails (exit 1, top-3 named)"
else
    bad "workload-a: wrong build exit $rc without the top-3 message"
fi

# 6. measure-a: the wrong build is refused; the build against a copy of itself prints its facts.
rc=0
scripts/selfopt/measure-a "$BIN" "$T/wrong-bin" 6 > "$T/measure-refused.json" 2> "$T/measure-refused.err" || rc=$?
if (( rc == 1 )) && jq -e '.status == "refused" and .lane == "A"' "$T/measure-refused.json" > /dev/null 2>&1; then
    ok "measure-a: refuses the wrong build (exit 1)"
else
    bad "measure-a: wrong build not refused (exit $rc): $(head -c 300 "$T/measure-refused.json") $(head -c 300 "$T/measure-refused.err")"
fi
rc=0
cp "$BIN" "$T/bloodhound-copy" && chmod 755 "$T/bloodhound-copy"
scripts/selfopt/measure-a "$BIN" "$T/bloodhound-copy" 6 > "$T/measure.json" 2> "$T/measure.err" || rc=$?
if (( rc == 0 )) && jq -e '.schema == "bloodhound.measure.facts.v1" and .lane == "A" and .n == 6 and .same_code == true and .identical == true
    and .noise_floor.main.target_wall_ns.rounds == 6 and (.metrics.target_wall_ns.main.ratio_ci | length) == 2
    and (.metrics.target_wall_ns.main.n_base == 6) and (.metrics.target_wall_ns.heldout.n_current == 6)
    and (has("keep") | not) and (has("verdict") | not)' "$T/measure.json" > /dev/null 2>&1; then
    ok "measure-a: the facts of a build against its copy: same code, the A/A floor (target_wall_ns $(jq -c .noise_floor.main.target_wall_ns.ratio_ci "$T/measure.json")), main and held-out facts per metric, no keep: $(jq -c '.metrics.target_wall_ns.main | {time_ratio, ratio_ci, ratio_basis}' "$T/measure.json")"
else
    bad "measure-a: the facts line is not as expected (exit $rc): $(head -c 300 "$T/measure.json") $(head -c 300 "$T/measure.err")"
fi

if (( fails != 0 )); then
    echo "selfopt: FAILED" >&2
    exit 1
fi
echo "selfopt: ok"
