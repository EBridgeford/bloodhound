# bloodhound

Passive, low-overhead observation of compiled Rust and Blood programs: syscalls, CPU and off-CPU stacks,
counters, scheduling and memory behaviour, written to SQLite plus an agent-friendly JSON summary.
Written in Blood. See docs/design.md.

```sh
nix develop -c just test
nix develop -c blood run bloodhound.main -- run --db out.db -- ./my-program args   # (once pkg/cli lands)
```
