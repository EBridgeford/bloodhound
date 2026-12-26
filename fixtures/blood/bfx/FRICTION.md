# FRICTION (bfx, Blood 0.0.23)

Entries are things that cost time or needed a workaround. Each has a minimal repro.

## 1. Test and main services are not discoverable from the guide

Blood 0.0.23, `blood guide std`. A test that calls `std.sys.Fs.open`, `std.sys.Process.run` or
`std.time.sleep` is refused with `service_wiring`, and the hint names the layer to provide but not where it
is defined. The defaults were found with `blood map 'std.sys.*' --sig | grep layer`: `std.sys.SystemFs`,
`std.sys.SystemProcess`, `std.sys.Clock.Live`.

```blood
test "x" { let r: Option<()> = try std.sys.Process.run(std.sys.command("true")) }   // refused
```

## 2. Catching one of several failure types needs a catch-all arm that passes on

```blood
try { run(args)?; 0u8 } catch { Usage.Missing => 2u8 }   // refused: non_exhaustive_match on std.sys.IoError
```

The fix is `_ => ?`, which passes the rest on. `e => { eprintln("$e"); 1u8 }` is refused too, because a catch-all
that covers several types can only ignore the error or raise it again. A message that prints the error needs
one arm per type.

## 3. `try` only wraps one failure type

`let x = try num_arg(...)` where `num_arg` fails with two types is refused (`type_mismatch`). Writing
`let x: Option<T> = try ...` drops both. The compiler's hint names this form; it drops the error value, so a message
that prints it needs a `try` per type.

## 4. Name guessed from the time module

`std.time.from_millis` does not exist (`unbound_name`). The constructor is `std.time.millis(i64)`, and its field
`ns` is private to `std`. `blood map 'std.time.*' --sig` shows it.

