# bh_store_tool

Test and sample generator for the store. `store_tool SCENARIO OUT.db [N]`:

- `mixed`, `blobs`, `many N`, `empty`, `bigkeys N`, `schema N`: deterministic SQLite files that
  `scripts/test.d/store.sh` checks with `sqlite3`.
- `sample`: a synthetic, self-consistent run (`bh_store.write_report`), the DB behind `docs/schema.md`.

Run as `blood run bh_store_tool.main -- sample out/store/sample.db`.
