# Self-observation: bloodhound observes bloodhound

This is the check that bloodhound can observe bloodhound, the known-good observer that the self-optimization loop
runs with, and what `run` does with child processes. Everything here is reproduced by `scripts/test.d/selfobs.sh`
(run by `just test-scripts`, in the devshell); its artefacts are under `out/selfobs/`.

## Pieces

| file | what |
|---|---|
| `scripts/pinned-bloodhound [COMMIT]` | builds a commit's release bloodhound (`--release --symbols`) into `out/pinned/<sha>/bloodhound` and prints the path. Idempotent: an existing build of the same sha is reused. The build runs in a detached scratch worktree under `out/pinned/` (removed after), so the working tree is untouched. |
| `scripts/pinned-bloodhound.rev` | the default commit: the observer for the loop. Currently `e0bac3ea` (the base of this piece). Bump it on purpose, when a new observer is trusted. |
| `scripts/test.d/selfobs.sh` | the gate: host checks (perf tier, unprivileged) and VM checks (eBPF tier, skipped without `/dev/kvm`, same rule as `e2e.sh`). About 35 s here, the VM part included. |
| `scripts/test.d/selfobs/check.py` | the checks (`host DIR`, `vm DIR`), reading the run directories with pyarrow through `uv run`. |
| `scripts/test.d/selfobs/job.sh` | the VM job (root, in the KVM VM): the nested eBPF run, two unrelated instances, and the compiler-like tree. |
| `scripts/test.d/selfobs/aslr.py` | runs a command with address randomization on (see "Address collisions"). |

Commands:

```sh
nix develop -c scripts/pinned-bloodhound            # out/pinned/e0bac3ea.../bloodhound (built once)
nix develop -c bash scripts/test.d/selfobs.sh       # the whole gate
P=$(nix develop -c scripts/pinned-bloodhound)
python3 -I scripts/test.d/selfobs/aslr.py "$P" run --out out/selfobs/outer -- \
    out/bin/bloodhound run --out out/selfobs/inner --quiet -- out/fixtures/rfx hot 300
```

## 1. The pinned observer

`scripts/pinned-bloodhound` builds `e0bac3ea` (the base) in 23 s from a cold scratch worktree. A second call returns
the same path without building (the gate checks the mtime is unchanged). The pinned binary is what runs the outer
side of every nesting below; the inner side is the working tree's `out/bin/bloodhound`.

## 2. Self-observation on the host (perf tier)

Command: `pinned run -- out/bin/bloodhound run --out out/selfobs/inner -- out/fixtures/rfx hot 300` (`--quiet` on both).

