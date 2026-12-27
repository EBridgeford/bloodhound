#!/usr/bin/env bash
# Gate for the Blood-compiler workloads W1 to W4 (docs/blood-compiler-analysis.md, "Workloads"). Quick (well under 3 minutes).
# Run from the repo root in the devshell (just test-scripts does). It never builds the compiler and never runs a workload:
#   - bash -n on scripts/bloodc/{common.sh,inputs,w1,w2,w3,w4};
#   - without frozen inputs (the pin names none, or the pinned set is absent here): a skip line, and exit 0;
#   - with them: scripts/bloodc/inputs --check; in a copy of the set, a changed file, an added file and a tampered pin are
#     refused by --check, and creating the set again is refused (in the copy and in the real cache, which is not written);
#   - each workload: a dry prep (no compiler runs; W2 checks that its patch applies) and run --print, which must name the
#     frozen compiler and the workload's one command.
# Artefacts are under out/bloodc-workloads/ (the copy of the set is removed at the end).
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
T=$ROOT_DIR/out/bloodc-workloads
rm -rf "$T" && mkdir -p "$T"
fails=0
ok() { echo "PASS bloodc-workloads: $*"; }
bad() { echo "FAIL bloodc-workloads: $*" >&2; fails=1; }

for f in scripts/bloodc/common.sh scripts/bloodc/inputs scripts/bloodc/w1 scripts/bloodc/w2 scripts/bloodc/w3 scripts/bloodc/w4; do
    if bash -n "$f"; then ok "syntax $f"; else bad "syntax $f"; fi
done

HOME_DIR=${BLOODC_HOME:-$HOME/.cache/bloodhound/bloodc}
PIN=$(tr -d '[:space:]' < scripts/bloodc/inputs.pin 2> /dev/null || true)
SET=""
if [[ -n $PIN && -f $HOME_DIR/inputs/$PIN/MANIFEST ]]; then SET=$HOME_DIR/inputs/$PIN; fi
if [[ -z $SET ]]; then
    echo "SKIP bloodc-workloads: no frozen inputs (the pin ${PIN:-is empty}, and $HOME_DIR/inputs/$PIN is absent); scripts/bloodc/inputs creates them"
    [[ $fails == 0 ]] || { echo "bloodc-workloads: FAILED" >&2; exit 1; }
    exit 0
fi

# 1. The set verifies against the pin.
if scripts/bloodc/inputs --check > "$T/inputs-check.log" 2>&1; then ok "inputs: $(tail -n 1 "$T/inputs-check.log")"; else bad "inputs: $(cat "$T/inputs-check.log")"; fi

# 2. Tamper checks, in a copy (the real set is read-only and is not written).
C=$T/cache
mkdir -p "$C/inputs"
cp -r --reflink=auto "$SET" "$C/inputs/$PIN"
chmod -R u+w "$C/inputs/$PIN"
COPY=$C/inputs/$PIN
echo ' ' >> "$COPY/workloads.json"
if scripts/bloodc/inputs --check "$COPY" > "$T/tamper-file.log" 2>&1; then bad "a changed file passed --check"; else ok "a changed file is refused ($(head -n 1 "$T/tamper-file.log"))"; fi
sed -i '$ d' "$COPY/workloads.json"
if scripts/bloodc/inputs --check "$COPY" > /dev/null 2>&1; then ok "the copy verifies again once restored"; else bad "the restored copy does not verify"; fi
touch "$COPY/extra"
if scripts/bloodc/inputs --check "$COPY" > "$T/tamper-add.log" 2>&1; then bad "an added file passed --check"; else ok "an added file is refused ($(head -n 1 "$T/tamper-add.log"))"; fi
rm -f "$COPY/extra"
printf '%064d\n' 0 > "$T/tampered.pin"
if BLOODC_PIN="$T/tampered.pin" scripts/bloodc/inputs --check "$COPY" > "$T/tamper-pin.log" 2>&1; then bad "a tampered pin passed --check"; else ok "a tampered pin is refused ($(head -n 1 "$T/tamper-pin.log"))"; fi
if BLOODC_HOME="$C" scripts/bloodc/inputs > "$T/recreate-copy.log" 2>&1; then bad "creating the set again (in the copy) was not refused"; else
    grep -q 'creating again is refused' "$T/recreate-copy.log" && ok "creating again is refused (in the copy)" || bad "refused in the copy for another reason: $(cat "$T/recreate-copy.log")"; fi
if scripts/bloodc/inputs > "$T/recreate.log" 2>&1; then bad "creating the set again (the real cache) was not refused"; else
    grep -q 'creating again is refused' "$T/recreate.log" && ok "creating again is refused (the real cache, not written)" || bad "refused for another reason: $(cat "$T/recreate.log")"; fi
rm -rf "$C"

# 3. Each workload: a dry prep and the printed command. No compiler runs.
declare -A WANT=([w1]=" check$" [w2]=" check$" [w3]="build bloodhound.main --release --symbols -o " [w4]="test pkg/analyze$")
for wl in w1 w2 w3 w4; do
    d=$T/$wl
    if scripts/bloodc/$wl prep --dry "$d" > "$T/$wl-prep.log" 2>&1; then ok "$wl: dry prep ($(ls -A "$d/src" | wc -l) entries in src, every cache empty: $(find "$d/cache" "$d/objs" "$d/db" -mindepth 1 | wc -l) files)"
    else bad "$wl: dry prep: $(tail -n 3 "$T/$wl-prep.log")"; continue; fi
    cmd=$(scripts/bloodc/$wl run --print "$d")
    if [[ $cmd == "$SET/compiler/blood "* && $cmd =~ ${WANT[$wl]} ]]; then ok "$wl: run names the frozen compiler and its one command"
    else bad "$wl: run --print gave: $cmd"; fi
done
if [[ -f $T/w2/prep-check.log ]]; then bad "w2 dry prep ran a check"; fi

rm -rf "$T/cache"
if (( fails != 0 )); then echo "bloodc-workloads: FAILED" >&2; exit 1; fi
echo "bloodc-workloads: ok"