#!/usr/bin/env bash
# Per-process symbolization (docs/self-observation.md, "address collisions"). The devshell runs with address
# randomization off, so PIE programs of one tree map at the same base, and each process's samples must still name its
# own image. Under setarch -R (no ASLR, as in the devshell):
#   1. bloodhound observes sh running rfx and bfx: rfx's hot functions name rfx's source, bfx's name bfx's;
#   2. bloodhound observes bloodhound observing rfx: both images are named, and nothing is named from the other.
# Outputs under out/symaslr/. Exits non-zero on the first failure. Run in the devshell: just test-scripts.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "symaslr: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
O=out/symaslr
rm -rf "$O"
mkdir -p "$O" out/bin
scripts/build-fixtures > "$O/fixtures.log" 2>&1 || { cat "$O/fixtures.log"; exit 1; }
blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$O/build.log" 2>&1 || { cat "$O/build.log"; exit 1; }
B="$ROOT_DIR/out/bin/bloodhound"

fail() { echo "symaslr: FAIL: $*" >&2; exit 1; }
ok() { echo "symaslr: ok: $*"; }

# The top functions of the run directory $1 (its last run), as JSON on stdout.
top_of() {
    local root=$1 r
    r=$(cat "$root/last")
    "$B" top "$root/$r" 2>> "$O/top.err"
}

# 1. Two unrelated programs side by side, observed from sh.
setarch -R "$B" run --quiet --out "$O/flat" -- sh -c 'out/fixtures/rfx hot 200; out/fixtures/bfx hot 200' \
    > /dev/null 2> "$O/flat.err" || fail "flat: the observed run exited non-zero (see $O/flat.err)"
top_of "$O/flat" > "$O/flat.top.json" || fail "flat: top failed"
jq -e 'any(.rows[]; .name == "rfx::hot_spin" and (.user_location | test("main\\.rs:[0-9]+$")))' "$O/flat.top.json" > /dev/null \
    || fail "flat: rfx::hot_spin is not named from rfx's main.rs"
jq -e 'any(.rows[]; .name == "bfx.spin" and (.user_location | test("scenarios\\.blood:[0-9]+$")))' "$O/flat.top.json" > /dev/null \
    || fail "flat: bfx.spin is not named from bfx's scenarios.blood"
# No function is named from another program's image: rfx's source names rfx functions, bfx's source names bfx ones.
jq -e '[.rows[] | select(.user_location | test("main\\.rs:")) | select(.name | startswith("rfx::") | not)] | length == 0' \
    "$O/flat.top.json" > /dev/null || fail "flat: a function of rfx's source is named as something else"
jq -e '[.rows[] | select(.user_location | test("scenarios\\.blood:")) | select(.name | startswith("bfx") | not)] | length == 0' \
    "$O/flat.top.json" > /dev/null || fail "flat: a function of bfx's source is named as something else"
ok "flat: rfx and bfx named from their own images under setarch -R"

# 2. Nested: bloodhound observes bloodhound observing rfx. The outer names bloodhound's own functions (from pkg/)
# and rfx's (from main.rs), and the inner run names rfx the same way.
setarch -R "$B" run --quiet --out "$O/nest" -- "$B" run --quiet --out "$O/nest-in" -- out/fixtures/rfx hot 200 \
    > /dev/null 2> "$O/nest.err" || fail "nest: the nested run exited non-zero (see $O/nest.err)"
top_of "$O/nest" > "$O/nest.top.json" || fail "nest: outer top failed"
top_of "$O/nest-in" > "$O/nest-in.top.json" || fail "nest: inner top failed"
jq -e 'any(.rows[]; .name == "rfx::hot_spin" and (.user_location | test("main\\.rs:[0-9]+$")))' "$O/nest.top.json" > /dev/null \
    || fail "nest: outer does not name rfx::hot_spin"
jq -e 'any(.rows[]; (.name | startswith("bh_")) and (.user_location | test("/pkg/")))' "$O/nest.top.json" > /dev/null \
    || fail "nest: outer does not name bloodhound's own functions from pkg/"
jq -e '[.rows[] | select(.user_location | test("main\\.rs:")) | select(.name | startswith("rfx::") | not)] | length == 0' \
    "$O/nest.top.json" > /dev/null || fail "nest: a bloodhound function is named from rfx's source"
jq -e '[.rows[] | select(.user_location | test("/pkg/")) | select(.name | startswith("rfx"))] | length == 0' \
    "$O/nest.top.json" > /dev/null || fail "nest: an rfx function is named from bloodhound's pkg/ source"
jq -e 'any(.rows[]; .name == "rfx::hot_spin" and (.user_location | test("main\\.rs:[0-9]+$")))' "$O/nest-in.top.json" > /dev/null \
    || fail "nest: inner does not name rfx::hot_spin"
ok "nest: bloodhound and rfx each named from their own images, nested under setarch -R"

echo "symaslr: all checks passed"
