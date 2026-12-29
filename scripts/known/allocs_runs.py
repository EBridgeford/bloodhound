#!/usr/bin/env python3
"""How often the truth of `run --allocs` lies in the stated 95 % range, over many runs of the programs with known
answers, and whether each refusal holds every time. Needs out/known/ and $BLOODHOUND; takes about 3 s a run.

    scripts/known/allocs_runs.py [RUNS]      RUNS of each program, 20 by default
"""

import collections
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("check", Path(__file__).with_name("check.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

exe = check.exe
COUNTED = {
    "heap, 1 thread, 3 s": [exe("alloc"), "heap", "1", "3", "200"],
    "heap, 8 threads, 3 s": [exe("alloc"), "heap", "8", "3", "200"],
    "phases, 4 s": [exe("alloc"), "heap", "1", "4", "600", "phases"],
    "Rust, 3 s": [exe("alloc-rs"), "3", "200"],
    "short, 0.2 s": [exe("alloc"), "heap", "1", "0.2", "200"],
    "nested calls, 2 s": [exe("alloc"), "nest", "2"],
}
REFUSED = {
    "exec of itself": [exe("alloc"), "exec", "1"],
    "children that exec": [exe("alloc"), "fork", "1"],
    "two aligned functions": [exe("alloc-two"), "heap", "1", "1", "200"],
    "stripped static": [exe("alloc-static"), "heap", "1", "1", "200"],
}
KINDS = ("count", "bytes", "count_share", "bytes_share")


def counted(label, argv, runs):
    # by kind: [quantities with the truth in the range, outside it, without a range], and the largest miss
    held = collections.defaultdict(lambda: [0, 0, 0])
    off = collections.defaultdict(list)
    none = []
    for i in range(runs):
        with check.Workdir() as w:
            res, run, rows, why = check.alloc_run(w, argv, {"SEED": str(i + 1)})
            if why is not None:
                none.append(why)
                continue
            for name, truth, got, half in check.alloc_quantities(res.truth[-1], run, rows):
                kind = name.split()[-1]
                if got is None or half is None:
                    held[kind][2] += 1
                    continue
                held[kind][0 if abs(got - truth) <= half else 1] += 1
                if truth:
                    off[kind].append((abs(got - truth) / truth, half / truth))
    print(f"{label}: {runs} runs" + (f", not counted in {len(none)}: {none[0]}" if none else ""))
    for kind in KINDS:
        inside, outside, no = held[kind]
        if not inside + outside + no:
            continue
        miss = sorted(a for a, _ in off[kind])
        half = sorted(b for _, b in off[kind])
        part = f"{100 * inside / (inside + outside):.1f} %" if inside + outside else "-"
        print(f"  {kind:12} in range {inside}/{inside + outside} ({part}), no range {no}; "
              + (f"error median {100 * miss[len(miss) // 2]:.2f} %, most {100 * miss[-1]:.2f} %; "
                 f"range median ±{100 * half[len(half) // 2]:.2f} %" if miss else ""))


def refused(label, argv, runs):
    numbers, why = 0, collections.Counter()
    for _ in range(runs):
        with check.Workdir() as w:
            _, run, rows, reason = check.alloc_run(w, argv)
            numbers += bool(rows or run["alloc_count"] is not None)
            why[str(reason)[:90]] += 1
    print(f"{label}: {runs} runs, a number in {numbers}; " + "; ".join(f"{n}x {r}" for r, n in why.items()))


def main():
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 20
    for label, argv in COUNTED.items():
        counted(label, argv, runs)
        sys.stdout.flush()
    for label, argv in REFUSED.items():
        refused(label, argv, runs)
        sys.stdout.flush()


if __name__ == "__main__":
    main()
