# Blood friction: bh_capture

Blood 0.0.23, `arrow` 0.1.0 (f3fc22cb0bea), `sketch` 0.1.0 (not used yet).

1. **`std.sys.Fs.write` fsyncs.** Its doc says it is an atomic replace: temp file, fsync, rename, directory sync.
   Spool files and the meta on the collector's path paid ~4 ms each. Repro: write 256 KiB with `Fs.write`, then
   with `Fs.open(path, OpenHow.Truncate)` + `Fs.write_all(fd, bytes)` + `Fs.close`: 4 ms vs ~0.2 ms.
   Workaround: `capture.blood` `write_file` uses open/write_all/close. Note `Fs.write` takes `Vec<u8>`, so a
   `Bytes` view needed a `clone().into_vec()` copy on the first version.
2. **No unlink or rmdir.** `bh_sys.Sys` and `std.sys.Fs` have no removal call (checked with
   `blood map 'std.sys.*' --sig`). The raw capture cannot be deleted after sealing. Request: an `unlink` and
   `rmdir` binding in bh_sys (or `std.sys.Fs.remove_file` / `remove_dir_all`).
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

