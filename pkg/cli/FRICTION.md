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

## verdict (Blood 0.0.23)

1. `fails { ... }` must follow `needs { ... }`: `fn f() -> str fails { BenchError } needs { std.sys.Fs } {` is a
   `syntax_error` ("`fails { ... }` must follow `needs { ... }`"). Write `needs { ... } fails { ... }`.
   Repro: `priv fn g() -> str fails { E } needs { std.sys.Fs } { "" }`.

2. A `for` over a clone inside a function whose parameter is read gives a misleading location: the
   `convention_mismatch` ("takes argument 2 by move, but this argument is a view") points at the `for` line of
   `for p in a.probes.clone() { probes.push(p) }` inside `run_meta`, not at the caller. The fix was an
   expression: `let probes: Vec<str> = if bpf_active { a.probes.clone() } else { Vec.new<str>() }`. Found in
   `pkg/cli/provenance.blood`.

3. A call that passes a read `str` parameter to a `move` parameter needs `.clone()`, and so does a `move` struct
   field from a read parameter (`moved_read_param`): `plain_run_meta(command.clone(), exe.clone())` and
   `SetFile { command: command.clone() }` in `pkg/cli/sets.blood`. The checker names the parameter, which is the
   right place to change, but the same argument is refused at each call site.

4. No build-time constant for a commit: `blood build` has no way to bake `git rev-parse HEAD` into the binary (checked
   the guide: nothing under env, build info or build constants). bloodhound records its own GNU build-id in every
   manifest instead (`bh_capture.RunMeta.bloodhound_build`). Repro: none; a feature request.

5. `std.hash.xxh64(bytes.view_of(), 0u64)` on a whole ELF file works and is what identifies a target with no build-id.
   Note only: `std.sys.Fs.read_regular_bounded` returns `Bytes`, and `Bytes.len()` is already a `u64` (no `.to_u64()`).

## drill (Blood 0.0.23)

14. **`Map.get` returns a Result here (`NotFound`), so `match m.get(k) { .Some(..) => .. }` is an `unhandled_failure`.**
    The working forms are `m.get(k) ?? default` (used by `span_totals` and `fn_totals`) and `try`. Repro:
    `match index.get(s.name.clone()) { .Some(i) => i, .None => 0 }` in a function with no `fails` row.
15. **`str.to_string()` does not exist.** Use `.clone()` or interpolation (`"${x}"`). Repro: `let u = kind_unit(off).to_string()`
    (`dot_call`).
16. **`std.num.parse_u64` and `parse_f64` fail (`Overflow`, `Malformed`), so a `match` over them needs `try` or `??`.**
    The argument parsers use `parse_u64(v) ?? std.u64.MAX` and check the sentinel, which keeps the usage error in our words.
17. **`try` wraps exactly one failure type.** `match try span_rows(..)` with `fails { std.sys.IoError, arrow.Error }` is
    `type_mismatch`; `let listed: Option<Vec<SpanRead>> = try span_rows(..)` drops both and works. A function that returns
    `Result<Vec<T>, A | B>` does not parse (`expected type argument separator`): use `fails { A, B }`.
18. **A read parameter cannot be moved into the result (`moved_read_param`).** `build_tree(parent: Vec<u64>, ..) -> Tree { parent, .. }`
    needs `move parent: Vec<u64>` and `move` at the call sites; the same for a `for x in xs` that pushes `x` (`for x in move xs`).
19. **`std.json.Value.get` fails with `NotFound` and `as_u64` is an `Option`.** Walking `manifest.json` is
    `try { ... ?.as_u64() ?? 0u64 } catch { _ => Option.None }`. A typed `std.json.decode` cannot take the manifest's
    `tables` object, which is keyed by table name; that is why the reader walks `Value`.
20. **`[a, b].to_vec()` is the way to build a `Vec` from an array in a test** (`[1u64, 2u64]` is `[u64; 2]`, and
    passing it where `Vec<u64>` is expected is `type_mismatch`).
21. **`.clone()` passed to a read parameter copies silently.** `fn f(t: Tree)` borrows its argument, so `f(t.clone())` in a loop deep-copies `t` (here: seven `Vec`s, a `Map` and a `Vec<str>`) on every call, with no warning; the cost showed as `__memcpy` under `__blood_retain_t_Map_…` in a profile. Blood 0.0.23. Repro: `let t = big_tree(); for i in 0u64..n { let x = Tree.function_id(t.clone(), i) }`, against `Tree.function_id(t, i)`: the first is O(n × size). Pass the value and let the read borrow do its job.

## Fingerprint block (run metadata v2)

