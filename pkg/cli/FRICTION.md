# Blood friction: bloodhound

Blood 0.0.23. Entries are written as they were hit; the symbolize entries apply here too.

1. A dependency's capabilities must be granted on the dependency edge: `bh_perf` needs `.Scheduler, .Stdio`, so
   `Dep { name: "bh_perf", ..., caps: [.Scheduler, .Stdio] }` (`service_wiring` / "dependency requires
   capabilities ... not granted in Dep"). (The same applied to `bh_store`, which is gone.)
2. `std.sys.Ordering` does not exist: atomics take `std.sync.Ordering.Acquire` / `Release`.
3. Linear sessions in a `Vec`: `Vec.new_linear<T>()`, `push_linear(move s)`, and `for s in sessions`
   (borrow) to poll `Session.fds(s)`, `for s in mut sessions` to drain, `Vec.drain_with(move v) { move x => ... }`
   to close. Reading `for c in Session.read_counters(s)` needs `move` before `push(move c)` (`convention_mismatch`).
4. `scope { ... }` yields a value (the last expression), which is how the collector's `Gathered` leaves the
   scope with the child's exit status.
5. A held child (`HeldChild`) must be consumed on every path. `HeldChild.release` consumes it, so a failing
   release leaves the child held forever (no fallback kill: `release` has already moved the value). Recorded as a
   limit in the README.
6. `std.os.args()` needs `std.sys.Env`, and `std.sys.Env.var` needs it too: `build_report` had to declare
   `needs { std.sys.Env }`. Easy to miss when a helper reads the environment.
7. Signal disposition (`sigaction`) cannot be set from Blood: std has `SIG_IGN` and `LinuxSigaction` types, but no call
   reaches `sigaction`. bh_sys blocks the four forwarded signals and reads them from a signalfd instead, so Ctrl-C
   does not kill bloodhound while it runs.
8. `[1..]` on a `str` gives a view; to keep it past the call use `.clone()` (`basename`).
9. `std.sys.write_text` is atomic and durable (temp file, `fsync`, rename, directory `fsync`): about 50 ms per call on this
   host. For best-effort output use `std.sys.Fs.write(path, std.bytes.of_str(text))`. Blood has no `str.as_bytes()`;
   the checker's hint names `std.bytes.of_str`. Repro: time `std.sys.write_text` against `std.sys.Fs.write` on a 4 KB string.
10. `default_db` probed one name per run with `Fs.exists`, so a directory with N old `<label>-<n>.db` files cost N existence
   checks per run. Std has no directory listing (`std.sys.Fs` lists nothing), so it now doubles and bisects. Repro: 160
   files in `out/bloodhound`; a run with no `--db` took 60 ms, now 28 ms.
11.

## ebpf-run (Blood 0.0.23)

13. **`gather` needs the eBPF libc service in its `needs` and in `provide` at the root.** Adding `bh_bpf.Libc` to
    `dispatch` and `run_target` was the only way the worker's call type-checked; `provide { ..., bh_bpf.Libc }` in
    `main` is the root. Repro: call `BpfSession.open` from a function without `bh_bpf.Libc` in its `needs`
    (`service_wiring`).
