# bh_runlog

Writes and reads a run directory (docs/profiler-design.md). The data types are in `types.blood`.

    let w = Writer.create(dir, meta)?               // w.has_pending() says whether a kill can be survived
    w.add_thread(index, tid, pid)                   // before the thread's first event
    w.add_file(file)?  w.add_node(parent, addr)?  w.add_site(site)?     // each returns the number given
    w.add_event(thread, kind, t_ns, dur_ns, site)?  w.add_call(thread, t_ns, dur_ns, blocked_ns, site)?
    let k = w.add_lock(lock)                        // a word waited on: 0, 1, ...
    w.add_wake(wake)?                               // how one wait ended; its sites are of the current epoch
    w.wake_counts(epoch, sums)?                     // cumulative for the current epoch, like totals
    w.wakes_dropped_from()                          // None while every row has been written
    w.flush(from_ns, to_ns)?                        // at least every half second
    w.begin_epoch(epoch)?                           // the tables filled up: start the next, empty
    w.totals(epoch, counts, buckets)?               // cumulative for the current epoch
    w.threads_at(index, list)? w.processes_at(index, list)? w.losses(since)?     // pieces, added up by a reader
    w.threads(list)? w.processes(list)?             // a whole list, each at the index of its place
    w.reductions(..)? w.slowest(..)?                // whole lists
    w.end_thread(index)                             // after its last event
    w.finish(last)?                                 // or w.close()

    let run = scan(dir) { epoch => .. }?            // one epoch's table and counts at a time
    let run = read(dir)?                            // the epochs joined into one tree
    let found = events(run, from_ns, to_ns)?        // found.list, found.cut
    let ended = wakes(run, from_ns, to_ns)?         // ended.list, ended.cut; run.wake_counts, run.locks

Writing needs `std.sys.Fs` and `bh_sys.Sys`; reading only `std.sys.Fs`. A package that depends on this one and
writes runs says `allow_ffi: true` on its `Dep`s for `bh_runlog` and `bh_sys` and provides `bh_sys.Sys.Live`, `Raw` and `Child`.

## What a writer must keep to

- **Numbering.** Files are numbered from 1 over the whole run. Within an epoch, nodes are numbered from 1 (the root, 0,
  is never added) and sites from 0, in the order added.
- **Threads.** An event's `thread` is an index (below 4,194,304) into the list given to `threads`.
- **Samples.** A sample's `dur_ns` is its weight in cycles; it is added to `Counts.ns`.
- **Totals.** Add every event counted before calling `totals`. It flushes first, so a reader that finds a run cut short
  adds the events of later blocks and of `pending` to the last totals.
- **Histograms.** Only waits (kinds 2 to 4) have buckets; use `bucket_of`.
- **Lists.** `threads` and `processes` write pieces: each entry names its index, and what was written last for an
  index stands, so what has ended is written once and what is live is written again now and then. `losses` writes those
  since the last call. `reductions` and `slowest` write the whole list; the last one wins.
- **Epochs.** Nothing may be added to an epoch once the next has begun.
- **Adding** costs no system call and, once the buffers have grown, no allocation. It writes to disk only when
  `pending` is full (1 MiB, about 25,000 events).

A failed write is a `std.sys.IoError`. The file keeps the length it had, so later writes (to `stacks`, after an event
block failed) stay readable. A failed `flush` drops the events it held and keeps the table entries for the next one.
An `add_*` call that fails has still added its item.

## Wakes

- A row (`Wake`) is one wait and how it ended; its sum (`WakeCount`) is of all waits alike in waiter's site, waker's
  site, `how` and lock. A row with `how` = `PIPE_CLOSED` is an observation, not an answer: its `waker` is a child that
  may have ended the wait, and no reader may show it as a waker (docs/profiler-design.md, "A pipe that closed"). The writer does not add rows up: the caller hands it both. Every row added must be in the
  sums given to `wake_counts`, as with events and `totals`. A wait is resolved before its epoch ends.
- Rows are written by the flush after they were added, to the file `wakes`; 16,384 held force a flush. They are not
  in `pending`: a kill loses those of the last interval, never more.
- `wakes` holds at most `WAKES_MAX` (8 MiB) of sections. The first section that would pass it, and every later one,
  is not written; the sums go on. `wakes_dropped_from` is then the earliest end (`t_ns + dur_ns`) of a wait whose row
  is missing, so every wait over before it has its row. The recorder turns it into a `wakes_dropped` reduction.
