#!/usr/bin/env bash
# The self-optimization harness, smoke test (docs/self-optimization.md). Run from the repo root in the devshell
# (just test-scripts does). It checks the harness, not the speed of anything:
#   - scripts/selfopt/build makes the working tree's profiling build, with symbols, DWARF and inlined code;
#   - the frozen inputs exist (made once by scripts/selfopt/inputs) and their sha256s verify;
#   - workload-a passes on that build against the reference (row counts and top-3 functions);
#   - a wrong build (a wrapper that drops the first row of every top) fails workload-a (exit 1) and measure-a refuses
#     it (exit 1, verdict refused, no speed judged);
#   - measure-a runs end to end on the build (3 runs per side: it only has to print a verdict line).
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
scripts/selfopt/inputs --check > "$T/inputs-check.log" 2>&1 && ok "inputs: sha256s verify" || bad "inputs: sha256 check failed"

# 3. Workload A passes on the build; a wrong build fails it.
if SELFOPT_KEEP=0 scripts/selfopt/workload-a "$BIN" > "$T/workload-a.log" 2>&1; then
    ok "workload-a: passes on the build ($(grep -c ' ok (' "$T/workload-a.log") inputs match the reference)"
else
    bad "workload-a: fails on the build"; cat "$T/workload-a.log" >&2
fi

# A wrong build: its top drops the first row, so the top-3 functions differ from the reference.
printf '%s\n' '#!/usr/bin/env bash' "R=$BIN" 'if [ "$1" = top ]; then "$R" "$@" | jq -c ".rows |= .[1:]"; else exec "$R" "$@"; fi' > "$T/wrong-bin"
chmod +x "$T/wrong-bin"
if scripts/selfopt/workload-a "$ROOT_DIR/$T/wrong-bin" > "$T/wrong-workload.log" 2>&1; then
    bad "workload-a: passed a wrong build"
else
    rc=$?
    if (( rc == 1 )) && grep -q 'top-3 functions' "$T/wrong-workload.log"; then
        ok "workload-a: a wrong build fails (exit 1, top-3 named)"
    else
        bad "workload-a: wrong build exit $rc without the top-3 message"
    fi
fi

# 4. measure-a: the wrong build is refused; the correct build gets a verdict line.
rc=0
scripts/selfopt/measure-a "$BIN" "$T/wrong-bin" 3 > "$T/measure-refused.json" 2> "$T/measure-refused.err" || rc=$?
if (( rc == 1 )) && jq -e '.verdict == "refused" and .refused == true' "$T/measure-refused.json" > /dev/null 2>&1; then
    ok "measure-a: refuses the wrong build (exit 1)"
else
    bad "measure-a: wrong build not refused (exit $rc): $(head -c 300 "$T/measure-refused.json")"
fi
rc=0
scripts/selfopt/measure-a "$BIN" "$BIN" 3 > "$T/measure.json" 2> "$T/measure.err" || rc=$?
if (( rc == 0 )) && jq -e '.metric and .verdict and (.ratio != null)' "$T/measure.json" > /dev/null 2>&1; then
    ok "measure-a: verdict line on the build: $(jq -c '{metric, verdict, reason}' "$T/measure.json")"
else
    bad "measure-a: no verdict line (exit $rc): $(head -c 300 "$T/measure.err")"
fi

if (( fails != 0 )); then
    echo "selfopt: FAILED" >&2
    exit 1
fi
echo "selfopt: ok"