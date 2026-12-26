# bh_unwind_tool: CFI unwinding on real perf samples

`out/unwind-tool -- PROGRAM [ARGS]` starts PROGRAM held, opens one sampling ring per CPU on it (perf, `enable_on_exec`,
`REGS_USER` = rip, rsp, rbp, rbx, r12–r15, `STACK_USER` = 16384 bytes, `CALLCHAIN`), records its exec mappings, then
unwinds each sample twice: with `bh_unwind` (CFI with frame-pointer fallback) and with a plain frame-pointer walk. Both
are compared with the kernel's callchain. Per-sample lines go to stderr (`sample N DEPTH I MODULE LINK HOW`), with the
module path and the link address (module-relative, the address llvm-symbolizer takes); the summary is a `report {json}`
line, and a replay timing a `replay {json}` line.

## Results (out/unwind, this machine, SAMPLE_HZ 999)

| run | samples | exact vs callchain | frames by CFI / FP | notes |
|---|---|---|---|---|
| rfx, frame pointers (`hot`) | 1021 | **100 %** | 9394 / 0 | the required ≥99 % check |
| rfx, no frame pointers (`hot`) | 1023 | n/a (callchain is FP-based) | 9416 / 0 | CFI reaches `main`, `_start`; FP-only walk stops at 5.1 frames per sample |
| rfx, small-writes (libc `write`) | 55 | 100 % | 550 / 0 | a libc leaf; the stack reaches `main` and `_start` |
| bfx (Blood) | 1022 | 16 % | 5312 / 1022 | see the open issue below |

The no-frame-pointer run is symbolized in `scripts/test.d/unwind.sh`: the deepest sample goes
`rfx::warm_spin` → `rfx::hot_path_parent` → `rfx::hot` → `rfx::main` → the std start frames → `main` → `_start`.

### Open issue: bfx past `main`

`bfx`'s `main` (link 0x81550, size 158) has **no FDE** in `.eh_frame` (the table has 1007 FDEs; those covering
Blood code are small thunks), so the step out of `main` falls back to the frame pointer. The FP step is correct for
Blood's frames, but the libc frame it reaches (`__libc_start_call_main`) uses a different frame base than the one
restored, so every frame after it is wrong. The frames up to `main` match. This is missing CFI in the Blood
compiler's output, not an unwinder bug; it needs a request to emit `.eh_frame` for all functions. Until then bfx
stacks are exact to `main` only, and the test script does not assert on bfx.

## Overhead of STACK_USER sampling

Per sample the kernel writes the register set (8 × 8 B), the 16384-byte stack snapshot, and the record header and
sample fields (~40 B), about **16.5 KB per sample**. Measured: `stack_bytes_total / samples = 16384` exactly. At the
999 Hz sampling rate that is about **16.4 MB/s per sampled CPU**, which is large: the stack copy dominates.

**Recommended default: 16 KB** for the proof (every frame in the rfx and bfx runs fit, `stack_truncated` is 0). A
smaller default has not been measured, so it is not recommended here. Use `stack_truncated` in the report to test a
candidate size on a real workload before lowering it.

## Build and run

```
nix develop -c bash scripts/test.d/unwind.sh
```

The script runs `blood test pkg/unwind`, builds the tool and the three fixtures (rfx, bfx, and rfx-nofp built with
`RUSTFLAGS="-C force-frame-pointers=no"` in `out/rfx-nofp-target`), runs the four sampling runs, and asserts that rfx
matches the callchain on ≥99 % of frames, that the no-frame-pointer CFI reaches deeper than the FP walk, and that the
deepest no-frame-pointer stack symbolizes through `main` to `_start`.

## Limits

- Perf rings are per CPU: a per-task ring with `cpu = -1` and `inherit` cannot be mapped (EINVAL), and 256 pages per
  ring exhausted the per-user locked-memory limit (EPERM on later CPUs), so `RING_PAGES` is 32.
- Ring drain order across CPUs is not fixed, so the tool collects every record first and applies mmaps before samples.
- The ring reader is `bh_sys.Sys.perf_ring_drain` with a C shim in pkg/sys; it is outside this package. See requests.
