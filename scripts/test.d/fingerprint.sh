#!/usr/bin/env bash
# fingerprint: what a run is pinned to (the meta of manifest.json: binary identity, inputs, tracepoints, environment).
# A small C target (a busy loop with two functions) is built from two directories with the same source (the build
# fingerprint and env_hash must match), and once more with one function's arithmetic changed (its .text hash and
# build fingerprint must change). Runs are observed with `bloodhound run`; --input hashes change with the content;
# a throttled run is reported (not required: the kernel throttles only above its sample-rate cap); diff warns on an
# environment that differs. Artefacts go under out/fingerprint/. Run in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd -P)
F="$ROOT/out/fingerprint"
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "fingerprint: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
rm -rf "$F"
mkdir -p "$F/bin" "$F/runs"
fails=0
ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }
B="$F/bin/bloodhound"

# 1. The CLI (its own output, so it does not disturb out/bin).
blood build bloodhound.main --release --symbols -o "$B"

# 2. The target. MUL is the factor in hot_a's arithmetic: the third build changes it.
write_src() { # write_src DIR MUL
    mkdir -p "$1"
    cat > "$1/busy.c" <<EOF
#include <stdlib.h>
#include <time.h>
static volatile unsigned long sink;
__attribute__((noinline)) static void hot_a(unsigned long n) { for (unsigned long i = 0; i < n; i++) sink += i * $2; }
__attribute__((noinline)) static void hot_b(unsigned long n) { for (unsigned long i = 0; i < n; i++) sink ^= i + 1; }
int main(int argc, char **argv) {
    double secs = argc > 1 ? atof(argv[1]) : 0.3;
    struct timespec t0, t;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    do {
        hot_a(200000);
        hot_b(200000);
        clock_gettime(CLOCK_MONOTONIC, &t);
    } while ((t.tv_sec - t0.tv_sec) + (t.tv_nsec - t0.tv_nsec) / 1e9 < secs);
    return sink == 42 ? 1 : 0;
}
EOF
}
build_target() { # build_target SRC_DIR OUT_DIR MUL
    write_src "$1" "$3"
    mkdir -p "$2"
    (cd "$1" && clang -g -O1 -fno-omit-frame-pointer -no-pie -Wl,--build-id=sha1 -o "$2/busy" busy.c)
}
build_target "$F/src-a" "$F/a" 3
build_target "$F/src-b" "$F/b" 3
build_target "$F/src-c" "$F/c" 5
echo "built $F/a/busy (two directories: a and b, same source), and $F/c/busy (hot_a changed)"

# 3. Observed runs. run_obs NAME ARGS...: runs bloodhound on ARGS and prints the run directory.
run_obs() {
    local name=$1; shift
    "$B" run --out "$F/runs" --quiet "$@" >/dev/null 2>"$F/$name.err" || true
    echo "$F/runs/$(cat "$F/runs/last")"
}
meta() { jq -r "$2" "$1/manifest.json"; }

A1=$(run_obs a1 -- "$F/a/busy" 0.3)
A2=$(run_obs a2 -- "$F/a/busy" 0.3)
B1=$(run_obs b1 -- "$F/b/busy" 0.3)
C1=$(run_obs c1 -- "$F/c/busy" 0.3)

# 4. Same binary, two runs: same build fingerprint and env_hash. A rebuild from another directory: same fingerprint?
fa1=$(meta "$A1" '.meta.binaries[0].build_fingerprint')
fa2=$(meta "$A2" '.meta.binaries[0].build_fingerprint')
fb1=$(meta "$B1" '.meta.binaries[0].build_fingerprint')
fc1=$(meta "$C1" '.meta.binaries[0].build_fingerprint')
echo "build fingerprints: a1 $fa1  a2 $fa2  b1 $fb1  c1 $fc1"
if [[ -n "$fa1" && "$fa1" == "$fa2" ]]; then ok "two runs of one binary: same build fingerprint"; else bad "two runs of one binary: fingerprints $fa1 / $fa2"; fi
ea1=$(meta "$A1" '.meta.env.env_hash')
ea2=$(meta "$A2" '.meta.env.env_hash')
if [[ -n "$ea1" && "$ea1" == "$ea2" ]]; then ok "two runs on this host: same env_hash"; else bad "env_hash $ea1 / $ea2"; fi
if [[ "$fa1" == "$fb1" ]]; then
    ok "the same source built from another directory: same build fingerprint"
else
    echo "NOTE a and b differ in build fingerprint; sections that differ:" >&2
    diff <(jq -r '.meta.binaries[0].sections[] | "\(.name) \(.size) \(.hash)"' "$A1/manifest.json") \
         <(jq -r '.meta.binaries[0].sections[] | "\(.name) \(.size) \(.hash)"' "$B1/manifest.json") >&2 || true
    bad "the same source built from another directory: fingerprints $fa1 / $fb1"
fi

