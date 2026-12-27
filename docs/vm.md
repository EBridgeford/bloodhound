# The KVM test VM

bloodhound's eBPF tier needs root (or CAP_BPF and CAP_PERFMON). This host has unprivileged BPF
disabled and sudo needs a password, but `/dev/kvm` is usable. So tests that need root run inside a
throwaway NixOS VM: `scripts/vm-run` boots it with qemu/KVM, runs one command as root and returns the
command's stdout, stderr and exit status.

## Usage

Run these in the devshell (`nix develop`).

```sh kvm
scripts/vm-run -- id -u                          # prints 0
just vm-run -- sh -c 'echo hi; id -u'            # same, through just
```

```text
scripts/vm-run --dir DIR --timeout 120 -- CMD ARGS...
```

- `--dir DIR`: the directory shared read-write into the VM. Default: the git top level of the cwd,
  else the cwd. The cwd must lie inside DIR. The command runs with that cwd.
- `--timeout SECS`: default 300. On timeout the VM is killed and the exit status is 124.
- `--mem MIB`: guest RAM in MiB (default `VM_MEM`, else 2048). Use `--mem 4096` for the cold W3 eBPF run (see below).
- `--cpus N`: guest vCPUs (default `VM_CPUS`, else 2).
- Options go before `--`. Everything after `--` is the command, passed as argv (no shell splitting).
  Through `just`, quote the command as one argument list (the recipe uses `"$@"`).
- Exit status: the command's status. 124 on timeout, 125 when the VM did not report a result (the
  console log is copied to `/tmp/opencode/vm-run-console.PID.log`), 2 on bad usage.
- Output: stdout and stderr are printed when the VM powers off. They are not streamed.
- Environment: `VM_CPUS` (default 2), `VM_MEM` (MiB, default 2048), `VM_RUN_TIMING=1` (timings on
  stderr), `VM_RUN_KEEP=1` (keep the per-run job directory).

Other test scripts call it like any command. A binary built on the host under `out/` runs unchanged:

```sh kvm
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
scripts/vm-run -- out/bin/bloodhound run --out runs -- out/fixtures/rfx hot 100
```

The run directory lands under `runs/` in the working directory, which the VM shares (the fixtures are built by `scripts/build-fixtures`).

## How it works

- `nix/vm.nix` (exposed as `packages.x86_64-linux.vm`) defines a minimal NixOS system on the pinned
  nixpkgs, with the default kernel (6.18 at this pin) and no bootloader or networking. Its output
  holds `toplevel` (kernel, initrd, kernel-params and init), `qemu` (qemu_kvm), `kernel-config`
  (the kernel's `.config`) and `clang-bpf` (unwrapped LLVM 21 clang, for `clang -target bpf` on the
  host).
- Root is a tmpfs. `/nix/store` is the host store, read-only, over 9p (tag `nix-store`). Nothing is
  copied into the VM, and the devshell's tools work because their store paths are the same.
- `scripts/vm-run` creates a per-run job directory under `/tmp/opencode/vm-run.XXXXXX` and
  generates `job.sh` in it. The job directory is shared as tag `bh-job` and mounted at
  `/run/bh-job`. `job.sh` exports the caller's environment (minus session and display state, with
  `HOME=/root`), appends `/run/current-system/sw/bin` to the caller's PATH, mounts DIR (tag
  `bh-work`) at its own absolute path, `cd`s to the caller's cwd, and runs CMD with stdout and stderr
  redirected to `/run/bh-job/stdout` and `/run/bh-job/stderr`.
- The guest's `bh-job` service runs `job.sh` as root, writes the status to `/run/bh-job/exit`, syncs
  and powers off. qemu runs with `-no-reboot`, so its exit ends the run.
- Concurrency: each run has its own job directory and its own qemu process. There are no fixed
  sockets or disks, so runs do not collide.
- The VM is built once. `scripts/vm-run` keys the built store path on the hashes of `flake.nix`,
  `flake.lock` and `nix/vm.nix` and records it in `out/vm/`. Changing any of them rebuilds it.
- Files: the work directory is mounted with `security_model=none`. Files the guest creates there
  are owned by the user who runs qemu, so they are ordinary files for the host.
- Flakes only see git-tracked files: a new file under `nix/` must be `git add`ed before the VM build
  sees it.

## Checks

`scripts/test.d/vm.sh` (run by `just test-scripts`, inside the devshell) skips with exit 0 when
`/dev/kvm` is not readable and writable. Otherwise it checks:

