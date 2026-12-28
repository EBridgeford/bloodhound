#!/usr/bin/env python3
"""Checks that the builds differ as the truth says: N runs of each, taken in turn.

usage: check.py [--runs N] [--detail] [CASE...]
Prints wall and CPU time (medians) and B/A. --detail adds `perf stat` and `strace -f -c` of one run each.
"""
import argparse
import os
import statistics
import subprocess
import time

import common


def once(name, build):
    top = common.case_dir(name)
    start = time.monotonic()
    child = subprocess.Popen([common.binary(name, build)], cwd=top, stdout=subprocess.DEVNULL)
    _, status, usage = os.wait4(child.pid, 0)
    wall = time.monotonic() - start
    child.returncode = os.waitstatus_to_exitcode(status)
    if child.returncode:
        raise SystemExit(f"{name} {build}: exit {child.returncode}")
    return wall, usage.ru_utime, usage.ru_stime


def output(name, build):
    return subprocess.run([common.binary(name, build)], cwd=common.case_dir(name), capture_output=True,
                          check=True).stdout


def detail(name):
    perf = common.find_perf()
    for build in "ab":
        program = common.binary(name, build)
        for argv in ([perf, "stat", "-e", "task-clock,page-faults,context-switches,instructions:u,cycles:u", "--"],
                     ["strace", "-f", "-c", "-U", "calls,name", "--"]):
            done = subprocess.run([*argv, program], cwd=common.case_dir(name), capture_output=True, text=True)
            print(f"--- {name} {build} {os.path.basename(argv[0])}\n{done.stderr[-1500:]}")


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--runs", type=int, default=5)
    args.add_argument("--detail", action="store_true")
    args.add_argument("case", nargs="*")
    opt = args.parse_args()
    print(f"load {os.getloadavg()[0]:.2f} on {os.cpu_count()} CPUs")
    print(f"{'case':<12} {'wall A':>7} {'wall B':>7} {'B/A':>5} {'cpu A':>7} {'cpu B':>7} {'B/A':>5} "
          f"{'sys A':>6} {'sys B':>6} same output")
    for name in common.names(opt.case):
        got = {"a": [], "b": []}
        for turn in range(opt.runs):
            for build in ("ab" if turn % 2 == 0 else "ba"):
                got[build].append(once(name, build))
        med = {b: [statistics.median(x) for x in zip(*[(w, u + s, s) for w, u, s in got[b]])] for b in "ab"}
        (wa, ca, sa), (wb, cb, sb) = med["a"], med["b"]
        same = output(name, "a") == output(name, "b")
        print(f"{name:<12} {wa:7.2f} {wb:7.2f} {wb / wa:5.2f} {ca:7.2f} {cb:7.2f} {cb / ca:5.2f} "
              f"{sa:6.2f} {sb:6.2f} {'yes' if same else 'NO'}", flush=True)
        if opt.detail:
            detail(name)


if __name__ == "__main__":
    main()