# 5. A changed function: its .text hash and the build fingerprint change; the other sections do not.
ta=$(meta "$A1" '.meta.binaries[0].text_hash')
tc=$(meta "$C1" '.meta.binaries[0].text_hash')
if [[ -n "$ta" && "$ta" != "$tc" ]]; then ok ".text hash changes with one changed function"; else bad ".text hash $ta / $tc"; fi
if [[ "$fa1" != "$fc1" && -n "$fc1" ]]; then ok "the build fingerprint changes with it"; else bad "build fingerprint did not change: $fa1 / $fc1"; fi
changed=$(diff <(jq -r '.meta.binaries[0].sections[] | "\(.name) \(.hash)"' "$A1/manifest.json") \
               <(jq -r '.meta.binaries[0].sections[] | "\(.name) \(.hash)"' "$C1/manifest.json") | grep '^[<>]' | awk '{print $2}' | sort -u | tr '\n' ' ' || true)
echo "sections that differ between a and c: $changed"
case "$changed" in *.text*) ok "the changed section is .text" ;; *) bad "unexpected sections differ: $changed" ;; esac

# 6. Inputs: a file and a directory (its sorted file list), hashed; a changed file changes its hash.
mkdir -p "$F/in/dir/sub"
printf 'hello\n' > "$F/in/file.txt"
printf 'a' > "$F/in/dir/a"
printf 'bb' > "$F/in/dir/sub/b"
I1=$(run_obs i1 --input "$F/in/file.txt" --input "$F/in/dir" -- "$F/a/busy" 0.2)
ih1=$(meta "$I1" '.meta.inputs[0].hash')
isz=$(meta "$I1" '.meta.inputs[0].size')
dfiles=$(meta "$I1" '.meta.inputs[1].files')
dsize=$(meta "$I1" '.meta.inputs[1].size')
if [[ "$isz" == 6 && "$dfiles" == 2 && "$dsize" == 3 ]]; then ok "--input: a file's size, and a directory's file count and size"; else bad "--input: size $isz, dir files $dfiles, dir size $dsize"; fi
printf 'HELLO\n' > "$F/in/file.txt"
I2=$(run_obs i2 --input "$F/in/file.txt" -- "$F/a/busy" 0.2)
ih2=$(meta "$I2" '.meta.inputs[0].hash')
if [[ -n "$ih1" && "$ih1" != "$ih2" ]]; then ok "--input: a changed file changes its hash"; else bad "--input hash did not change: $ih1 / $ih2"; fi
if [[ "$(meta "$A1" '.meta.inputs | length')" == 0 ]]; then ok "a run without --input records no inputs"; else bad "inputs recorded without --input"; fi

# 7. --binary: a second binary (role binary) is recorded beside the target.
BR=$(run_obs r1 --binary "$F/c/busy" -- "$F/a/busy" 0.2)
role=$(meta "$BR" '.meta.binaries[1].role')
bfp=$(meta "$BR" '.meta.binaries[1].build_fingerprint')
if [[ "$role" == binary && "$bfp" == "$fc1" ]]; then ok "--binary: recorded as role binary, with its build fingerprint"; else bad "--binary: role $role, fingerprint $bfp (want $fc1)"; fi

# 8. Throttling (reported, not required: the kernel throttles only above its sample-rate cap on this host).
T1=$(run_obs t1 --hz 10000 -- "$F/a/busy" 1)
echo "throttled at --hz 10000: $(meta "$T1" '.throttled') (lost $(meta "$T1" '.lost')); headline: $(jq -r '.headline.throttled' "$T1/summary.json")"
if [[ "$(jq -r '.headline.throttled' "$T1/summary.json")" == "$(meta "$T1" '.throttled')" ]]; then ok "throttled: the headline and the manifest agree"; else bad "throttled: headline and manifest disagree"; fi

# 9. diff: two runs of one environment warn about nothing environmental; a copy with another environment warns, by field.
same=$("$B" diff "$A1" "$A2")
# diff reports differences as facts: top-level warnings and comparability.differing (docs/tables.md "Facts").
if echo "$same" | jq -e '([.warnings[]? | select(startswith("env"))] | length == 0) and ([.comparability.differing[]? | (.field // .name // "") | select(startswith("env."))] | length == 0)' >/dev/null; then ok "diff: no environment difference for two runs of one host"; else bad "diff reports an environment difference for one host: $(echo "$same" | jq -c '{warnings, comparability}')"; fi
cp -r "$A2" "$F/envcopy"
jq '.meta.env.governor = "userspace x16" | .meta.env.env_hash = "xxh64:0000000000000000"' "$A2/manifest.json" > "$F/envcopy/manifest.json"
other=$("$B" diff "$A1" "$F/envcopy")
w=$(echo "$other" | jq -c '{warnings, comparability}')
if [[ "$w" == *"env.governor"* ]]; then ok "diff: a different environment is reported and names env.governor"; else bad "diff: no environment difference naming the field: $w"; fi

echo "$F"
exit $fails