1. the kernel config for BPF syscall, JIT, BTF, kprobes, uprobes, kprobe/BPF events and perf events
   (host side, from `kernel-config`);
2. in the VM: `id -u` is 0; `kernel.unprivileged_bpf_disabled` reads; `bpftool feature probe kernel`
   reports `bpf() syscall is available`;
3. `/sys/kernel/btf/vmlinux` exists;
4. a trivial `raw_tracepoint/sys_enter` program, compiled on the host with `clang-bpf`, loads through
   `bpftool prog load` into bpffs and passes the verifier;
5. `strace -f -c true` runs;
6. a file written in the VM under the shared directory appears on the host;
7. exit status 7 and separate stdout and stderr come back; two concurrent runs both succeed.

Artefacts go to `out/vm-test/`.

## Timings

Measured on this host with `VM_RUN_TIMING=1` (warm: VM already built):

| Phase | Time |
|---|---|
| build/lookup (cached store path) | ~11 ms |
| boot to command start | ~6.1 s (three runs: 6.09 to 6.23 s) |
| whole run (`id -u`) | ~8 s |

The first build (or a rebuild after changing `nix/vm.nix` or the flake) takes longer: the flake
evaluation is about 3 s, and building the closure depends on the binary cache. The full
`scripts/test.d/vm.sh` takes about 30 s with the VM already built.

A timed-out run (`--timeout 8 -- sleep 60`) returns 124 after about 8 s.

## The W3 eBPF run needs 4 GiB

`bloodhound run` (the eBPF tier is on by default) of a cold `blood build` (W3, `scripts/bloodc/w3`) does not fit the default 2 GiB guest. Observed
on 2026-12-27 (pin 9d3e4ab, eBPF tier, `--hz 999`):

- `VM_MEM=2048`: the target ran about 100 s, then the observer's RSS grew from 30 MB to 835 MB and it sat in 9p reads
  (`p9_virtio_zc_request`, state D) until `--timeout` killed the VM. The run looked hung: no `run.json`, no tables.
  Nothing was deadlocked; the seal needs about 2.4 GB of RSS, more than the guest has.
- `VM_MEM=4096`: the run finished (exit 0). Target 128.8 s, symbolize 33 s, analyze 35 s; the seal's RSS peaked at
  about 2.35 GB with MemAvailable near 1.0 GB. Manifest: 973 span spool files, 37.5 MB; perf spool 1,800 files, 363 MB.

So run it as `scripts/vm-run --mem 4096 --timeout 1500 -- ...`.

Before sealing, the observer compares the free memory (`MemAvailable`) with its own RSS plus 256 MiB (`pkg/capture/memfit.blood`).
When the free memory is below that, it refuses the seal: it prints `seal refused: ...` with the numbers, writes a
`manifest.json` holding `seal_refused` (the numbers in kB), keeps `capture/` (with `run.json`) and returns status 70. The run
does not count. Reseal the kept capture with `bloodhound seal <run>/capture` in a bigger guest. The check is a heuristic
before the seal, not a limit during it: a seal that passes the check can still outgrow the guest.

## Limits

- No networking (`-nic none`). Commands that need the network will fail.
- Commands get stdin from `/dev/null`. Output is returned once the VM powers off, so long jobs show
  nothing until they finish.
- Only DIR is shared. Anything the command writes outside DIR and `/nix/store` (store writes go to
  the read-only mount, so they fail) stays in the VM's tmpfs and is lost at power off. The cwd must
  be inside DIR.
- The guest runs as root, and root can write anywhere in DIR. Keep DIR to the repo or worktree.
- The environment is filtered. `HOME` is `/root` and `TMPDIR` is `/tmp`; the caller's home directory
  does not exist in the VM. Keys matching `SSH_*`, `SUDO_*` and the display variables are dropped.
- 2 vCPUs and 2 GiB by default (`VM_CPUS` 2 to 4 is supported). Root is a 1 GiB tmpfs.
- Needs KVM (`-accel kvm -cpu host`). Without a usable `/dev/kvm`, `vm-run` fails at qemu; the test
  skips.
- The guest kernel is nixpkgs' default. Its perf/BPF features are as listed in `kernel-config`.
- Guest tools come from `bpftools` (bpftool 7.3, from nixpkgs' kernel tools) and `strace`. The
  caller's PATH comes first, so the devshell's tools win.
- The `just vm-run` recipe quotes arguments with `"$@"`. A plain `{{ARGS}}` substitution would split
  `sh -c '...'` and run part of it on the host.