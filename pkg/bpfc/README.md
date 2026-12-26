# bpfc

bpfc compiles a Blood probe package to eBPF objects. The probes are ordinary Blood functions; bpfc
takes the linked IR that `blood build --emit ir` produces and turns it into BPF, so the probe source
stays Blood and nothing hand-written in C or LLVM IR is needed.

```
out/bpfc build <probe package dir> --out <dir> [--embed <file.blood>]
```

Per program in the package's `probes.manifest` it writes `NAME.o` (the BPF object) and `NAME.lst`
(the `llvm-objdump -dr` listing). With `--embed`, it also writes a Blood file with one
`pub fn NAME_object() -> Vec<u8>` per program, so bloodhound carries its probes in the binary.
`scripts/test.d/bpfc.sh` rebuilds everything and fails when the committed objects are stale.

## Pipeline

1. `blood build <entry> --emit ir --release -o out/bpfc-work/ir.ll`, then `llvm-link` the shards
   named in `MANIFEST.txt` into one module.
2. Rewrite the module (ir.blood): export wrappers get their probe section, helper calls become
   calls through an integer, map references become map addresses, memory intrinsics become sized
   loads and stores, trap blocks become early returns, and the target attributes are dropped.
3. Per program: `llvm-extract --recursive` of its exports, then `internalize` (keeping only the
   exports and the license), then `opt -O2`.
4. Checks on the optimized IR (check.blood): every call reaches a defined function, a known
   helper id or a constant-size intrinsic; the allocas of all functions together fit 512 bytes.
5. `llc -march=bpfel -mcpu=v3 -filetype=obj`, then the object checks (objcheck.blood): ELF machine
   BPF, license GPL, each export a function in its section, at most 4096 instructions, every helper
   call a known id, every 64-bit immediate a probe map reference.

Any failure stops the build with a message naming the program and, where known, the function or
instruction. A failing object is never written.

## Probe ABI

Exports. A probe is a Blood function, and it becomes a BPF program when its exported name has a
prefix that names the attach point:

| export name | section | attach |
|---|---|---|
| `bh_raw_tp__X` | `raw_tracepoint/X` | raw tracepoint X (for example `sys_enter`, `sched_switch`) |
| `bh_uprobe__X` | `uprobe/X` | entry of a function, X is a label chosen by the probe |
| `bh_uretprobe__X` | `uretprobe/X` | return of the same function |

A program takes one `i64` argument (the context pointer) and returns `i64`. Its code may call only the
functions of its own package, the probe helpers and the probe maps.

Helpers. The probe calls the kernel helpers through the Blood service `Bpf` (pkg/probes/helpers.blood).
The ids (linux/bpf.h `enum bpf_func_id`) that bpfc accepts are:

`bpf_map_lookup_elem` 1, `bpf_map_update_elem` 2, `bpf_map_delete_elem` 3, `bpf_ktime_get_ns` 5,
`bpf_get_current_pid_tgid` 14, `bpf_get_current_task` 35, `bpf_get_current_comm` 16, `bpf_perf_event_output` 25,
`bpf_get_stackid` 27, `bpf_probe_read_user` 112, `bpf_probe_read_kernel` 113,
`bpf_ringbuf_output` 130, `bpf_ringbuf_reserve` 131, `bpf_ringbuf_submit` 132,
`bpf_ringbuf_discard` 133, `bpf_get_attach_cookie` 174.

Any other helper id is a build error. Keys and values are passed as pointers to `@repr(C)` structs.

Maps. The package's `probes.manifest` declares each map as
`map NAME TYPE KEY_SIZE VALUE_SIZE MAX_ENTRIES FLAGS` (TYPE is the `BPF_MAP_TYPE` number). A program
gets only the maps it uses. In Blood, `bh_map_NAME()` is the map's handle.

Map layouts (the key and value bytes the probes read and write):

| map | type | key | value | max | contents |
|---|---|---|---|---|---|
| `targets` | hash | 8 (tgid) | 8 | 4096 | tgid to 1: the processes being observed |
| `inflight` | hash | 8 | 24 | 16384 | tid-keyed {nr @0, start @8, stack @16} for in-progress syscalls |
| `stats` | percpu array | 4 (nr) | 560 | 512 | per syscall: calls @0, errors @8, total @16, max @24, min @32, bytes @40, histogram @48 |
| `stacks` | stack trace | 4 | 1016 | 4096 | kernel stack ids |
| `events` | ringbuf | - | - | 256 KiB | 40-byte records: tid @0 (u32), nr @4 (u32), start @8, dur @16, ret @24, stack @32 |
| `config` | array | 4 | 32 | 1 | bit 0 of flags @0: per-event mode; pid_off @8; tgid_off @16; real_parent_off @24 |
| `negcache` | lru hash | 8 (tgid) | 8 | 16384 | tgid to the task pointer of a tgid known not to be a target (sys_enter lineage) |
| `offcpu_start` | hash | 8 (tid) | 16 | 16384 | {start @0, stack @8} at sched-out |
| `offcpu` | hash | 24 | 8 | 16384 | key {tgid, tid, stack}, value: total off-CPU ns |
| `uentry` | hash | 8 (tid) | 8 | 16384 | entry timestamp of an instrumented function |
| `ustats` | percpu array | 4 | 536 | 1024 | per function: calls @0, total @8, max @16, histogram @24 |

The histogram is a floor(log2) bucket of the duration, bounded by a fixed loop, and the counters use
wrapping arithmetic.

Licence. Every object carries `license = "GPL"`, as the kernel requires for GPL-only helpers.

Traps. A Blood trap (overflow, bounds check, unreachable) is a call to a `__blood_trap_*` function
followed by `unreachable`. bpfc replaces the pair with an early return of the zero value of the
enclosing type, so a failing probe returns quietly rather than aborting the kernel.

## Restrictions (build errors)

- A call to a function that is not defined in the probe, a helper, or an intrinsic with a constant size.
- A call through a function pointer (BPF has no indirect calls).
- A dynamic-sized alloca, or allocas over 512 bytes of stack in total.
- A 64-bit immediate that is not a probe map reference.
- More than 4096 instructions in one program.
- An unknown helper id, a trap intrinsic that survived the rewrite, or a non-GPL license.

## Verification

The kernel load is not tested here: that needs a root VM, which this environment does not have. The
objects are verified statically (the object checks above and the listings in `.lst`). Loading and
running them on a kernel is the next step once a VM is available.

## Layout of this package

- `ir.blood`: the module rewriter (helper table, map references, memory access, traps, wrappers).
- `check.blood`: the checks on the optimized module (calls, stack budget).
- `elf.blood`, `objcheck.blood`: the ELF reader and the object checks.
- `build.blood`: the driver (runs blood, llvm-link, llvm-extract, opt, llc, objdump).
- `embed.blood`: writes the embedded Blood file.
- `manifest.blood`: parses `probes.manifest`.
- `*_tests.blood`: unit tests (`blood test -k bpfc`).