- **The inner run is correct.** rfx hot order is `hot_spin` 69.8 %, `warm_spin` 20.0 %, `cold_spin` 10.1 % (the
  scenario's 70/20/10), `lost` 0, exit 0.
- **The outer run is sane, with Blood names and file:line from the release build.** Its on-CPU samples are dominated
  by the target tree, so the top function is rfx's `hot_spin` (68 %). The inner bloodhound's own functions follow at
  0.05–0.4 % each, with Blood names and locations in `pkg/...` (`bh_dwarf.read_fn` at `pkg/dwarf/unit.blood:97`,
  `bh_dwarf.parse_lines`, `bh_perf.sleep_ms_...`). Its own work was about 2.8 % of the outer's on-CPU samples
  (30 of 1079 in the measured run). So the outer shows bloodhound's self-profile only as a small share of its tree.
  To profile bloodhound's own work, use a run whose target is bloodhound (a query or a seal), not the nested tree.
- **Exit codes pass through.** A passing target exits 0 through both levels; `rfx nosuch` (status 2) exits 2 through
  both levels (`selfobs.sh` checks both).
- **Threads and off-CPU.** The outer's threads table lists the inner bloodhound's pid (comm `bloodhound`) with its
  main thread and four helper threads (comm empty), plus rfx's pid (comm `rfx`). Off-CPU samples come from the
  helper threads (the collector and the replay thread), so the outer sees them block.

Perturbation (`rfx hot 200`, medians of 5 wall runs; the target phase from `BLOODHOUND_TIMING`):

| run | time |
|---|---|
| rfx alone, wall | 1714 ms |
| under the inner bloodhound, wall (setup, sealing included) | 1741 ms (+1.6 %) |
| under the inner bloodhound, target phase | 1721 ms |
| under the outer and the inner, target phase | 1735 ms (+0.8 % over the inner alone) |

The inner's lost counts are 0 in all five nested runs, and its spool is about 266 KB. The gate's loose bound is 1.5×
(its own noise is 2–3 points, so it is not a tight number). The outer adds about 1 % to the inner's target phase.

## 3. Nesting in the VM (eBPF tier, two instances)

`scripts/test.d/selfobs/job.sh` runs as root in the KVM VM, with eBPF on at every level:

- **Nested:** `pinned run -- bloodhound run -- rfx small-writes 5000`. The inner's syscall totals and spans equal
  `strace -f -c` of rfx alone name by name, call and error counts: 5090 calls, 31 errors, and the same per-syscall
  numbers. The outer's spans come from exactly two pids, the inner bloodhound (its collector and replay threads) and
  rfx. The rfx pid's spans equal strace after rfx's `execve`. Before it the outer also sees 5 calls that the held
  spawn makes in the child (`rt_sigprocmask` ×2, `set_robust_list`, `close`, `read`), because the outer follows the
  child from its fork and the inner's session attaches only at the exec. Its totals equal its span count (no drops).
- **Two unrelated instances side by side:** `bloodhound run -- rfx small-writes 3000` and `... 7000`. a has 3090 spans
  (strace: 3090), b has 7090 (strace: 7090). Each run's spans come from its own target pid only, the pid sets are
  disjoint, and no threads row is shared. No cross-talk.
- **Compiler-like tree:** `sh -c 'clang -O1 -c gen.c -o gen.o && clang -fuse-ld=lld gen.o -o gen'` (2000 generated
  functions) under eBPF: the total is 5495 calls against strace's 5486 (+0.2 %; clang and lld are multi-threaded, so
  the two runs differ a little, and the gate allows 2 %). The tree's pids are the sh driver, clang (driver and cc1,
  comm `clang`), the lld thread pool (comm `ld.lld`) and the Nix wrappers (comm truncated to `/nix/store/dq6g`).

## 4. Child processes: what `run` does

Both tiers follow forks and execs of the target. The perf tier opens its events with `inherit`, and the eBPF tier
follows lineage through `task_newtask`/`real_parent` (`docs/ebpf.md`). Measured:

| target | perf tier (host) | eBPF tier (VM) |
|---|---|---|
| `sh -c 'rfx hot 100; bfx small-writes 2000'` | rfx's samples (hot_spin 70 / warm 20 / cold 10) are named; bfx is a pid of its own (sh execs its last command in place, so its comm is `bfx`) | not run on its own; the clang tree below is the eBPF case |
| `sh -c 'clang ... && clang -fuse-ld=lld ...'` (VM) | — | per-pid spans for the sh driver, clang, cc1 and the lld pool; totals within 0.2 % of strace |
| `blood build bfx.main` (host; Blood shells out to clang and lld) | the samples cover the children: bash, ld-linux, libc, libLLVM (29 frames, all named), ld.lld, clang-21, libclang-cpp | not run: see below |

Symbolization of the children's modules (host, `blood build`, 246 on-CPU samples): `libLLVM`,
`libclang-cpp`, `ld.lld`, `clang-21`, `bash` and `libc` are named. In the VM clang run, all 3292 libLLVM frames
and all 687 libclang-cpp frames are named.

What is missing, and what it would take:

1. **Process identity.** The tables carry `tid` (samples, spans) and `threads.pid`, and the threads' `comm` is the
   only name of the executable: 15 characters, empty for non-main threads, and the Nix wrappers report a truncated
   store path (`/nix/store/dq6g`). The exe path and argv are not recorded. It would take exec events: the perf
   tier's MMAP2 for the exec (already decoded, deduplicated for mappings), and an `exec` record per pid (exe path, argv,
   ppid), and a `processes` dimension table (pid, ppid, exe, argv, start, end).
