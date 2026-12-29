#!/usr/bin/env bash
# The agent skill (skill/bloodhound/SKILL.md): at most 2,048 bytes, and every command it shows runs. Commands
# are its inline code spans that start with `bloodhound` or with a command's name; the placeholders in them
# are filled in here, and the command is run on ten recordings of a fixture. A span this script does not know
# how to run fails it, so the skill cannot gain an unchecked example.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "skill: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "skill: FAIL: $*" >&2; exit 1; }
ok() { echo "skill: ok: $*"; }

S=skill/bloodhound/SKILL.md
[ "$(wc -c < "$S")" -le 2048 ] || fail "$S is $(wc -c < "$S") bytes, over 2,048"
ok "$(wc -c < "$S") bytes"

T=$PWD/out/skill
rm -rf "$T"
mkdir -p "$T/home" out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
scripts/build-fixtures >/dev/null
BH=$PWD/out/bin/bloodhound
RFX=$PWD/out/fixtures/rfx
export BLOODHOUND_HOME=$T/home

# Ten recordings, r1 to r10, of a program with functions, waits and threads.
for _ in $(seq 10); do "$BH" run "$RFX" mixed >/dev/null 2>"$T/run.err" || { cat "$T/run.err"; fail "cannot record"; }; done

grep -o '`[^`]*`' "$S" | tr -d '`' > "$T/spans"
ran=0
while IFS= read -r span; do
    case "$span" in
        "bloodhound run PROGRAM ARGS...") args=(run "$RFX" noop) ;;
        "--calls") args=(run --calls "$RFX" noop) ;;
        "--allocs") args=(run --allocs "$RFX" noop) ;;
        "--full") args=(run --full "$RFX" noop) ;;
        "bloodhound show [RUN...] [ID...]") args=(show) ;;
        "show r1 r2 f1 w1") args=(show r1 r2 f1 w1) ;;
        "show f1 --code") args=(show f1 --code) ;;
        "show t1") args=(show t1) ;;
        "show chain") args=(show r1 chain --from 0.1) ;;
        "show memory") args=(show r1 memory) ;;
        "query --schema") args=(query --schema) ;;
        "show r1 t1 --from 2 --to 3 --slices 40") args=(show r1 t1 --from 0.2 --to 0.3 --slices 40) ;;
        "bloodhound diff A B" | "diff") args=(diff r1 r2) ;;
        "diff --runs 5 'OLD' 'NEW'") args=(diff --runs 5 "$RFX noop" "$RFX noop") ;;
        "r1,r3") args=(diff r1,r3 r2,r4) ;;
        "--schema") args=(query --schema) ;;
        "r1..r5") args=(diff r1..r5 r6..r10) ;;
        "bloodhound around w1 [RUN]" | "around") args=(around w1 r1) ;;
        "show w1") args=(show r1 w1) ;;
        "around w1") args=(around w1 r1) ;;
        'bloodhound query [RUN...] "SQL"') args=(query r1 r2 "SELECT run, wall_ns FROM runs") ;;
        "bloodhound query --schema") args=(query --schema) ;;
        "--json") args=(show r1 t1 --json) ;;
        "<") continue ;;
        *) fail "a code span this check does not run: $span" ;;
    esac
    "$BH" "${args[@]}" > "$T/out" 2> "$T/err" || fail "'$span' (bloodhound ${args[*]}): $(head -c 300 "$T/err")"
    [ -s "$T/out" ] || [ -s "$T/err" ] || fail "'$span' printed nothing"
    ran=$((ran + 1))
done < "$T/spans"
[ "$ran" -ge 9 ] || fail "only $ran commands found"
"$BH" show r1 t1 p1 >/dev/null || fail "show of a thread and a process"
ok "$ran commands of the skill run"
