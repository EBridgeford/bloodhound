# Blood friction: bh_capture

Blood 0.0.23, `arrow` 0.1.0 (f3fc22cb0bea), `sketch` 0.1.0 (not used yet).

1. **`std.sys.Fs.write` fsyncs.** Its doc says it is an atomic replace: temp file, fsync, rename, directory sync.
   Spool files and the meta on the collector's path paid ~4 ms each. Repro: write 256 KiB with `Fs.write`, then
   with `Fs.open(path, OpenHow.Truncate)` + `Fs.write_all(fd, bytes)` + `Fs.close`: 4 ms vs ~0.2 ms.
   Workaround: `capture.blood` `write_file` uses open/write_all/close. Note `Fs.write` takes `Vec<u8>`, so a
   `Bytes` view needed a `clone().into_vec()` copy on the first version.
2. **No unlink or rmdir in std (resolved in bh_sys).** `std.sys.Fs` has no removal call (checked with
   `blood map 'std.sys.*' --sig`). `bh_sys` now binds `unlink` and `rmdir` (`remove_file`, `remove_dir`), and
   `remove_raw` uses them after sealing.
3. **A `fork` job cannot take a non-Shareable local by move or borrow.** `gather` could not hand the fault-id `Vec`
   to the live replayer: "cannot move a non-copy or linear outer local into a fork job". Workaround: write
   `faults.txt` before the fork and let the replayer read it. Atomics and `str` clones are fine.
4. **Dictionary arrays need a `PrimitiveArray` for keys.** `Int32Builder.finish()` returns `arrow.Array`, so
   every dictionary column unwraps `Array.Primitive` (`primitive_of`, which `fails { arrow.Error }` because
   there is no panic or unreachable in the language). Repro: `DictionaryArray.from_parts(.., builder.finish(), ..)`
   does not type-check. A `from_parts` taking an `Array` would remove the unwrap.
5. **`arrow.Error` propagates through every writer.** `RecordBatch.new` and `col_dict` fail, so each writer
   function needs `fails { arrow.Error }` and a `?` at each call. Acceptable, but it spreads.
6. **No `panic` or `unreachable`.** Only contracts and `fail` are available in functions that return values.
7. **`str` has no `+`.** Use interpolation: `"${a}${b}"`.
8. **Caps flow through deps.** `bh_perf` needs `.Scheduler, .Stdio`, so `bh_capture` (and `bh_cli`) need them in
   the Dep entry and in their own caps ceiling.
9. **Partial moves out of a struct in a `fork` body.** Fine as long as the moved field is not used later; the
   run path passes `g.capture` by read borrow to seal instead.

## ebpf-run (Blood 0.0.23)

1. **`Map.get` and `Vec.pop` fail with `std.NotFound`, while `Map.remove` returns an `Option`.** The same
   miss is a `Result` in one place and an `Option` in the other, so `match` on `get` needs `match try` and on
   `remove` a plain `match`. Repro: `let v = m.get(k)` in a function without `fails` is refused with
   `unhandled_failure`; `let v = m.remove(k)` is accepted. The working pattern for taking a value out of a map without
   copying it is `let u = m.remove(k) ?? Unwinder.new(...)` and `m.insert(k, u)` after the use.
2. **A call on a read parameter that the callee keeps is refused (`convention_mismatch`).** `for s in xs` over a
   `Vec` hands out views, so `out.push(s)` fails. Repro: `fn f(xs: Vec<T>) { let out = Vec.new<T>(); for x in xs { out.push(x) } }`.
   The fix is `for x in move xs` (or `move` on the parameter). `for x in move call()` needs an owned value.
3. **Interpolation cannot contain escaped quotes.** `"${pj}${v.join(\", \")}"` is a syntax error; build the inner text
   in a `let` and interpolate the name.


## drill (Blood 0.0.23)

- **The `sketch` package's `Kll` keeps no sum (inadequacy).** A latency sketch answers count, min, max and quantiles, not the
  total. `Kll.*` in `blood map 'sketch.Kll.*' --sig` has no `sum`. Worked around: `sketches.blood` writes the exact total
  in a 16-byte header before `Kll.to_bytes()`, documented in `docs/tables.md`. Repro: `blood map 'sketch.Kll.*' --sig`.
- **`Kll.new`, `add`, `quantile` and `min`/`max` all fail `sketch.Error`.** They are wrapped in `match try` and
  `try { ... } catch { _ => Option.None }`; a sketch with no samples is answered without a query (`Kll.is_empty`).
- **`Kll.quantiles([0.5, ..])` takes an array literal of `f64`**, and `Kll.from_bytes` takes a `bytes[a..b]` slice; both work.

## Fingerprint block (run metadata v2)

10. **A new field with a default keeps old JSON decoding, but only if the nested struct's own fields all have defaults.** `RunMeta.env: EnvMeta = EnvMeta {}` with every `EnvMeta` field defaulted lets a v1 `manifest.json` (no `env`, `binaries` or `inputs` key) decode with the defaults. Tested in `meta_tests.blood` (a v1 literal). I did not test a nested struct without defaults. Blood 0.0.23.


## procs (per-process attribution, Blood 0.0.23)

1. No directory listing: `std.sys.Fs` has no read_dir, and pkg/sys has no getdents wrapper, so enumerating `/proc` is not
   possible from std. The argv scanner walks the target's tree through `/proc/<pid>/task/<pid>/children` instead (a
   kernel file present on this host; it misses children forked from a non-main thread). A std `read_dir` would close that.
2. `std.sys.Fs.read_text` on a procfs file returns an error for a gone process and for invalid UTF-8 alike, so both
   read as "gone" (`?? ""`). An argv that is not UTF-8 is counted as a gone read in procscan.json.
3. Struct fields of a `Map<u32, str>` inside `Capture` are fine, but `Capture` literals must list every field: the
   scanner's fields were added to `Capture.new` (reopen goes through it).
4. `scope { }`: a `fork` inside the collector needs the collector to be a function with `needs { std.tasks.Tasks }` (see
   pkg/cli/FRICTION.md, procs 5).

## seal-perf2 (Blood 0.0.23)

1. `arrow.FileWriter` streams the batches (`write_batch`), but `finish` returns the whole file's bytes (`std.bytes.Bytes`), so
   the output of a table is held in memory until it is written. Streaming bounds the batch arrays a table holds, not the
   file. A writer that flushes each batch to the file as it is written would bound both. (pkg/capture/tables.blood
   `file_writer`, `finish_file`; the samples, events, counters, spans and stack_totals writers stream.)
2. Peak RSS of `bloodhound seal` on the frozen-scale W3 capture (1.55 M samples, 375 k stacks) is set in symbolize, not in the
   writers: RSS is 231 MB after the replay, 858 MB at the end of symbolize_warm, and 644 to 720 MB after it. The table
   writers do not raise the peak. Inside symbolize_warm the module loads (resolve_module, one module at a time) and the per-slot templates and frame rows are the
   candidates; this piece did not split them further (pkg/symbolize, pkg/dwarf are not in its ownership).