- The disk budget counts `wakes` with the rest: the recorder adds up every file of the run directory. It is never
  dropped to make room.

## What a reader gets

- `run.wake_counts` are the epochs' sums added up, with run-wide sites (`scan`: `Epoch.wakes`, that epoch's sites).
  Rows written after an epoch's last sums are added to them, as late events are to totals. `run.locks` are
  numbered as `add_lock` numbered them. The writer is given the index of a lock's process; in `run.locks` it is the
  place of that process in `run.processes` (the same when every index was listed, NO_THREAD when this one was not).
- `wakes` returns the rows of waits going on in `[from_ns, to_ns]`, in order of `t_ns`, then thread: the order of
  `events`, where a row's wait has the same `thread`, `t_ns` and `dur_ns`, so the two are joined in one pass. A damaged
  section is left out and named in its `cut`; a torn end of the file is also in `run.cut`. A run without the file has
  no rows.

- `scan` reads `stacks` a section at a time and hands on each epoch (its table, counts and histograms, numbered as
  written, and the waits that may be among the slowest) when the next begins, so that memory does not grow with the
  length of the run. It returns the run without the joined tree. `read` joins the epochs.

- Epochs are joined: nodes with the same parent and address are one node; sites with the same node, leaf, what and call
  are one site. Counts add (`max_ns` is the largest).
- `run.cut` says what was left out: a section of `stacks` that is cut short or fails its checksum, or a block whose head
  does, ends its file there. A missing final record is `run.end == .None`.
- `read` reads each block's head only. A block whose events fail the checksum is found by `events` (`found.cut`), or by
  `read` when it has to count them; the other blocks are unaffected.
- What a killed writer left in `pending` is part of the run: its table entries, and its events as a last block with
  `file == PENDING_FILE`. Nothing is counted twice when the kill fell between writing and emptying `pending`.
- Every thread index in the events has a thread with its `tid` and `pid`, and every such `pid` a process, even when the
  lists are older than the events. Those made up this way have empty names; their times are those of the events a
  reader counted, `run_ns` is 0, and `cut` says how many there are.
- Waits in blocks and `pending` counted after the last totals are also added to `slowest`.
- `events` returns those going on in `[from_ns, to_ns]`, both ends included: `t_ns <= to_ns` and end `>= from_ns`,
  where the end is `t_ns` for a sample and `t_ns + dur_ns` otherwise. They are in order of `t_ns`, then thread. A site
  the reader has no table for is `NO_SITE`.
- `BlockInfo.from_ns`/`to_ns` are the block's interval widened to its events. `size` includes the 16-byte header.

## Files

| Name | Holds |
|---|---|
| `stacks` | sections of kinds 1, 2, 4 to 12 and 14 to 16 |
| `wakes` | sections of kind 13 only; made with the first row |
| `events.0000`, `events.0001`, ... | sections of kind 3 only; a new file starts before one would pass 8 MiB |
| `pending` | what has been added since the last flush (below); removed by `finish` |
| `events.tmp` | only while `drop_middle` rewrites a file; readers ignore it |

Numbers are never reused, so after dropping there are gaps.

## A section

| Offset | Bytes | Holds |
|---|---|---|
| 0 | 2 | `42 48` ("BH") |
| 2 | 1 | kind |
| 3 | 1 | 0 |
| 4 | 4 | stored size, little-endian |
| 8 | 4 | size of the zstd frame's content, little-endian |
| 12 | 4 | CRC-32C of the stored bytes, little-endian |
| 16 | stored size | one zstd frame; for kinds 3 and 13 a head first (below) |

The checksum does not cover the header. A damaged header shows as a wrong magic, an unknown kind, a size that does not
fit, or content that does not parse to exactly its end.

## Encodings

- `int`: LEB128 varint, at most 64 bits.
- `diff(base, x)`: `d = x - base` modulo 2^64, stored as the `int` `(d << 1) ^ (0 - (d >> 63))` (zig-zag).
- `text`: `int` length, then UTF-8 bytes.
- `list`: `int` count, then the items.
- `byte`: one byte.
- `site`: `int` of `(site + 1) mod 2^32`, so 0 means none.

## Kinds

