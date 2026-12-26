#!/usr/bin/env bash
# Checks the KVM test VM (nix/vm.nix, scripts/vm-run): root, kernel config for eBPF, the BPF
# verifier accepting a program, strace, files shared with the host, exit codes and concurrent runs.
# Skips (exit 0) when /dev/kvm is not usable. Artefacts go to out/vm-test/.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd -P)
cd "$ROOT"

if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "vm.sh: SKIP: /dev/kvm is not readable and writable by this user"
  exit 0
fi

OUT=out/vm-test
rm -rf "$OUT"
mkdir -p "$OUT"
fail() { echo "vm.sh: FAIL: $*" >&2; exit 1; }

# Kernel config of the VM (host side, from the kernel's .config).
VM=$(nix build --no-link --print-out-paths "$ROOT#vm") || fail "nix build of the VM failed"
CFG=$(readlink -f "$VM/kernel-config")
for opt in BPF_SYSCALL BPF_JIT DEBUG_INFO_BTF KPROBES UPROBE_EVENTS KPROBE_EVENTS BPF_EVENTS PERF_EVENTS; do
  grep -Eq "^CONFIG_${opt}=(y|m)$" "$CFG" || fail "the VM kernel lacks CONFIG_${opt}"
done
echo "vm.sh: kernel config ok (BPF syscall, JIT, BTF, kprobes, uprobes, perf events)"

# A trivial BPF program for the verifier, compiled on the host.
cat > "$OUT/probe.bpf.c" <<'EOF'
// A trivial raw_tracepoint program: the verifier must accept it.
#define SEC(name) __attribute__((section(name), used))
SEC("raw_tracepoint/sys_enter")
int bh_probe(void *ctx) { return 0; }
SEC("license") char LICENSE[] = "GPL";
EOF
"$VM/clang-bpf" -target bpf -O2 -c "$OUT/probe.bpf.c" -o "$OUT/probe.o" || fail "clang -target bpf failed"

# Checks that run as root inside the VM. Output goes to out/vm-test/ and the console.
cat > "$OUT/guest.sh" <<'EOF'
set -eu
OUT=out/vm-test
step() { echo "vm-test: $*"; }

[ "$(id -u)" = 0 ] || { echo "vm-test: FAIL id -u is $(id -u)"; exit 1; }
step "id -u = 0"

step "kernel.unprivileged_bpf_disabled = $(cat /proc/sys/kernel/unprivileged_bpf_disabled)"
bpftool feature probe kernel > "$OUT/feature.txt" 2>&1
grep -q 'bpf() syscall' "$OUT/feature.txt" || { echo "vm-test: FAIL bpftool sees no bpf() syscall"; exit 1; }
step "bpftool feature probe: bpf() syscall available"

[ -e /sys/kernel/btf/vmlinux ] || { echo "vm-test: FAIL /sys/kernel/btf/vmlinux missing"; exit 1; }
step "/sys/kernel/btf/vmlinux present"

mountpoint -q /sys/fs/bpf || mount -t bpf bpf /sys/fs/bpf
pin=/sys/fs/bpf/bh_vm_probe
rm -f "$pin"
bpftool prog load "$OUT/probe.o" "$pin"
bpftool prog show pinned "$pin"
rm -f "$pin"
step "trivial BPF program loaded through the verifier"

strace -f -c true 2> "$OUT/strace.txt"
grep -q total "$OUT/strace.txt" || { echo "vm-test: FAIL strace summary missing"; exit 1; }
step "strace -f -c true ran"

echo "written by the VM at $(date -u +%FT%TZ)" > "$OUT/guest-wrote.txt"
step "wrote $OUT/guest-wrote.txt"
EOF

echo "vm.sh: boot 1: in-VM checks"
if ! scripts/vm-run -- bash "$OUT/guest.sh" > "$OUT/guest.log" 2>&1; then
  cat "$OUT/guest.log"
  fail "in-VM checks failed"
fi
cat "$OUT/guest.log"
grep -q '^written by the VM' "$OUT/guest-wrote.txt" || fail "file written in the VM did not appear on the host"
echo "vm.sh: a file written in the VM is visible on the host"

echo "vm.sh: boot 2: exit status and output streams"
set +e
scripts/vm-run -- sh -c 'echo to-stdout; echo to-stderr >&2; exit 7' > "$OUT/rc.out" 2> "$OUT/rc.err"
rc=$?
set -e
[ "$rc" = 7 ] || fail "exit status: want 7, got $rc"
grep -qx to-stdout "$OUT/rc.out" || fail "stdout not returned"
grep -qx to-stderr "$OUT/rc.err" || fail "stderr not returned"
echo "vm.sh: exit status 7 and separate stdout/stderr passed through"

echo "vm.sh: boot 3 and 4: two concurrent runs"
(scripts/vm-run -- sh -c 'echo A-run' > "$OUT/par-a.out" 2>&1; echo $? > "$OUT/par-a.rc") &
(scripts/vm-run -- sh -c 'echo B-run' > "$OUT/par-b.out" 2>&1; echo $? > "$OUT/par-b.rc") &
wait
[ "$(cat "$OUT/par-a.rc")" = 0 ] && grep -qx A-run "$OUT/par-a.out" || fail "concurrent run A failed"
[ "$(cat "$OUT/par-b.rc")" = 0 ] && grep -qx B-run "$OUT/par-b.out" || fail "concurrent run B failed"
echo "vm.sh: concurrent runs both passed"

echo "vm.sh: all VM checks passed"