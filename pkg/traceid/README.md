# bh_traceid

The kernel's trace IDs (`perf_event_open` type 2 `config`) for system call entry and exit, found and verified by an
ordinary user. Tracefs lists them for root only.

## API

```blood
let ids = bh_traceid.find(home, ["futex"])        // needs { bh_traceid.Probe, std.sys.Fs }; never fails
ids.found      // { name, nr, enter, exit }
ids.missing    // { name, reason }, the reason one sentence
ids.held       // the verified counters, still open
bh_traceid.Ids.release(move ids)
```

`call_names()` is the list for `--calls`. The caller provides `bh_traceid.Probe.Live` with `bh_sys.Sys.Live` and
`bh_sys.Raw`, and depends on this package with `allow_ffi: true`. `Ids` is linear.

**Release late.** Closing a trace event nobody else holds waits for the kernel (10 to 50 ms each) and makes other
processes' opens of trace events wait too. While `ids` holds them, opening and closing the same events costs
microseconds, so release after the recorder has opened its own, or once the target has exited. `find` may be called at any time,
also while recording. `held` gives the descriptors, so that a caller can leave the wait of closing them to a child.

## How an ID is found

1. `/proc/kallsyms` lists the event table in the order in which IDs are handed out, so an ID is a base plus the
   entry's rank among entries that get one. Entries without one: calls with no x86-64 number, and ftrace's own records.
2. The guess is opened as a counter on the calling thread. It must count exactly 7 harmless calls, and not three other
   calls made with them. Its partner (exit for entry) must do the same. A wrong guess is followed by its neighbours,
   two apart, within 48 wrong opens for the whole `find`.
3. `exit_group`, `fork` and `vfork` cannot be repeated. They are placed between two verified neighbours that agree on
   the base.

## Cache

`$BLOODHOUND_HOME/trace-ids`, written whole and renamed into place. In the boot that wrote it, one open and count
confirms each entry. After a reboot of the same kernel its IDs are first guesses only.

## Tool

`blood build bh_traceid_tool.main` (`pkg/traceid_tool`), then `traceid_tool HOME [--calls | NAME...]` prints `name number enter exit` and the time
to find and to release. `scripts/test.d/traceid.sh` checks it on the running kernel.

The list of calls without a number was checked on Linux 7.4 only. On another kernel a wrong rank costs wrong guesses;
it cannot produce a wrong ID, except for the three placed calls if two errors between their neighbours cancel.