2. **A process dimension in the tables and `top`.** Samples have no pid, only tid. Adding `pid` (or a `process_id`
   through `threads`) to samples and spans, and `top --by process` (or `--pid`) for per-process rollups, would give
   "which child is the bottleneck" without a query over threads.
3. **Address collisions across processes (a correctness gap, not fixed here).** `pkg/symbolize` keys a mapping by
   address alone: "Stacks carry no pid, so when two processes map the same address the latest mapping wins". With
   address randomization off, every PIE program maps at `0x555555554000`, so one process's samples are named from
   another's image. Reproduced: `bloodhound run -- sh -c 'rfx hot 100; bfx small-writes 2000'` run in the devshell
   (which sets `ADDR_NO_RANDOMIZE`: `/proc/self/personality` is `0x40000`) names rfx's 888 samples `bfx+0x1b088`;
   the same command outside the devshell names them `rfx::hot_spin` (12 of 12 runs). The gate therefore starts its
   observed runs through `aslr.py`, which clears the personality bit. The fix in bloodhound is a pid-aware stacks
   trie (the stack ids carry the pid) or per-process mapping lookup at seal, which changes the stacks table. That is
   bigger than a small fix, so it is reported, not done.
4. **Stripped toolchain.** `/nix/store/…-blood-0.0.23/libexec/blood/blood` has no `.symtab` and no `.debug_info`
   (checked with readelf): 864 of the 1315 frames of a `blood build` are unnamed, and they are 54 % of its on-CPU
   samples. That is toolchain packaging (keep the symbol table in the Nix package), not bloodhound. Until then, a
   self-profile of the Blood compiler has no names.
5. **`blood` cannot run in the test VM.** The Blood driver is a generic dynamically linked binary, and the NixOS VM
   refuses it ("Could not start dynamically linked executable", from nix-ld's stub). The VM check uses clang and lld, the
   processes Blood starts, through `sh`.
6. **No per-executable summary.** `hot_functions` and `top` rank functions across the whole tree. A child's functions
   sit in the same ranking as the target's, and the only way to tell them apart is the module in the frames table.

## Bugs found and fixed

- **Off-CPU labels (`pkg/cli/collect.blood`, one line).** `open_ebpf` set `offcpu = on && opts.off_cpu` without
  checking that a session opened. When the eBPF tier was denied (EPERM, the usual unprivileged case), the manifest said
  `"offcpu": "ebpf"` and the samples table labelled the perf tier's off-CPU rows `off_cpu_bpf`. The fix requires an open
  session: `offcpu && sessions.len() > 0`. The gate checks it (`inner (eBPF inactive): ... samples are off_cpu`).

## Address collisions and the devshell

`nix develop` runs with `ADDR_NO_RANDOMIZE`, so all PIE binaries of one tree map at the same addresses. `aslr.py`
clears the bit for the observed command (it is inherited). Only the observed runs of `selfobs.sh` use it. A user who runs
`bloodhound run -- sh -c ...` inside the devshell gets the misnaming above until the symbolizer is pid-aware.

## Numbers in one place

- Gate: `selfobs.sh` passes on repeated runs (three full runs green after the last change). The whole gate takes about
  35–40 s here with the VM part (the pinned build is cached after its first 23 s).
- Inner lost counts: 0 (perf), in every nested run.
- VM syscall agreement: rfx 5090 of 5090 (exact, per syscall); a 3090 of 3090; b 7090 of 7090; clang tree 5495 vs 5486.

## Requests and friction

- `pkg/symbolize` (not this piece): pid-aware mapping (the report's item 3).
- The one-line fix in `pkg/cli/collect.blood` changes only the perf-tier-with-denied-eBPF labels; the eBPF path (session open) is unchanged.
- Toolchain packaging: keep `libexec/blood/blood`'s symbol table (item 4).
- Blood friction: none new. The only Blood edit is one `let` in `pkg/cli/collect.blood`.
