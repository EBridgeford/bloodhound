# Observer overhead

What observing a program costs, by tier and scenario, before (the pinned observer at 9d3e4ab) and after (this piece's base,
53c2a0d, the Phase A tree). Measured on this host (perf tier) and in the KVM test VM (eBPF tier, root, 2 vCPU, 2 GiB).
Facts only: each row gives the medians and the 95 % interval of the paired ratio. The reader decides what it means.

## Method

- **Sides.** plain: the bare command, timed by bash's \`time\` (wall, and the child's user and sys CPU). base: \`bloodhound run --quiet --out DIR -- CMD\`
  from this tree. pin: the same with the pinned observer (\`scripts/pinned-bloodhound\`, rev 9d3e4ab).
- **Measures.** *e2e wall*: from spawn to the observer's exit, so it includes the seal (the decode, symbolize and write after the
  target exits). *target wall*: the target's wall time from the run's \`metrics.json\` (\`target_wall_ns\`), for the observed
  sides; the plain side's bash wall. *target CPU*: the target's user + sys from \`metrics.json\` (\`user_ns\`, \`sys_ns\`), or the
  plain side's child CPU. The observer's own CPU is not in the target numbers; it is in e2e only.
- **Interleaving.** Each round runs the three sides once, in a rotating order (plain base pin, base pin plain, pin plain base).
- **Ratios and intervals.** For each round, the observed side over the plain side of the same round. The median of the
  per-round ratios, and its 95 % interval from 4000 seeded bootstrap resamples of the rounds (percentile method). Each
  percentage states its base: the plain side of the same round.
- **Load.** Other workers ran on this machine during the measurements (the load average was 0.5 to 4.8; \`uptime\` was
  logged per block). The intervals are for these rounds, not for a quiet host.
- **Scenarios.** \`rfx hot\` (the default count, about 1 s; CPU-bound), \`rfx small-writes 200000\` (syscall-heavy: a write per
  iteration), a futex-heavy binary (4 threads, 2,000,000 lock and unlock each on one \`std::sync::Mutex\`; built with \`rustc -O -g\`,
  source outside the repository), \`rfx enoent 200000\` (one failing \`openat\` per iteration: the syscall microbenchmark of the
  eBPF tier), and the frozen compiler workloads W1 (cold \`blood check\`) and W4 (the package workload) through
  \`scripts/bloodc/w1\`/\`w4\` (a fresh scratch each run).
- **Rounds.** 10 for the fixtures, 6 for W1 and W4 (a compiler run is 2 to 4 s, but each round prepares the scratch).

The harness is a bash loop (not committed; it is about 40 lines): per round, per side, \`date +%s%N\` around the observed run
and \`jq\` on \`metrics.json\`. Its TSV rows are reduced with a bootstrap in a few lines of JavaScript.

## Perf tier (host, unprivileged, perf_event_paranoid 2)

Median over 10 rounds (ms). Ratios: median of the per-round ratio to plain, with its 95 % interval (percent over plain).

| scenario | side | e2e wall | target wall | target CPU |
|---|---|---|---|---|
| rfx hot | plain | 1027 | 1027 | 1023 |
| rfx hot | base | 1076 | 1033 | 1025 |
| rfx hot | pin | 1067 | 1033 | 1024 |
| rfx small-writes 200000 | plain | 64 | 64 | 64 |
| rfx small-writes 200000 | base | 98 | 66 | 65 |
| rfx small-writes 200000 | pin | 93 | 65 | 65 |
| futex (4 threads) | plain | 342 | 342 | 1305 |
| futex (4 threads) | base | 348 | 317 | 1223 |
| futex (4 threads) | pin | 362 | 338 | 1276 |

| scenario | side | e2e wall over plain, % [95 %] | target wall over plain, % [95 %] | target CPU over plain, % [95 %] |
|---|---|---|---|---|
| rfx hot | base | +4.7 [+4.1, +5.4] | +0.5 [+0.3, +0.7] | +0.2 [0.0, +0.4] |
| rfx hot | pin | +3.9 [+3.3, +4.5] | +0.5 [+0.3, +0.7] | 0.0 [-0.2, +0.3] |
| small-writes 200000 | base | +52.3 [+46.7, +62.5] | +2.8 [+0.6, +3.4] | +1.8 [-0.1, +2.8] |
| small-writes 200000 | pin | +46.6 [+40.4, +50.1] | +1.1 [+0.1, +3.1] | +0.8 [-0.5, +2.0] |
| futex | base | +2.0 [-2.1, +4.3] | -7.7 [-9.8, -5.1] | -7.4 [-11.2, -4.2] |
| futex | pin | +4.5 [+2.1, +8.1] | -2.4 [-5.0, +0.5] | -2.3 [-4.4, +1.0] |

base over pin (target wall, %): rfx hot +0.0 [-0.2, +0.1]; small-writes +1.4 [-0.9, +3.3]; futex -5.7 [-7.7, -3.8].

Reading the futex rows: the observed target finishes sooner than the plain one on this host, and the sign is the same in the VM (below).
The cause is not established. The plain side and the observed side run the same binary with the same arguments, and the
target CPU is lower too, so it is not the wall clock alone. Until this is explained, the futex rows show no overhead
that can be read as a slowdown; treat them as a measurement anomaly.

The perf tier costs the target almost nothing on the CPU-bound and syscall-heavy scenarios (under 3 % of target wall).
The e2e wall is dominated by the seal: 34 to 43 ms over the target wall for rfx hot (3 to 4 % of 1 s), and about 32 ms for small-writes, where the target
runs 64 ms. The seal's cost is in the e2e numbers and on W1/W4 below.

## eBPF tier (KVM VM, root; syscall spans, exact in-kernel totals, true off-CPU stacks)

Median over 10 rounds (ms).

| scenario | side | e2e wall | target wall | target CPU |
|---|---|---|---|---|
| rfx hot | plain | 1038 | 1038 | 1031 |
| rfx hot | base | 1582 | 1199 | 1097 |
| rfx hot | pin | 1421 | 1113 | 1041 |
| rfx enoent 200000 | plain | 342 | 342 | 319 |
| rfx enoent 200000 | base | 1489 | 549 | 465 |
| rfx enoent 200000 | pin | 1143 | 495 | 427 |
| futex (4 threads) | plain | 224 | 224 | 434 |
| futex (4 threads) | base | 462 | 123 | 200 |
| futex (4 threads) | pin | 396 | 130 | 216 |

| scenario | side | e2e wall over plain, % [95 %] | target wall over plain, % [95 %] | target CPU over plain, % [95 %] |
|---|---|---|---|---|
| rfx hot | base | +52.7 [+51.6, +54.5] | +15.6 [+14.8, +16.6] | +6.3 [+5.5, +6.6] |
| rfx hot | pin | +37.2 [+35.4, +37.8] | +7.4 [+7.1, +7.8] | +1.1 [+0.7, +1.5] |
| enoent 200000 | base | +339 [+326, +342] | +62.0 [+58.8, +64.0] | +46.9 [+45.0, +48.1] |
| enoent 200000 | pin | +233 [+229, +243] | +45.1 [+42.8, +47.8] | +34.7 [+32.4, +36.4] |
| futex | base | +106 [+100, +109] | -44.7 [-49.0, -42.0] | -54.1 [-57.2, -53.0] |
| futex | pin | +76 [+70, +81] | -41.8 [-44.3, -39.0] | -49.9 [-53.8, -48.0] |

base over pin (target wall, %): rfx hot +7.9 [+6.9, +8.6]; enoent +10.5 [+10.3, +12.9]; futex -6.9 [-9.5, -0.3].

**Per-syscall cost (the microbenchmark).** \`rfx enoent 200000\` makes 200,000 failing \`openat\` calls (one per iteration), so the
added target time per call is the added target wall (or CPU) divided by 200,000:

- base: +207 ms wall, so **about 1.04 µs per syscall** (interval 1.00 to 1.09 µs); +146 ms CPU, about 0.73 µs.
- pin: +153 ms wall, so **about 0.77 µs per syscall** (0.73 to 0.82 µs); +108 ms CPU, about 0.54 µs.

The difference between base and pin, 0.27 µs per call on the target's wall, is a regression of this tree against 9d3e4ab on the
eBPF path. It is not explained by this piece's changes (which are docs only); the commits between the two are the candidates, and they were not bisected here. It is reported here, not fixed (this piece only measures).

The rfx hot row shows the same thing on a CPU-bound target: base adds 15.6 % of target wall in the VM against 7.4 % for pin,
where the host perf tier shows 0.5 % for both. So the eBPF tier's cost, not the perf tier's, is what separates the two trees.

The futex row has the same anomaly as the host (the target finishes sooner when observed).

## W1 and W4 (frozen compiler workloads, perf tier on the host)

Six rounds, a fresh scratch for each run. Medians (ms) and percent over plain with the 95 % interval.

| workload | side | e2e wall | target wall | target CPU |
|---|---|---|---|---|
| W1 cold check | plain | 2261 | 2261 | 9516 |
| W1 cold check | base | 3030 | 2300 | 10042 |
| W1 cold check | pin | 4278 | 2350 | 10156 |
| W4 package | plain | 2390 | 2390 | 6861 |
| W4 package | base | 3719 | 2422 | 7052 |
| W4 package | pin | 4844 | 2557 | 7210 |

| workload | side | e2e wall over plain, % [95 %] | target wall over plain, % [95 %] | target CPU over plain, % [95 %] |
|---|---|---|---|---|
| W1 | base | +35.6 [+23.7, +42.7] | +2.6 [-5.6, +7.5] | +4.6 [+3.5, +6.8] |
| W1 | pin | +82.5 [+67.6, +94.5] | +5.4 [-1.6, +7.6] | +5.8 [+2.1, +6.7] |
| W4 | base | +58.5 [+54.8, +81.6] | +3.3 [+1.2, +19.4] | +3.3 [+0.3, +6.2] |
| W4 | pin | +101.1 [+91.1, +117.9] | +6.8 [+1.7, +18.3] | +3.1 [+2.0, +7.7] |

The seal costs less in this tree than in the pinned one: on W1 the e2e excess over the target wall is about 0.7 s for base and about
1.9 s for pin (medians). The target's CPU is 3 to 6 % higher under observation (medians), with wide intervals on wall.

**Not measured: the eBPF tier on W1 and W4.** The plan was to run them in the KVM VM. The compiler refuses a cache directory
inside a git checkout ("cache directory ... is inside checkout ... choose a directory outside the checkout"), and the VM shares
only the worktree, so a scratch under out/ is refused (the VM runs failed at exit 2 within 1 s, and were discarded). The eBPF tier
on W1/W4 needs a scratch the VM can see outside a checkout, or a compiler setting for the cache. Not done.

## W2 rate (the rate piece's claim, re-checked)

W2 (a warm \`blood check\` after a one-line edit), 5 runs each on a fresh prep. The observed side is \`bloodhound run --hz 4999\`
(the event is the default, cycles:u). The oracle is \`perf record -e cycles:u -F 4999\` (nixpkgs perf), counted with \`perf script\`.

| run | bloodhound samples (on-CPU) | target CPU ms (user + sys) | perf samples |
|---|---|---|---|
| 1 | 295 | 46.5 | 274 |
| 2 | 320 | 47.4 | 369 |
| 3 | 281 | 47.9 | 286 |
| 4 | 266 | 44.0 | 343 |
| 5 | 312 | 47.3 | 307 |
| median | 295 | 46.5 | 307 |

The earlier claim (104 bloodhound samples per 65 ms run against 282 for perf at the same requested rate) does not hold for this tree:
the median ratio is 295 / 307 = 0.96 (n = 5 each; no interval computed for counts this small). The counts are about 1.27 times the
requested rate times the target's total CPU (4999 Hz times 46.5 ms = 232 samples); the cycles:u event counts user-mode cycles
only, and the user share of the CPU was not recorded per run, so the per-user-second rate is not stated. The target CPU is
user + sys from the run's metrics.

## Summary of facts

- Perf tier (host): target wall +0.5 % (rfx hot), +1 to +3 % (syscall-heavy); the e2e wall adds the seal (34 to 43 ms on rfx hot).
- eBPF tier (VM): target wall +15.6 % on rfx hot (pin +7.4 %), about 1.04 µs of target wall per syscall (pin 0.77 µs).
- Seal: the e2e excess over the target wall on W1 is about 0.7 s (base) against 1.9 s (pin).
- W2 samples: 295 median against 307 for perf at the same requested rate.
- Open: the futex anomaly (both tiers), and the eBPF tier's added cost against 9d3e4ab. Not run: eBPF on W1 and W4.