22. **`std.sys.Fs` has no directory listing.** `blood map 'std.sys.Fs.*' --sig` lists none; the walk is `std.fs_ops.walk_dir(root)` (sorted, depth first, symlinks listed and not followed), found with `blood map 'std.*' --sig | grep walk`. `input_id` uses it to tell a directory from a file (a failed walk is a file). Blood 0.0.23.
23. **`.to_str()` does not exist on `str`.** `g.trim().to_str()` is `no method .to_str on str`; use `.clone()`. `Bytes.to_str()` (for `std.bytes.Bytes`) is the one that returns a `Result`, so `out.to_str() ?? ""` is right there and nowhere else. Blood 0.0.23.
24. **`bh_analyze.hex_u64` is not fixed width** (`hex_u64(1)` is `"1"`, `hex_u64(255)` is `"ff"`), so `"xxh64:${hex_u64(h)}"` is not a comparable hash text. `fingerprint.blood` has `hex16` and `hash_text` (16 digits); `build_id_of`'s xxh64 fallback now uses them too. Repro: `bh_analyze.hex_u64(1u64)`.
25. **A test that reads files needs `provide { std.sys.Host } { ... }`.** My first draft used `provide { std.sys.Fs.Empty }`, which replaces the filesystem with a stub; I did not check what the stub returns, so I switched to `Host`, as `sys_tests.blood` and `elf_tests.blood` do.
26. **A `str` parameter stored into an owned struct must be `move` (`moved_read_param`).** `fn mf(name: str, value: str) -> MetaField { MetaField { name: name, value: value, .. } }` is refused; write `move name: str` and the same for `value`, and pass the literals or `.clone()`. The same rule applies to the test helpers in `env_warnings_tests.blood`.

## verdict2 (Blood 0.0.23)

Found while building the bench sessions (verdict2). Each entry: the gap, a minimal repro, what was done instead.

## 1. No stdout redirect for a spawned workload (blocks per-run log files)

`bench` must send each run's stdout to a log file so the session's verdict line is the only stdout (docs/self-optimization.md
item 8). bh_sys's `spawn_inherit` and `fork_held` pass the child the parent's descriptors; there is no dup2 of a file into
the child (Child has read_raw, close_raw, execve_raw, exit_raw, sigprocmask_raw only).
Repro: `bloodhound bench --abba --runs 4 -- out/fixtures/rfx hot --vs out/fixtures/rfx hot` writes a workload's own output to
bench's stdout (the session verdict is then not the only line). Instead: the spin fixtures in scripts/test.d/verdict.sh print
to stderr. Fix needed in pkg/sys (a `dup2_raw` in Child and a log-fd argument to the spawn).

## 2. No directory listing in std.sys.Fs

`blood map 'std.sys.Fs.*' --sig` has no read_dir / list_dir. The "same pair measured before" warning therefore uses a
registry file (`pairs.txt` in the lock directory, one line per session: gate, a hash of the two binary fingerprints,
session id), read and appended under the bench lock.

## 3. str has no rfind / trim_end_matches; .to_string() is refused on str

`"a/b".rfind("/")` and `p.trim_end_matches("/")` are unbound (`[check] rejected dot_call`); `"x".to_string()` is refused
("use .clone() on str"). Instead: a byte scan with `p.byte(i) == 47u8` (as `basename` in args.blood) and `.clone()`.

## 4. Result.is_ok() and read_text's errors

`std.sys.Fs.read_text(path).is_ok()` in a plain function is refused: read_text raises IoError and Malformed, which must be
handled (`try`, `??`, or a helper). Instead: `read_or_empty(path) != ""` (run.blood).

## 5. A loop over a call's result cannot push its items into a `move` parameter

`for w in after_dashes_warnings(second.view_of()) { run.warnings.push(w) }` is refused (`convention_mismatch`, bloodhound.parse_bench):
the loop variable is a view, and `Vec.push` takes its argument by `move`. Instead: bind the result first, then
`for w in ws { run.warnings.push(w.clone()) }` (the `.clone()` makes the item owned). Found in pkg/cli/args.blood (verdict3).

30. `match try f()` takes one failure type. A call whose function fails with two types is refused with `type_mismatch` ("`try` wraps exactly one failure into a `Result<T, E>` and this call names 2"). Repro: `fn a() -> u64 fails { std.sys.IoError, arrow.Error } { 0u64 }` and `match try a() { .Ok(x) => .Some(x), .Err(_) => .None }` in a function returning `Option<u64>`. What worked: `try { Option.Some(a()?) } catch { _ => Option.None }`, as `read_functions` does (faults.blood: `fault_counts`, `stack_hashes`). Blood 0.0.23.

31. An array literal is not a `Vec` parameter. `heaviest([1u64, 2u64], counts, 3u64)` with `picks: Vec<u64>` is refused with `type_mismatch: expected std.Vec<u64>, found [u64; 2]`. Build the `Vec` with `Vec.new<u64>()` and `push` (faults_tests.blood). Blood 0.0.23.

32. No directory listing in `std.sys.Fs`. `blood map 'std.sys.Fs.*' --sig` lists reads, writes and locks, and no directory reader; `std.os.list_dir` needs `std.os.Libc`, a service the query commands do not otherwise need (not tried); `std.fs_ops.walk_dir(root)` (fails `std.sys.IoError`, returns the entries with `path` and `is_dir`) is the one that works here. Used by hist's sketch listing and by `seal --binaries`. Blood 0.0.23.


## procs (per-process attribution, Blood 0.0.23)

