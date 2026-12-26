# bh_sqlite

A write-only SQLite 3 file writer in pure Blood. It produces files that `sqlite3` opens and checks
(`PRAGMA integrity_check` and `quick_check` return `ok`); it never reads a database back.

## API

```
let w = Writer.new()
let t = Writer.create_table(mut w, "t", "CREATE TABLE t(a INTEGER, b TEXT)", ["a", "b"])
Writer.create_index(mut w, "t_b", t, [1u64], "CREATE INDEX t_b ON t(b)")?   // fails SqliteError
Writer.insert(mut w, t, [Value.Int(1i64), Value.Text("x")])?                  // rowid = 1, 2, ...
Writer.create_view(mut w, "v", "CREATE VIEW v AS SELECT a FROM t")
let image: Vec<u8> = Writer.finish(mut w)                                     // the whole file
write_file("out/x.db", image.view_of())?                                      // needs std.sys.Fs
```

- `Value`: `Null | Int(i64) | Real(f64) | Text(str) | Blob(Vec<u8>)`.
- `create_table(name, create_sql, columns)`: `create_sql` is stored verbatim in `sqlite_schema`; the
  writer does not parse it. `columns` are the names; every insert must pass one value per column.
- `insert` fails with `SqliteError` (`NoSuchTable`, `Arity`, `BadColumn`) before changing anything.
- `create_index` may come before or after inserts; existing rows are indexed when it is called.
- `finish` lays out pages and returns the image; the writer can be dropped afterwards.

## What is written

- 100-byte header: page size 4096, schema format 4, UTF-8, file change counter = version-valid-for,
  incremental vacuum off, reserved bytes 0.
- Table b-trees (leaf `0x0D`, interior `0x05`) and index b-trees (leaf `0x0A`, interior `0x02`) at any
  size. Index keys are each stored once, in the interior pages where the spec puts them.
- Payloads over the spec's local limits (4061 bytes for tables, 1002 for indexes) spill to overflow chains.
- Records: header varint, serial types for NULL, 0, 1, 8/16/24/32/48/64-bit ints, f64, text and blob.
- Index entries sort with SQLite's order: NULL < numbers < text (BINARY, memcmp) < blob; integers and reals
  compare as numbers (an integer and a real compare as f64).
- Views are `sqlite_schema` rows with rootpage 0. Schema rows are in creation order: tables, indexes, views.

## Limits

- Write-only. No freelists, WAL, auto-vacuum, page sizes other than 4096, or transactions.
- No constraint checks: UNIQUE, PRIMARY KEY and NOT NULL in `create_sql` are not enforced by the writer.
  Do not declare `INTEGER PRIMARY KEY`; the rowid is the row's position, from 1.
- NaN is stored as a real and reads back as NULL (SQLite's rule). Integers at or above 2^63 are not
  representable as i64: convert them before inserting.
- The whole file is built in memory; `finish` copies it once more.
- Rows are kept encoded until `finish`; index entries are sorted then.

## Throughput

Release build on this host (`blood build --release`), generating a file of rows with three columns (an
integer, a text, a real) and two indexes, including `finish` and the write to disk:

| Rows | Wall time | Rows/s | File size | Peak RSS |
|---|---|---|---|---|
| 100,000 | 0.03 s | ~3.3 M | 5.7 MB | 22 MB |
| 1,000,000 | 0.36 s | ~2.8 M | 60 MB | 206 MB |

Measured with `store_tool many OUT.db N` (see `pkg/store_tool`). The 1M file passes `integrity_check`.
Peak RSS is about 3.4 times the file size: the encoded rows, the index entries, the pages and the final
copy are all held at once.

## Validation

`scripts/test.d/store.sh` writes these shapes and checks each with `sqlite3`: every serial type, NULLs,
extreme ints, reals, unicode, blobs of 0 to 1,000,000 bytes (overflow chains), 0, 1 and 100,000 rows with
indexes used by `EXPLAIN QUERY PLAN`, index keys up to 20,000 bytes (overflow in index pages), 300 tables
(sqlite_schema spans pages), a join view, and the empty table with its index and view.
