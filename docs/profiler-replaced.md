# What replaced the old profiler

The first profiler wrote Arrow tables and findings from a run; the current one is described in
[profiler-design.md](profiler-design.md). Git history keeps the old code.

## Packages

| Removed | Replaced by |
|---|---|
| `cli` (the old program: run, bench, seal, top, explain, lines, disasm, hot-path, hist, report, topdown, diff, binary, size, export, doctor, mcp) | `tool`: run, show, around, diff, query. No bench, export, MCP server, doctor, or disasm and binary views |
| `capture` (raw logs and sealing into Arrow tables) | `record`, `runlog`, `store` |
| `analyze` (findings, summaries, comparisons of sets) | `tool` (summary and diff). Findings are not replaced |
| `symbolize` | `names` |
| `binfacts` (binary facts and size accounting) | nothing |
| `perf` (event setup and record decoding) | `record`; the few attributes `unwind_tool` needs moved into it |
| `model`, all but the eBPF session's types | `runlog`'s types; the futex lock analysis, stack hashes and process tree from several sources have no replacement |
| `skill/bloodhound` | the new skill under the same name |

The package dependencies `arrow`, `sketch` and `lz4` went with them.

## Test scripts

| Removed | Covered now by |
|---|---|
| analyze.sh | nothing (no findings) |
| bench.sh, selfopt.sh | nothing (no interleaved sessions); `diff` takes several runs a side |
| binfacts.sh | nothing |
| bloodc.sh, bloodc-workloads.sh, scripts/bloodc | nothing |
| cli.sh, queries.sh, drill.sh, mcp.sh | tool.sh, store.sh, `blood test` of `tool` and `store` |
| trace.sh, reseal.sh, sealperf.sh, scale.sh | runlog.sh, record.sh, store.sh |
| e2e.sh (the old program on the eBPF tier) | bpf.sh (spans, totals, off-CPU, uprobes, strace as oracle); its CFI runs by unwind.sh |
| sched.sh, part 5 | parts 1 to 4 stay |
| locks.sh | nothing (no lock analysis) |
| perf.sh, mux.sh, rate.sh | record.sh and known.sh; a multiplexed counter is left out and recorded as such |
| offcpu.sh, procs.sh | record.sh, known.sh (waits, crowd, tree) |
| lines.sh | known.sh (tiny), names.sh, dwarf.sh |
| fingerprint.sh | nothing (runs are not compared by binary or input identity) |
| stackhash.sh | identity.sh (IDs stay the same across builds) |
| export.sh | nothing |
| tma.sh | nothing (no top-down) |
| selfobs.sh | symaslr.sh (bloodhound recording bloodhound) |
| the overhead bench in fixtures.sh, scripts/overhead-bench, scripts/pinned-bloodhound | nothing |

Changed: `disasm.sh` runs through `disasm_tool`, `bpftp.sh` through `bpf_tool`, `identity.sh`, `symaslr.sh`, `skill.sh`
and `docs.sh` check the new program, `locations.sh` keeps its check of inlined lines. New: `known.sh`.

## Documents

`tables.md`, `export.md`, `overhead.md`, `self-observation.md`, `self-optimization.md`, `topdown.md`, `findings.md` and
`blood-compiler-analysis.md` described only the old program and were removed. `ebpf.md` and `vm.md` stay.
