---
name: perf
description: Look up where a Linux program's time went with the perf tool, from recordings already made.
---
The current directory has recordings of both builds:
- `perf.data.a1`, `a2`, `a3` (build A) and `perf.data.b1`, `b2`, `b3` (build B), made with `perf record -F 1000 -e cycles:u -g`: samples of CPU cycles in user code, with call stacks.
- `stat.a.txt` and `stat.b.txt`: `perf stat` of 5 runs of each build. ":u" counts are user code only.

| Command | Gives |
|---|---|
| `cat stat.a.txt` | the counters, wall time and user and system time of build A |
| `perf report -i perf.data.a1 --no-children` | functions by own samples; `--children` includes callees; `-g none` leaves out call stacks; `--sort sym,srcline` gives lines |
| `perf diff perf.data.a1 perf.data.b1` | the change in each function's share of samples |
| `perf script -i perf.data.a1` | every sample with its stack |
| `perf annotate -i perf.data.a1 SYMBOL` | samples by instruction in one function |

Output can be long. Pipes to head, tail, grep, sort, uniq, cut and wc work, and `;` or `&&` between commands.
