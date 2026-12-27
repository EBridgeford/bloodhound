#!/usr/bin/env bash
# bloodhound sample-rate checks: on rfx hot at --hz 999 and 4999, the on-CPU sample count against the target's CPU time
# (user + sys, from its rusage) times the requested rate. The band is stated below and was set from measurements on
# this host: the cycles:u sampling event gives 1.00 to 1.05 of hz per CPU-second. A cpu-clock run (--cpu-clock) is
# checked for its event name only: its rate is hz times the user share of the CPU time, by design of the kernel
# (exclude_kernel drops the samples taken in kernel mode), and the summary says so through its event and rates.
# perf record (cycles:u at the same -F) is run alongside when nix can supply it, as the oracle.
# Exits non-zero on the first failure. Artefacts go under out/rate/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "rate: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "rate: FAIL: $*" >&2; exit 1; }
ok() { echo "rate: ok: $*"; }

# The band: samples / (CPU seconds x requested hz). Measured 1.00 to 1.05 on this host; 0.85 to 1.15 leaves room for
# the rest of the load (the workers run in parallel) and for the first and last tick of a 1 to 2 s run.
LO=0.85
HI=1.15
HOT_N=200
T=out/rate
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound >/dev/null
BH=$PWD/out/bin/bloodhound
RFX=$PWD/out/fixtures/rfx

# The ratio of a summary's on-CPU samples to CPU seconds x hz, with the CPU seconds named in the output.
ratio() { # summary.json hz
    jq -r --argjson hz "$2" '(.headline.user_ms + .headline.sys_ms) as $ms
        | "\(.headline.samples_on_cpu) \($ms) \((.headline.samples_on_cpu) / (($ms / 1000) * $hz))"' "$1"
}

check_band() { # name summary.json hz
    local name=$1 s=$2 hz=$3 line samples ms r
    line=$(ratio "$s" "$hz")
    read -r samples ms r <<< "$line"
    awk -v r="$r" -v lo=$LO -v hi=$HI 'BEGIN { exit !(r >= lo && r <= hi) }' ||
        fail "$name: $samples samples over $ms ms of CPU at $hz Hz is $r of the expected count (band $LO..$HI)"
    ok "$name: $samples samples over $ms ms of CPU at $hz Hz = $r x expected"
}

run_bh() { # dir hz [extra flags...]
    local d=$1 hz=$2; shift 2
    rm -rf "$d"
    "$BH" run "$@" --hz "$hz" --quiet --out "$d" -- "$RFX" hot $HOT_N >/dev/null 2>&1 || fail "bloodhound run failed ($d)"
    echo "$d/$(cat "$d/last")/summary.json"
}

for hz in 999 4999; do
    for i in 1 2; do
        s=$(run_bh "$T/bh-$hz-r$i" "$hz")
        ev=$(jq -r '.run.sampling.event' "$s")
        req=$(jq -r '.run.sampling.requested_hz' "$s")
        [ "$req" = "$hz" ] || fail "requested_hz is $req, expected $hz"
        case "$ev" in cycles:u|cpu-clock:u) ;; *) fail "unknown sampling event '$ev'";; esac
        check_band "bloodhound $hz Hz r$i ($ev)" "$s" "$hz"
    done
done

# The cpu-clock fallback: recorded as cpu-clock:u, with the request in the detail.
s=$(run_bh "$T/bh-cpuclock" 999 --cpu-clock)
[ "$(jq -r '.run.sampling.event' "$s")" = "cpu-clock:u" ] || fail "--cpu-clock did not record cpu-clock:u"
ok "--cpu-clock records cpu-clock:u: $(jq -c '.run.sampling | {samples, effective_hz_per_cpu_s, detail}' "$s")"

# perf as the oracle, same target, same -F, cycles:u (perf's default for a user-space run on this host).
if nix shell nixpkgs#perf -c perf --version >/dev/null 2>&1; then
    for hz in 999 4999; do
        nix shell nixpkgs#perf -c perf record -e cycles:u -F "$hz" -o "$T/perf-$hz.data" -- "$RFX" hot $HOT_N >/dev/null 2>"$T/perf-$hz.err" ||
            fail "perf record failed at $hz Hz (see $T/perf-$hz.err)"
        n=$(nix shell nixpkgs#perf -c perf script -i "$T/perf-$hz.data" -F tid 2>/dev/null | wc -l)
        s=$(run_bh "$T/bh-perf-$hz" "$hz")
        ms=$(jq '.headline.user_ms + .headline.sys_ms' "$s")
        r=$(awk -v n="$n" -v ms="$ms" -v hz="$hz" 'BEGIN { printf "%.3f", n / ((ms / 1000) * hz) }')
        awk -v r="$r" -v lo=$LO -v hi=$HI 'BEGIN { exit !(r >= lo && r <= hi) }' ||
            fail "perf $hz Hz: $n samples over $ms ms is $r of the expected count (band $LO..$HI)"
        ok "perf record -e cycles:u -F $hz: $n samples over $ms ms of CPU, $r x expected (bloodhound took $(jq -r '.headline.samples_on_cpu' "$s") at the same rate)"
    done
else
    echo "rate: skip: perf oracle (nixpkgs#perf not available here)"
fi

echo "rate: all checks passed"
