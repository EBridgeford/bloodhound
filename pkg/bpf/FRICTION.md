# Blood friction: bh_bpf

Blood 0.0.23. Items met while writing the loader, the session and bh_bpf_tool. Each has a minimal repro.

1. A read parameter cannot be returned or moved. `fn name_of(name: str) -> str { name }` is refused with
   `moved_read_param` ("cannot move out of read parameter"). The fix is `name.clone()` at the return, or a
   `move name: str` parameter. bh_bpf_tool's `resolve_exe` needed both forms.
2. A parameter moved inside a loop is refused with `use_after_move` on the next iteration:
   `fn f(dir: str, name: str) { let k = 0u64; while k < 2u64 { let c = cat([dir, name]); k = k + 1u64 } }`.
   Clone inside the loop. The same happens with `substr` and `cat` on the same string.
3. `std.os.env(name)` fails with `NotFound`, and `std.os.env_bytes(name)` returns an `Option`. The
   option form is the one to match on when the variable may be absent (bh_bpf_tool reads PATH that way).
4. std has `std.sys.Fs.lstat` and `Stat.mode`, but no stat that follows symlinks in `std.sys.Fs`. An
   executable check on a PATH entry therefore sees a symlink as a symlink and cannot tell whether its
   target is executable. bh_bpf_tool accepts symlinks as candidates (execve follows them). A `stat` in
   `std.sys.Fs` would make that exact.
5. `bh_sys.spawn_held(argv)` execs `argv[0]` with `execvp`, so there is no way to exec a path other than
   argv[0] itself. Resolving the name to its absolute path before the spawn (to stop the PATH probing,
   which the target's strace counts as execve failures) also changes the target's argv[0]. For a shell
   that changes its behaviour (bash run as `sh` takes its POSIX path). A `spawn_held` variant taking the
   exec path separately is the fix; see docs/ebpf.md.
6. Keeping a buffer alive across a raw syscall that reads it: `attach.blood` passes the path buffer to a
   helper `fn keep_buf<T>(_v: T) {}` after the call, so the value is not dropped early. A `defer keep(v)`
   spelling (as the brief suggested) was not used, because the helper states the intent without a
   language feature.

Added with the bh_bpfasm port (version: Blood 0.0.23):

7. Names from another package need their full path: `bh_bpfasm.Asm.new()`, `bh_bpfasm.r0()`, `bh_bpfasm.Label`.
   The programs file has about 450 such references; an unqualified `Asm.new()` is `unbound_name` with a
   hint. A `use` form would make a builder package cheaper to consume.
8. A `mut` parameter takes `mut` at every call, including the call that passes a local: `hist_add(a, ...)`
   where the callee is `fn hist_add(mut a: Asm, ...)` is refused with `convention_mismatch`.
9. `try` wraps one failure type. `match try run(...)` where `run` fails with `SysError` and `BpfError` is
   refused (`type_mismatch`). bh_bpf_tool's `watch` drains with `drain(mut s) ?? default` so that `run` names
   one failure.
10. `Result` has no `unwrap_or`: `expr ?? fallback` is the form that works.
11. A read parameter cannot move into a result (`moved_read_param`), e.g. `report(..., spans: str)` returning
    `cat([..., spans, ...])`: the call passes `spans.clone()`.
12. `open` is a Result; binding it with `let open = BpfSession.open(...)` (no `try`) is refused with
    `unhandled_failure`; `let open = try ...` then `match open` is the form used.

## ebpf-run (Blood 0.0.23)

13. **A libc call made from a pool worker needs `shareable extern service`.** `bh_bpf.Libc` (memset with n = 0, the
    address-of helper) was refused on the collector's fork with `worker_violation` until it was marked
    `shareable`. The call touches no memory and keeps no state, so the mark is correct here; in general every
    worker-reachable foreign binding needs the same review. Repro: `pub extern service Libc { fn f(..) = "memset" }`
    reached from `fork { ... }`.
14. **Ringbuf drain returns bytes, and the framing is not visible to the caller.** `drain` decodes into structs, so
    spooling raw records needed a new `drain_raw` that appends the scratch bytes unchanged (`push_bytes(view_range)`).
    Not a language bug, but the decoder had to be exposed separately as `decode_records` for the seal.
15. **An array literal is refused where a slice is expected.** Blood 0.0.23: `fn f(xs: [str])` called as `f(["a", "b"])` is
    rejected `type_mismatch: expected [str], found [str; 2]`. The exec probe's test helper takes two `str` arguments instead,
    and the argv builders use `Vec.new<str>()` and `push`. Repro: `pub fn f(xs: [str]) -> u64 { xs.len() }` then `f(["a"])`.

16. **`for x in xs` over a parameter needs the parameter to be `move`.** Blood 0.0.23: `fn g(names: Vec<str>)` with
    `for n in names { ... }` is refused `linear_copy` ("needs an xs that this function owns ... a move parameter"); the fix
    is `fn g(move names: Vec<str>)`. Repro: `fn g(names: Vec<str>) { for n in names { let _ = n } }`.
