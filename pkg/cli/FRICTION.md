# Blood friction: bloodhound

Blood 0.0.23. Entries are written as they were hit; the symbolize entries apply here too.

1. A dependency's capabilities must be granted on the dependency edge: `bh_perf` needs `.Scheduler, .Stdio`, so
   `Dep { name: "bh_perf", ..., caps: [.Scheduler, .Stdio] }` (`service_wiring` / "dependency requires
   capabilities ... not granted in Dep"). Same for `bh_store` (`caps: [.Fs]`).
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
7. Signal disposition cannot be set from Blood: std has `SIG_IGN` and `LinuxSigaction` types, but no call
   reaches `sigaction` (`std.os.Libc` is not a `sigaction`). Ctrl-C therefore kills bloodhound (see the request).
8. `[1..]` on a `str` gives a view; to keep it past the call use `.clone()` (`basename`).