**1 meta** (first section of `stacks`): `int` version (6; 3 to 5 are read too and have no page faults or kinds 14 and 15, 3 and 4 name no thread's creator, and 3 has no kinds 11 to 13; others are refused); list of `text` args; `text` cwd; `int` started_unix_ns;
`text` sampler; `int` period; `int` outside_after_ns; list of `int` traced; list of `text` missing.

**2 table**: `int` epoch; `byte` restart; list of files (`text` path, `text` build_id, `int` size, `int` mtime_ns);
then nodes: `int` number of the first, `int` count n, n times `diff(own number, parent)`, list of new addresses, each as
`diff(previous new address, address)` starting from 0, then n times `int` code;
then sites: `int` number of the first, `int` count m, m times node as `diff(previous node, node)` starting from 0, m times
leaf as `diff(base, leaf)`, where the base is the address of the site's node when that node is in this section and the
previous leaf (from 0) otherwise, m `byte` what, m times `int` (call + 1) mod 2^16. The columns follow one another.

Node addresses come from a **dictionary** that both sides build over all table sections, numbered from 1 in the order
added, at most 131,072 long. Each node has an address number (0 for the root and for an address the full dictionary
left out), and each number remembers the number last seen under it (`expected`, at first 0). For each node in order,
with p the number of its parent's address: code 0 takes the next new address, which gets the next number if there is
room; code 1 is the address numbered `expected[p]`; any other code c is the number `k` with c - 2 = the zig-zag of
`k - p`. Then, unless the node's number is 0, `expected[p]` becomes it. restart 1 empties the dictionary and `expected`
and sets the numbers of the nodes before to 0 (a writer does this after a table section it could not write). The numbers
of nodes are per epoch; the dictionary is not.

**3 event block**: the stored bytes are: the head's length (4 bytes, little-endian), the head, the CRC-32C of the
head (4 bytes, little-endian), then the zstd frame.
Head, not compressed: `int` seq (1, 2, ... in the order written), `int` epoch, `int` from_ns, `diff(from, to)`,
`diff(from, lo)`, `diff(from, hi)` (lo and hi widen from and to to the events), `int` events n; then a list, for
each thread with events in the block, of `int` index, `int` tid, `int` pid.
Frame: `int` groups, then for each `int` thread and `int` count (the counts add up to n); then in that order, by
column: n `byte` kind; n `int` dur_ns; n start times as `diff(end of the group's previous event, t_ns)`, the first
of a group from `from_ns` (end as for `events` above, capped at 2^64-1); n `site`; then for each event of kind
CALL only, in the same order, `int` blocked_ns.

**4 totals**: `int` epoch; `int` seq of the last block counted; `int` count u of sites with a count, then by column:
u times gap (site number minus one more than the previous one's, the first from 0), u times n, u times ns, u times
`diff(ns, max_ns)`, u times blocked_ns; then `int` count b of histogram entries, then by column: b times site as
`diff(previous site, site)` starting from 0, b `byte` bucket, b times n, b times ns.

**5 threads**: list of `int` index, `int` tid, `int` pid, `text` name, `int` start_ns, end_ns, run_ns, blocked_ns, pushed_ns,
samples, stops, `site`-coded creator (from version 5: the index of the thread that made it, none 2^32-1).

**6 processes**: list of `int` index, `int` pid, `int` ppid, `text` name, `text` exe, list of `text` args, `int` start_ns, end_ns.

A reader adds these up: the last entry for an index stands. Thread indexes are those of the events; an index no
entry names (a thread the writer never listed) is made up from the events. Processes are listed in index order.

**7 reductions**: list of `int` t_ns, `int` end_ns, `text` what, `text` detail.

**8 losses**: list of `int` t_ns, `int` records; the sections' lists follow one another.

**9 slowest**: list of `int` epoch, `int` thread, `int` kind, `int` t_ns, `int` dur_ns, `site`.

**10 final**: `int` status (the 32 bits of the wait status), wall_ns, user_ns, kernel_ns; list of counters (`text` name,
`int` value); `int` traced_ns, own_cpu_ns, est_cost_ns, records, samples.

**11 sums of wakes**: `int` epoch; `int` number of the last section of rows counted; `int` count n, then by column: n
`site` waiter's, n `site` waker's, n `byte` how, n `site`-coded lock (none 2^32-1), n `int` count, n `int` ns, n
`diff(ns, max_ns)`. The last one for an epoch stands.

**12 locks**: `int` number of the first; list of `int` process, `int` addr, `int` file, `int` offset. Sections follow
one another.

**13 rows of wakes**: stored bytes are the head's length, head and CRC-32C as for kind 3, then the zstd frame. Head:
`int` seq (1, 2, ...), `int` epoch, `int` rows n, `int` lo (least t_ns), `diff(lo, hi)` (latest end). Frame: `int` n, then by
column, rows in order of t_ns and thread: n `int` thread; n `diff(previous t_ns, t_ns)` from lo; n `int` dur_ns; n
`byte` how; n `site`-coded waker thread; n wake_ns, as `int` when there is no waker and else
`diff(t_ns + dur_ns, wake_ns)`; n `site`-coded lock; n `site` waiter's; n `site` waker's.

**14 resident memory**: `byte` 1 when these replace all points before (the writer thins them as the run grows), else 0;
list of `site`-coded process index (none 2^32-1: the sum over the processes), `diff(previous t_ns, t_ns)` from 0, `int`
bytes.

**15 peaks**: list of `int` process index, `int` bytes of resident memory. The last one for a process stands.

**16 allocations** (of a run made with `--allocs`, once): `text` why there are no numbers ("" when there are); `text`
what allocates besides the C library; `text` watched functions; `int` from_ns; `int` instructions no window could be used
for; list of stacks, each a list of `diff(previous, address)` from 0, the allocator's function first; list of windows, each
`int` instructions of its slot and a list of `int` stack number less the one after the previous, `int` count, `int` bytes
(both estimates for the slot, in sixteenths).

A page fault is an event and a site of kind 9. Its `dur_ns` is the number of faults the record stands for (1 when every
fault is recorded), and it counts in totals and histograms as a sample does.

## pending

A file of 1 MiB mapped into the writer's memory. All numbers are little-endian and fixed in size; unused bytes are 0.
The header is 64 bytes: at 0 the 8 bytes `BHPEND01`; at 8 seq (u32), the number of the last block written when the
records were started, and at 12 their epoch (u32); at 16 the number of the first file (u32) and at 20 of the first
node (u32) the records add; at 24 of the first site (u32); at 32 used (u64), the bytes of records that count.

Records follow one another from byte 64, each stored before `used` is raised over it. A record starts with a u64
whose low byte is its type:

| Type | First u64 | Then |
|---|---|---|
| 1 event | type, kind << 8, thread << 32 | u64 t_ns, dur_ns, blocked_ns, site (40 bytes) |
| 2 node | type, parent << 32 | u64 addr |
| 3 site | type, what << 8, call << 16, node << 32 | u64 leaf |
| 4 thread | type, index << 32 | u32 tid, u32 pid |
| 5 file | type, path length << 32 | u64 build_id length, size, mtime_ns; path and build_id bytes, padded to 8 |

A thread record precedes the thread's first event. To empty `pending`, `used` is set to 0 first, then the rest.

A reader takes the table entries whose numbers `stacks` does not already have (addresses there are written out, not numbered). It takes the events only when no block
on disk has a number above seq (the kill fell before the block was written); they then count as block seq + 1.

## Dropping

`drop_middle(bytes_wanted, keep)` takes the oldest events files other than the oldest and the newest. A block holding an
event equal to one of `keep` in thread, kind, t_ns and dur_ns stays; the file is rewritten with those blocks, or removed.
It returns the bytes freed and the lost intervals (`from_ns`, `to_ns` as written). A block that cannot be read goes.

## Cost

CPU time of one thread on a shared machine, so rough (`bh_runlog_tool bench DIR`): 40,000 nodes, 60,000 sites, blocks of
7,500 events. `add_event`/`add_call` 17 to 30 ns, `add_node` 10 to 25 ns, `add_site` 10 to 17 ns. Adding and flushing
together: 0.10 to 0.18 % of one core at 15,000 events a second, 9.1 bytes an event for random data. `read`: 11 to 12 ms
with 100 blocks and 17 to 19 ms with 1,000. `events` of one second: 0.9 to 1.4 ms. Rows of wakes, random ones: 13 bytes
each on disk, so `wakes` is full at about 640,000; reading that many back takes 40 ms.

## Checks

`blood test pkg/runlog`, and `scripts/test.d/runlog.sh`: `scripts/known/check_runlog.py TOOL` decodes runs from this
description alone and compares with `bh_runlog_tool dump`; with `--kill 200` it kills a writer (`kill -9`) at random
moments and checks each run.
