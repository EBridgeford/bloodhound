# bh_remote

Reads the user call stack of a thread blocked in the kernel, from outside: no ptrace, no stop. x86-64.

    Reader.new()
    Reader.read(mut r, pid: u32, tid: u32, mut ips) -> Got { state, nr, reason }
    Reader.forget(mut r, pid)      // after exec or exit
    Reader.stats(r)

`ips` is innermost first: the exact pc, then return addresses. `state`:

| State | `ips` | Meaning |
|---|---|---|
| `Exact` | the whole chain | every frame proved |
| `Inexact` | the part that was read | `reason` says what is not proved; the last frames of `ips` may be it |
| `Running` | empty | on a CPU, or it ran while being read |
| `Refused` | empty | gone, exiting or not permitted |

`nr` is the system call, or `NO_CALL`. Reading needs the access ptrace would need (the recorder's own children).

## How a chain is proved

- `/proc/PID/task/TID/syscall` gives sp and pc; `/proc/PID/mem` gives the stack.
- The thread's run count (`schedstat`) is read before and after. A changed count drops the chain.
- Frames come from `.eh_frame`, found through `.eh_frame_hdr` and decoded by `bh_unwind` when first needed.
- The kernel does not give rbp. It is computed from the function's instructions and checked against the call
  before `[rbp+8]`. Functions without unwind rules are taken only when that call goes to their start, or when a
  known rbp fits their prologue exactly.
- Each return address must follow a call, and in frames located through rbp the call must reach the function:
  directly, through direct tail jumps, or by a tail jump through a register (the frame left just before it), whose
  target cannot be checked, as that of an indirect call cannot.
- In mappings that can be unloaded, the code before each frame's address is compared with the file's.

Not proved, among others: `alloca` or unknown alignment in a function that needs rbp; an aligned frame where
several values of rbp fit; code without unwind rules reached only by indirect calls; files without
`.eh_frame_hdr`; anonymous (generated) code.

## Cost and memory

One read is a handful of positioned reads. Measured CPU, means over 2,000 to 100,000 reads of sleeping
threads on a shared machine: 4.5 to 8 us for C, Rust and Blood programs of 7 to 29 frames; 9.5 us for a 166 MB
binary. Tables of all files together are kept within 4 MB (estimated sizes of the caches), least recently used
first. Short reads that come again (frame descriptions, the code
before a return address) are served from 64 blocks of 1 KB kept for each open file, on top of that limit (at most
4 MB with 64 files). A file's search table is read 128 KB per read; until then its frames are `table not ready`. Code
analysis is limited to 256 KB per read (`analysis unfinished`). At most 64 processes and 512 threads are
remembered.

## Call `forget`

After exit, to close descriptors. Exec is noticed by itself (the old memory can no longer be read), as are new
mappings (an address in no known one) and replaced libraries (the code differs).

## Check

`nix develop -c bash scripts/test.d/remote.sh` (`BH_BIG=<binary that blocks with argument lsp>` adds the
large-binary timing). `pkg/remote_tool` is its driver and `fixtures/remote/check.py` judges the chains from the
target's ELF files and from the chains the targets recorded themselves.
