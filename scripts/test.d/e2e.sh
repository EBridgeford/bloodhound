#!/usr/bin/env bash
# End-to-end proofs for `bloodhound run`'s eBPF tier (docs/ebpf.md), in the KVM test VM (docs/vm.md).
# Host (unprivileged): the perf tier runs and the eBPF tier reports inactive with EPERM.
# VM (root): each scenario runs under bloodhound run and under strace -f -c of the same command; checks
# (the uv script the job writes next to these outputs) compare spans, in-kernel totals, off-CPU samples and uprobe
# counts with strace and with the scenarios' known counts. Skips the VM part (exit 0) without /dev/kvm.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT_DIR=$(pwd -P)
E=out/e2e
WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "e2e: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
mkdir -p "$E/host"
blood build bloodhound.main --release -o out/bin/bloodhound-e2e
scripts/build-fixtures > "$E/fixtures.log" 2>&1 || { cat "$E/fixtures.log"; exit 1; }
if [[ ! -x out/fixtures/rfx-nofp ]]; then
    # The same rfx crate without frame pointers (the CFI proof needs one), in its own target directory.
    (cd fixtures/rust && RUSTFLAGS="-C force-frame-pointers=no" forge build --release --target-dir "$ROOT_DIR/out/rfx-nofp-target")
    install -m 0755 out/rfx-nofp-target/release/rfx out/fixtures/rfx-nofp
fi
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*" >&2; fails=1; }
# host_summary: the summary.json of the host run (its run directory is named by runs/last under --out).
host_summary() { echo "$E/host/noop/$(cat "$E/host/noop/last" 2>/dev/null)/summary.json"; }

# Host: the perf tier works unprivileged; the eBPF tier is inactive with EPERM and the command still runs.
if [[ "$(id -u)" -eq 0 ]]; then
    echo "e2e: host check skipped (running as root; the VM checks cover the privileged path)"
else
    rc=0
    out/bin/bloodhound-e2e run --out "$E/host/noop" --quiet -- out/fixtures/rfx noop > /dev/null || rc=$?
    if [[ $rc -eq 0 ]] && jq -e '.run.inactive[] | select(.name == "ebpf") | .reason | test("EPERM")' "$(host_summary)" > /dev/null \
        && jq -e '.run.collectors | index("perf.on_cpu")' "$(host_summary)" > /dev/null; then
        ok "host: perf tier ran, ebpf inactive with EPERM, the command ran (exit 0)"
    else
        bad "host: unprivileged run (exit $rc): $(jq -c '.run.inactive' "$(host_summary)" 2>/dev/null)"
    fi
    out/bin/bloodhound-e2e doctor > "$E/host/doctor.json" || true
fi

if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "e2e: /dev/kvm is not usable here; skipping the VM part (the eBPF checks need the KVM test VM)"
    exit $fails
fi

# The VM job (the scenarios and the overhead medians) and the checks, which run here on the host with uv.
job="scripts/test.d/e2e/job.sh"
check_py="scripts/test.d/e2e/check.py"
scripts/vm-run --timeout 1500 -- bash "$ROOT_DIR/$job" > "$E/vm.log" 2>&1 || true
grep -E '^case |^overhead' "$E/vm.log" || true
if ! uv run --quiet --script "$check_py" "$E/vm"; then
    bad "e2e checks in the VM runs (see the FAIL lines above)"
fi
[[ $fails -eq 0 ]] && echo "e2e: all checks passed" || { echo "e2e: FAILED" >&2; exit 1; }