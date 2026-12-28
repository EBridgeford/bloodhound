# bh_sys friction (Blood 0.0.23)

1. **`view` on a parameter is rejected.** `pub fn SignalForwarder.fd(view f: SignalForwarder)` gives
   `[load] rejected syntax_error: view goes on the type, not the parameter`. Parameters borrow by default;
   write `f: T`. `view` is for the type (`x: view T`). Fixed in signals.blood.

2. **`.None` has no expected type in a match arm.** `let ce = match try wait_child(pid, false) { .Ok(c) => c, .Err(_) => .None }`
   gives `rejected unsupported_type: .None has no expected type here to name its enum`. `Option.None` gives
   `this target takes 1 type argument, but 0 were written`. The working form annotates the binding:
   `let ce: Option<bh_sys.ChildExit> = match ...`.

3. **Unprovided layers are reported as "unsupported construct: provide".** A root that wrote
   `provide { bh_sys.Sys, std.sys.Host }` got `unsupported construct: provide (bh_unwind_tool.main)`. The missing
   layers (`Sys.Live`, `Raw`, `Child`) are not named. Writing `provide { bh_sys.Sys.Live, bh_sys.Raw, bh_sys.Child, std.sys.Host }`
   fixed it. A message that names the missing layer would have saved the search.

4. **Every libc symbol must be listed in `package.blood`, one bad name refuses every test.** Adding `signalfd` to
   `raw.blood` without the `ffi.symbols` entry made `blood test` refuse 47 definitions with
   `ffi.symbols does not admit C symbol signalfd`. `scripts/test.d/sys.sh` now checks the two lists match.

5. **The first forwarder polled std's watcher on a timer.** `Forwarding` used `std.sys.Signals.open` with `poll_fd`, a
   50 ms `Sys.poll` and a `try_recv` loop on the main thread. Its wait loop is what the overhead gate measured
   (a wakeup per tick on top of the target's run). It is replaced by a direct signalfd (`SignalForwarder`) that the
   collector reads through its existing poll, and the main thread blocks in `wait_child`. The A/B against main is in
   the commit message and the summary.

6. **`std.sys.SigSet` and `std.os.SignalfdSiginfo` are typed, not byte buffers.** `std.os.EpollSys.signalfd` needs a
   `SigSet { words: [u64; 16] }` and reads into `SignalfdSiginfo { words: [u32; 32] }`. Binding libc `signalfd`
   directly with `@ptr [u8]` buffers keeps the offsets (`ssi_code` at 8, `ssi_pid` at 12) in one place.

7. **`blood test` disables the verdict cache for pkg/bpf (and two packages since removed).** The note is
   `test verdict cache disabled for pkg/...: native link inputs could not be resolved`. Not investigated here (the
   cause is not in this package); it means those tests re-run on every `blood test`.

8. **The brief's 8-byte `Ptr<u64>.read` needs `std.Unsafe`.** Only main, tests and @exports may provide it, so the
   ring drains use libc `memcpy` through `Raw` instead. The `Ptr<u64>.read` path was not built or timed.
