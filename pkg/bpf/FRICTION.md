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
7. The bpfc driver calls `llvm-link` from PATH and reports "could not run llvm-link" outside the devshell.
   Not a Blood problem, but the first failure to hit when running bpfc by hand.
