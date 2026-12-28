# bh_names

Addresses of a binary to function names, files and lines with the inlined frames, through a cache for each build.

```
Names.open(cache_dir) -> Names                  // Names.capped(dir, bytes) for another size limit
Names.resolve(n, path, build_id, size, mtime_ns, offsets, is_return) -> Resolved
    needs { std.sys.Fs, std.tasks.Tasks }
```

`offsets` are file offsets, used as given: a return address is moved back by one by the caller. Each answer has
its frames innermost first and `missing` (`Missing.sentence`). The call never fails. The caller provides
`std.tasks.PoolTasks`.

- A file whose size, mtime or build id differ from what the run saw gives no names.
- `function` is the demangled name without the compiler's hash; `symbol` is as the binary spells it. The outermost
  frame's symbol is the symbol table's, as llvm-symbolizer does; where several names share an address, the same one
  as llvm-symbolizer is taken.
- `line` 0 and `file` "" mean the line table does not say. No nearby line is substituted.
- Separate debug files (`.gnu_debuglink`, build-id directories), split DWARF and 64-bit DWARF are not read; such
  files give symbols only.

## Cache

The cache holds names as the binary spells them; `function` is demangled at each answer, so a change of
`bh_demangle` needs no new `FORMAT`. (A run's `totals.db` and `$BLOODHOUND_HOME/ids` do keep demangled names: after
such a change an old run's function and the same one in a new run have two names and two IDs in `diff`.)

`CACHE/KEY/`, KEY the build id, else `device-inode-size-mtime`:

| File | Holds |
|---|---|
| `base` | function symbols by address, unit address ranges, unit and abbreviation table offsets |
| `HASH.u` | reduced units (segments, inlined-call nodes, line rows, their strings), added as addresses need them |
| `used` | empty; its time orders eviction |

Files are written to a temporary name and renamed, without fsync. Every part is checksummed (xxh64) and checked
before use; a cut or changed file is dropped and built again. The entry also records the binary's size and a hash
of its section headers, so a stripped copy with the same build id does not reuse it. Over the limit (500 MB), the
entries used longest ago are removed. An entry with 64 chunks drops them and starts again.

## Measured

On a Blood compiler of 166 MB (20 MB `.debug_line`, 24 MB `.debug_info`, 63,000 units), 6,000 random code
addresses, 16 CPUs with other builds running (load about 6), `names_tool` (`pkg/names_tool`), wall time of the whole process:

| | wall | CPU (user + system) | peak RSS |
|---|---|---|---|
| no cache (4,394 units read) | 70 ms | 0.21 s | 130 MB |
| all units cached | 10-20 ms | 0.01 s | 23 MB |
| new addresses (2,500-3,100 more units read) | 30-40 ms | 0.07-0.09 s | 105 MB |

## Checks

`blood test -k bh_names`, and `scripts/test.d/names.sh`, which compares every frame (function, file, line,
declaring file and line) with `llvm-symbolizer --inlining` on Rust, C, Blood and libc. `check/compare.py` counts
two known differences as agreement: where only the symbol table speaks, llvm takes a file name from an
`STT_FILE` symbol (`blood`) where this package says none; and llvm names no declaring file for gcc's DWARF 5
though `llvm-dwarfdump` shows one.
