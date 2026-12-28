# Blood friction (store)

Blood 0.0.25.

1. A method without `pub` on a `priv struct` is not found from a sibling file of the same namespace,
   although bare items are public. `a.blood`: `priv struct S { n: u64 } fn S.get(s: S) -> u64 { s.n }`;
   `b.blood`: `fn f(s: S) -> u64 { s.get() }` is refused with `dot_call: no method .get`. Fix: drop
   `priv` from the struct and write `pub fn S.get`.

2. bsqlite has no public way to get the bytes of an in-memory database (only `bsqlite.cabi` exports
   an image), and inserting through a prepared statement costs about 10 µs a row (35,000 rows in about
   400 ms of CPU). `image.blood` writes the file format itself and hands the image to
   `Database.open_memory`.

3. bsqlite errors carry no text of their own: an unknown table or column is `Error.NotFound`, without the
   name. `SELECT nothing FROM t` can only be answered with "no such table or column".

4. bsqlite does not support `EXPLAIN`: `db.query("EXPLAIN SELECT 1")` fails.
