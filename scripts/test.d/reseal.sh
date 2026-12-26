#!/usr/bin/env bash
# bloodhound seal checks (pkg/capture seal, `bloodhound seal`), perf tier and CFI, unprivileged. Each capture is kept
# with run --keep-raw and sealed twice: the tables must be byte-identical across the two seals (determinism), and a
# re-seal must equal the run's own seal (pyarrow, ignoring run_id). Also the refusals (a mapped binary gone, its
# build-id changed, no run.json), that a run without --keep-raw removes capture/, and the time of one seal.
# Run from the repo root in the devshell:  nix develop -c bash scripts/test.d/reseal.sh
# Artefacts go under out/reseal/. Exits non-zero on the first failure.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "reseal: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

T=out/reseal
rm -rf "$T"
mkdir -p "$T" out/bin
fail() { echo "reseal: FAIL: $*" >&2; exit 1; }
ok() { echo "reseal: ok: $*"; }

scripts/build-fixtures >/dev/null
if [ ! -x out/fixtures/rfx-nofp ]; then
    # The same rfx crate without frame pointers (as scripts/test.d/unwind.sh builds it).
    (cd fixtures/rust && RUSTFLAGS="-C force-frame-pointers=no" forge build --release --target-dir "$ROOT/out/rfx-nofp-target")
    install -m 0755 out/rfx-nofp-target/release/rfx out/fixtures/rfx-nofp
fi
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound
COMPARE=scripts/test.d/reseal/compare.py

# The run directory of the last run under a root (<root>/last names it).
rundir() { echo "$1/$(cat "$1/last")"; }

# Seals a kept capture twice into two roots: the tables and sketches must be identical across the two seals, and the
# re-seal must equal the run's own seal. Args: name, run root (from run --keep-raw).
check_capture() {
    local name=$1 orig capdir a b t
    orig=$(rundir "$2")
    capdir="$orig/capture"
    [ -f "$capdir/run.json" ] || fail "$name: no capture/run.json after run --keep-raw"
    "$BH" seal "$capdir" --out "$T/$name-a" > /dev/null 2> "$T/$name-a.err" || { cat "$T/$name-a.err" >&2; fail "$name: seal refused"; }
    "$BH" seal "$capdir" --out "$T/$name-b" > /dev/null 2> "$T/$name-b.err" || { cat "$T/$name-b.err" >&2; fail "$name: second seal refused"; }
    a=$(rundir "$T/$name-a")
    b=$(rundir "$T/$name-b")
    for t in $(jq -r '.tables | keys[]' "$a/manifest.json"); do
        cmp -s "$a/tables/$t.arrow" "$b/tables/$t.arrow" || fail "$name: tables/$t.arrow differs between two seals of one capture"
    done
    diff -r "$a/sketches" "$b/sketches" > /dev/null || fail "$name: sketches differ between two seals"
    [ -f "$capdir/run.json" ] && [ -f "$capdir/counters.bin" ] || fail "$name: the input capture was changed or removed"
    uv run --quiet --script "$COMPARE" "$orig" "$a" || fail "$name: re-seal differs from the run's own seal"
    ok "$name: two seals byte-identical ($(jq -r '.tables | length' "$a/manifest.json") tables); re-seal equals the run"
}

# 1. Captures: rfx mixed (frame pointers), bfx mixed, and rfx built without frame pointers under --unwind cfi.
"$BH" run --quiet --label rfxm --keep-raw --out "$T/rfx" -- out/fixtures/rfx mixed > /dev/null 2> "$T/rfx.err" || fail "run rfx mixed"
"$BH" run --quiet --label bfxm --keep-raw --out "$T/bfx" -- out/fixtures/bfx mixed > /dev/null 2> "$T/bfx.err" || fail "run bfx mixed"
"$BH" run --quiet --label cfi --keep-raw --unwind cfi --out "$T/cfi" -- out/fixtures/rfx-nofp mixed > /dev/null 2> "$T/cfi.err" || fail "run rfx-nofp cfi"
check_capture rfx "$T/rfx"
check_capture bfx "$T/bfx"
check_capture cfi "$T/cfi"
[ "$(jq -r .unwind.mode "$(rundir "$T/cfi-a")/manifest.json")" = cfi ] || fail "cfi: the re-seal lost its unwind mode"

# 2. A run without --keep-raw removes its raw capture.
"$BH" run --quiet --label plain --out "$T/plain" -- out/fixtures/rfx hot > /dev/null 2>&1 || fail "run plain"
[ ! -e "$(rundir "$T/plain")/capture" ] || fail "a run without --keep-raw left capture/ behind"
ok "a run without --keep-raw removes capture/"

# 3. Refusals, each naming the piece. A mapped binary that is gone:
cp out/fixtures/rfx "$T/rfx-gone"
"$BH" run --quiet --label gone --keep-raw --out "$T/gone" -- "$T/rfx-gone" mixed > /dev/null 2>&1 || fail "run gone"
rm -f "$T/rfx-gone"
if "$BH" seal "$(rundir "$T/gone")/capture" --out "$T/gone-s" > /dev/null 2> "$T/gone.err"; then fail "seal of a capture whose binary is gone succeeded"; fi
grep -q "is gone" "$T/gone.err" || fail "missing binary: the error does not name it: $(cat "$T/gone.err")"
[ ! -d "$T/gone-s" ] || fail "missing binary: a run directory was written"
ok "missing binary: refused and named"

# 4. A binary whose build-id changed since the run:
cp out/fixtures/rfx "$T/rfx-changed"
"$BH" run --quiet --label changed --keep-raw --out "$T/changed" -- "$T/rfx-changed" mixed > /dev/null 2>&1 || fail "run changed"
cp out/fixtures/bfx "$T/rfx-changed"
if "$BH" seal "$(rundir "$T/changed")/capture" --out "$T/changed-s" > /dev/null 2> "$T/changed.err"; then fail "seal of a changed binary succeeded"; fi
grep -q "changed since the run" "$T/changed.err" || fail "changed binary: the error does not name it: $(cat "$T/changed.err")"
ok "changed build-id: refused and named"

# 5. A capture without run.json (made by an older bloodhound) is refused, naming the file.
cp -r "$(rundir "$T/rfx")/capture" "$T/old-capture"
rm -f "$T/old-capture/run.json"
if "$BH" seal "$T/old-capture" --out "$T/old-s" > /dev/null 2> "$T/old.err"; then fail "seal without run.json succeeded"; fi
grep -q "run.json is missing" "$T/old.err" || fail "no run.json: the error does not name it: $(cat "$T/old.err")"
ok "no run.json: refused and named"

# 6. The time of one seal of a capture of about 10 s of rfx (hot HOT_N).
HOT_N=${RESEAL_HOT_N:-1100}   # ~9.7 s on the dev host (hot is ~8.8 ms per unit)
"$BH" run --quiet --label hot10 --keep-raw --out "$T/hot10" -- out/fixtures/rfx hot "$HOT_N" > /dev/null 2>&1 || fail "run hot10"
s=$(date +%s%N)
"$BH" seal "$(rundir "$T/hot10")/capture" --out "$T/hot10-s" > /dev/null 2>&1 || fail "seal hot10"
e=$(date +%s%N)
echo "reseal: time: one seal of a rfx hot $HOT_N capture ($(jq -r '.run.wall_ms' "$(rundir "$T/hot10")/summary.json") ms wall, $(jq -r '.tables.samples.rows' "$(rundir "$T/hot10-s")/manifest.json") samples): $(( (e - s) / 1000000 )) ms"
echo "reseal: all checks passed"