1. A u64 reader on a uint32 column traps at run time, not at compile time: `PrimitiveArray.u64_at` requires
   `byte_width == 8`, so `u64_col(batch, "pid")` on a UInt32 column aborts the query with `requires_violation`
   (blood trap in arrow's array.blood). Workaround: `int_col` (procs_top.blood) reads `u32_at` when `byte_width() == 4`.
   Repro: a table with a `field_u32("pid")` column, then `u64_col` on it, then `top --kind processes`.
2. `try` wraps exactly one failure: `match try f()` where `f` fails with two types is refused (`type_mismatch`).
   Workaround: `let found: Option<T> = try { Option.Some(f()?) } catch { _ => Option.None }` (the form load_tree uses).
3. `Map.get` raises `std.NotFound` on a missing key, so `m.get(k)` in a loop is refused (`unhandled_failure`) unless it
   is `m.get(k) ?? default`. Used the sentinel `?? std.u64.MAX` for "no row".
4. A by-value struct parameter that is returned unchanged is refused (`moved_read_param`): `fn f(w: Window) -> Window { if c { return w } ... }`
   needs `move w: Window` at the definition and at the call.
5. `fork` must sit inside `scope { ... }` in a function that needs `std.tasks.Tasks` (`service_wiring`). The collector's loop
   moved into `collect_all` and `collect` opens the scope around it, forks the argv scanner and joins it.

## export (Blood 0.0.23)

1. A `$` in a string literal interpolates, so a JSON key like `"$schema"` is refused (`unbound_name`: "schema is not
   bound"). Write `$$schema` for the literal `$`. Repro: `let s = "{\"$schema\":1}"`.
2. `Map.get` raises `std.NotFound` (a `fails` row), so `match m.get(k) { .Some(v) => ..., .None => ... }` is refused
   (`unhandled_failure`). Use `m.get(k) ?? default`, or a helper that returns `Option` (`Tree.frame_row` takes a node).
3. `m.insert(k, v)` with a read parameter as `k` is refused (`convention_mismatch`: the callee keeps the argument): pass
   `k.clone()`. Repro: `pub fn f(p: P, m: str) { p.idx.insert(m, 1) }`.
4. `.view_of()` on an array (a literal or a `let xs = [1u64, 2u64]` local) is refused (`dot_call`): pass the array to a
   `[u64]` parameter directly; it borrows.
5. A `.clone()` of a read parameter is a full deep copy, and the checker does not warn. In a per-sample loop over 1.5M
   samples, `Tree.frame_row(t.clone(), n)` and `Tree.node_function(t.clone(), n)` (a tree of 345k nodes) kept the W3
   export running past two minutes (it was cancelled); borrowing `t` took the same export to 0.76 s. Read parameters
   borrow without `.clone()`.
6. Building a per-node key by string concatenation in a loop (`key = "${key}${id},"` for each frame of a deep stack) is
   O(depth²) bytes per node; a key of (first frame id, count) is O(1) per frame. Not a checker issue: a cost to watch
   in hot loops.

12. `?` on an `Option` in a `test` body fails the check: "x? returns the empty or error variant early, so the function must
   return the same enum". Write `find_tool(name) ?? no_tool()` (a stand-in value that fails the assertions) instead.
   Repro: `test "t" { let s = find_tool("x")? }` with `fn find_tool(...) -> Option<ToolSpec>`.
13. A `.None` in an `if`/`else` branch or in a `try { } catch { }` arm needs the enum named (`Option.None`), and a
   `try { ... } catch` that yields a value needs its `let` annotated (`let got: Option<bool> = try {...}`), or the checker
   reports "this target takes 1 type argument, but 0 were written". Repro: `let got = try { Option.Some(true) } catch { _ => Option.None }`.
14. A `fails` clause must follow `needs` (`needs { ... } fails { ... }`): the other order is a syntax error at the clause.
15. A read parameter cannot be moved into a struct literal (`moved_read_param`): `fn with_frame(r: LocksTop, ...) -> LocksTop
   { LocksTop { ..r } }` needs `move r: LocksTop` and `with_frame(move r, ...)` at the call. A `for t in v` element returned
   from the loop is a borrow (`view_escapes`): return `t.clone()`.
16. Two `priv fn`s with one name in one package collide across files. `pkg/cli` had `rel_ms` in commands.blood; a new
   `priv fn rel_ms` in evidence.blood made the build fail with the duplicate's source line shown (the `blood build`
   output went to a `tail` that hid the checker's message), and `out/bin/bloodhound` stayed the previous build. Prefix
   file-local helpers (`ev_rel_ms`). Repro: two files each with `priv fn rel_ms(ts: u64, origin: u64) -> f64`.
17. Stdio can be captured in memory for an in-process call: `provide { std.sys.Stdio.Capture } { dispatch(argv) }` gives the CLI's
   `emit` (stdout) and `eprintln` (stderr) to the caller (`std.sys.Stdio.Capture.stdout_bytes()`), which is how `bloodhound mcp`
   runs each query without a child process (bh_sys has no dup2, so a child's stdout could not be captured). Worked on 0.0.23;
   the layer comes from std/test/layers.blood, so it is a test layer used in a binary.
