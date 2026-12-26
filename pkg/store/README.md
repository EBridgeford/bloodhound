# bh_store

Writes one run (a `bh_model.Report`) as one SQLite file: `bloodhound.db.v1`.

```
write_report(report, summary_json, path) needs { std.sys.Fs } fails { StoreError }
report_image(report, summary_json) -> Vec<u8>      // the same file in memory, no Fs
```

- One table per Report row type, columns named as the fields (`docs/schema.md` lists them all). `run`
  holds the RunInfo fields plus the Report's `lost` and `empty_stacks`.
- `stack_frames(stack, depth, frame)`: `depth` 0 is the leaf.
- `meta` holds `schema`, `report_schema` and `summary_json`.
- Indexes: `frames_id`, `stack_frames_stack`, `samples_stack`, `functions_kind_self`.
- Views: `hot_functions`, `top_syscalls`, `folded_stacks`, `off_cpu_functions`, `thread_summary`,
  `findings_by_severity`.
- `StoreError`: `Rejected { table, reason }` (a row the writer refused) or `Write { path, reason }`.

The schema and views are in `schema.blood`; the row mapping is in `store.blood`. Both are documented in
`docs/schema.md`, whose examples `scripts/test.d/store.sh` runs against a synthetic run.
Limits: `bh_sqlite`'s, plus u64 fields at or above 2^63 read back negative.
