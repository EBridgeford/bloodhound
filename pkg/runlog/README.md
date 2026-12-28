# bh_runlog

Writes and reads a run directory (docs/profiler-design.md). The data types are in `types.blood`.

    let w = Writer.create(dir, meta)?
    w.table(epoch, new_files, new_nodes, new_sites)?      // before the first block that uses them
    w.block(epoch, from_ns, to_ns, thread, kind, t_ns, dur_ns, site)?
    w.totals(epoch, counts, buckets)?                     // cumulative for the epoch
    w.threads(..)? w.processes(..)? w.reductions(..)? w.losses(..)? w.slowest(..)?
    w.finish(last)?                                       // or w.close()

    let run = read(dir)?
    let list = events(run, from_ns, to_ns)?

## What a writer must keep to

- **Numbering.** Files are numbered from 1 over the whole run. Within an epoch, nodes are numbered from 1 (the root, 0,
  is never passed) and sites from 0, in the order passed to `table`. If `table` fails, pass the same items again.
- **Threads.** An event's `thread` is an index into the list given to `threads`.
- **Samples.** A sample's `dur_ns` is its weight in cycles; it is added to `Counts.ns`.
- **Totals and blocks.** Call `totals` only when every event counted so far has been passed to `block`. A reader adds
  the events of later blocks of that epoch to the last totals.
- **Histograms.** Only waits (kinds 2 to 4) have buckets; use `bucket_of`.
- **Lists.** Each of `threads`, `processes`, `reductions`, `losses`, `slowest` writes the whole list; the last one wins.

A failed write is a `std.sys.IoError`. The file keeps the length it had, so later writes (to `stacks`, after an event
block failed) stay readable.

## What a reader gets

- Epochs are joined: nodes with the same parent and address are one node; sites with the same node, leaf, what and call
  are one site. Counts add (`max_ns` is the largest).
- `run.cut` says what was left out: a section that is cut short or fails its checksum ends its file there. A missing
  final record is `run.end == .None`.
- Totals rebuilt from blocks lack the time blocked inside calls (events do not carry it), and `cut` says so. Waits in
  those blocks are also added to `slowest`.
- `events` returns those going on in `[from_ns, to_ns]`, both ends included: `t_ns <= to_ns` and end `>= from_ns`,
  where the end is `t_ns` for a sample and `t_ns + dur_ns` otherwise. They are in order of `t_ns`, then thread. A site
  the reader has no table for is `NO_SITE`.
- `BlockInfo.from_ns`/`to_ns` are the block's interval widened to its events. `size` includes the 16-byte header.

## Files

| Name | Sections |
|---|---|
| `stacks` | kinds 1, 2, 4 to 10 |
| `events.0000`, `events.0001`, ... | kind 3 only; a new file starts before one would pass 8 MiB |
| `events.tmp` | only while `drop_middle` rewrites a file; readers ignore it |

Numbers are never reused, so after dropping there are gaps.

## A section

| Offset | Bytes | Holds |
|---|---|---|
| 0 | 2 | `42 48` ("BH") |
| 2 | 1 | kind |
| 3 | 1 | 0 |
| 4 | 4 | stored size, little-endian |
| 8 | 4 | raw size, little-endian (of all frames together) |
| 12 | 4 | CRC-32C of the stored bytes, little-endian |
| 16 | stored size | zstd frames: one, or two for kind 3 |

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

**1 meta** (first section of `stacks`): `int` version (1); list of `text` args; `text` cwd; `int` started_unix_ns;
`text` sampler; `int` period; `int` outside_after_ns; list of `int` traced; list of `text` missing.

**2 table**: `int` epoch; list of files (`text` path, `text` build_id, `int` size, `int` mtime_ns);
then nodes: `int` number of the first, `int` count n, n times `diff(own number, parent)`, n times address as
`diff(previous address, address)` starting from 0;
then sites: `int` number of the first, `int` count m, m times `int` node, m times leaf as `diff(previous leaf, leaf)`
starting from 0, m `byte` what, m times `int` call. The columns follow one another.

**3 event block**: two frames.
Frame 1: `int` seq (1, 2, ... in the order written), `int` epoch, `int` from_ns, `diff(from, to)`, `diff(from, lo)`,
`diff(from, hi)` (lo and hi widen from and to to the events), `int` events n, `int` raw size of frame 2.
Frame 2: `int` groups, then for each `int` thread and `int` count (the counts add up to n); then in that order, by
column: n `byte` kind; n `int` dur_ns; n start times as `diff(end of the group's previous event, t_ns)`, the first
of a group from `from_ns` (end as for `events` above, capped at 2^64-1); n `site`.

**4 totals**: `int` epoch; `int` seq of the last block counted; list of sites with a count: `int` gap (site number
minus one more than the previous entry's, the first from 0), `int` n, ns, max_ns, blocked_ns; then list of buckets:
`int` site, bucket, n, ns.

**5 threads**: list of `int` tid, `int` pid, `text` name, `int` start_ns, end_ns, run_ns, blocked_ns, pushed_ns,
samples, stops.

**6 processes**: list of `int` pid, `int` ppid, `text` name, `text` exe, list of `text` args, `int` start_ns, end_ns.

**7 reductions**: list of `int` t_ns, `int` end_ns, `text` what, `text` detail.

**8 losses**: list of `int` t_ns, `int` records.

**9 slowest**: list of `int` epoch, `int` thread, `int` kind, `int` t_ns, `int` dur_ns, `site`.

**10 final**: `int` status (the 32 bits of the wait status), wall_ns, user_ns, kernel_ns; list of counters (`text` name,
`int` value); `int` traced_ns, own_cpu_ns, est_cost_ns, records, samples.

## Dropping

`drop_middle(bytes_wanted, keep)` takes the oldest events files other than the oldest and the newest. A block holding an
event equal to one of `keep` in thread, kind, t_ns and dur_ns stays; the file is rewritten with those blocks, or removed.
It returns the bytes freed and the lost intervals (`from_ns`, `to_ns` as written).

## Cost

CPU time of one thread, on a shared machine, so rough (`bh_runlog_tool bench DIR`): 40,000 nodes, 60,000 sites, 100
blocks of 7,500 events each. Writing blocks: 0.08 to 0.13 % of one core at 15,000 events a second, 8.7 bytes an event
for random data. `read`: 11 to 17 ms. `events` of one second: 0.9 ms. `read` checks every event block's checksum, so it
grows with the run: 37 ms with 1,000 blocks (65 MB).

## Checks

`blood test pkg/runlog`, and `scripts/known/check_runlog.py TOOL`, which decodes runs from this description alone and
compares with `bh_runlog_tool dump`.
