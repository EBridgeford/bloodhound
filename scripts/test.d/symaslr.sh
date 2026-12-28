#!/usr/bin/env bash
# Each process's samples are named from its own image. Without address randomization (setarch -R) programs built
# to run at any address load at the same one, so two programs of one tree have the same addresses:
#   1. sh running rfx and then bfx: each program's functions come from its own source;
#   2. bloodhound recording bloodhound recording rfx: both images are named, neither from the other.
# Outputs under out/symaslr/.
set -euo pipefail
cd "$(dirname "$0")/../.."
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "symaslr: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
O=$PWD/out/symaslr
rm -rf "$O"
mkdir -p "$O" out/bin
scripts/build-fixtures > "$O/fixtures.log" 2>&1 || { cat "$O/fixtures.log"; exit 1; }
blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$O/build.log" 2>&1 || { cat "$O/build.log"; exit 1; }
B="$PWD/out/bin/bloodhound"

fail() { echo "symaslr: FAIL: $*" >&2; exit 1; }
ok() { echo "symaslr: ok: $*"; }

# The sampled functions of the only run under home $1, as [{name, file}].
functions() {
    BLOODHOUND_HOME=$1 "$B" query --json "SELECT f.name, f.file, f.module FROM cpu c JOIN functions f ON f.id = c.function LIMIT 100000" \
        | jq '[.rows[] | {name: .[0], file: (.[1] // ""), module: .[2]}]'
}
named() { jq -e --arg n "$2" --arg f "$3" 'any(.[]; .name == $n and (.file | endswith($f)))' "$1" >/dev/null; }

BLOODHOUND_HOME=$O/flat setarch -R "$B" run sh -c 'out/fixtures/rfx hot 200; out/fixtures/bfx hot 200' \
    >/dev/null 2>"$O/flat.err" || fail "flat: the recorded run failed (see $O/flat.err)"
functions "$O/flat" > "$O/flat.json"
named "$O/flat.json" rfx::hot_spin main.rs || fail "flat: rfx::hot_spin is not named from main.rs"
named "$O/flat.json" bfx.spin scenarios.blood || fail "flat: bfx.spin is not named from scenarios.blood"
jq -e 'all(.[]; (if .file | endswith("main.rs") then .name | startswith("rfx::") else true end)
    and (if .file | endswith("scenarios.blood") then .name | startswith("bfx") else true end))' "$O/flat.json" >/dev/null \
    || fail "flat: a function is named from the other program's image"
ok "rfx and bfx are each named from their own image"

BLOODHOUND_HOME=$O/outer setarch -R "$B" run env BLOODHOUND_HOME="$O/inner" "$B" run out/fixtures/rfx hot 200 \
    >/dev/null 2>"$O/nest.err" || fail "nested: the recorded run failed (see $O/nest.err)"
functions "$O/outer" > "$O/outer.json"
functions "$O/inner" > "$O/inner.json"
named "$O/outer.json" rfx::hot_spin main.rs || fail "nested: the outer run does not name rfx::hot_spin"
named "$O/inner.json" rfx::hot_spin main.rs || fail "nested: the inner run does not name rfx::hot_spin"
jq -e 'any(.[]; .module == "bloodhound")' "$O/outer.json" >/dev/null || fail "nested: the outer run names nothing of bloodhound"
jq -e 'all(.[]; (if .module == "bloodhound" then (.name | startswith("rfx::") | not) and (.file | endswith("main.rs") | not) else true end)
    and (if .module == "rfx" then (.file | contains("/pkg/") | not) else true end))' "$O/outer.json" >/dev/null \
    || fail "nested: a function is named from the other program's image"
ok "nested: bloodhound and rfx are each named from their own image"
