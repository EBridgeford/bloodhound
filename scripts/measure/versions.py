#!/usr/bin/env python3
"""What recording costs with one or more builds of bloodhound, on one command. Needs a quiet machine.

usage: versions.py [--rounds N] [--prep SHELL] [--cwd DIR] [--home DIR] [--out FILE] NAME=BLOODHOUND... -- PROGRAM ARGS...

The first way is always the program alone ("none"). Each round takes every way once, in a shuffled order; one round more
is run first and left out. CPU is user and system time of everything started, by the kernel's account (rusage): program,
profiler, finish and summary. Added CPU and wall are medians of the differences within a round, with the lowest and highest.
Each build keeps a home of its own from round to round, as a user has it. --prep runs before every run and is not counted.
"""
import argparse
import json
import os
import random
import resource
import statistics as st
import subprocess
import sys
import tempfile
import time


def once(argv, cwd, env):
    a, t = resource.getrusage(resource.RUSAGE_CHILDREN), time.monotonic()
    done = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    wall, b = time.monotonic() - t, resource.getrusage(resource.RUSAGE_CHILDREN)
    if done.returncode:
        sys.exit(f"exit {done.returncode}: {' '.join(argv)}\n{done.stderr.decode(errors='replace')[-600:]}")
    return b.ru_utime + b.ru_stime - a.ru_utime - a.ru_stime, wall


def span(values, form):
    return f"{form % st.median(values)} [{form % min(values)}..{form % max(values)}]"


def main():
    if "--" not in sys.argv:
        sys.exit(__doc__)
    cut = sys.argv.index("--")
    program = sys.argv[cut + 1:]
    p = argparse.ArgumentParser(usage=__doc__)
    p.add_argument("--rounds", type=int, default=9)
    p.add_argument("--prep")
    p.add_argument("--cwd")
    p.add_argument("--home")
    p.add_argument("--out")
    p.add_argument("way", nargs="+")
    opt = p.parse_args(sys.argv[1:cut])
    ways = {"none": None, **dict(w.split("=", 1) for w in opt.way)}
    home = opt.home or tempfile.mkdtemp(prefix="bh-versions-")
    got = {name: [] for name in ways}
    for i in range(opt.rounds + 1):
        order = list(ways)
        random.Random(i).shuffle(order)
        for name in order:
            if opt.prep:
                subprocess.run(["bash", "-c", opt.prep], cwd=opt.cwd, check=True, stdout=subprocess.DEVNULL)
            argv = program if ways[name] is None else [ways[name], "run", *program]
            r = once(argv, opt.cwd, dict(os.environ, BLOODHOUND_HOME=os.path.join(home, name)))
            if i:
                got[name].append(r)
    base = got["none"]
    print(f"{' '.join(program)[:100]}: {opt.rounds} rounds, load {os.getloadavg()[0]:.1f}")
    for name, runs in got.items():
        cpu, wall = [1e3 * r[0] for r in runs], [1e3 * r[1] for r in runs]
        line = f"{name:10} CPU {span(cpu, '%.0f')} ms  wall {span(wall, '%.0f')} ms"
        if name != "none":
            more = [1e3 * (r[0] - b[0]) for r, b in zip(runs, base)]
            part = [100 * (r[0] / b[0] - 1) for r, b in zip(runs, base)]
            late = [1e3 * (r[1] - b[1]) for r, b in zip(runs, base)]
            line += f"  added CPU {span(more, '%+.0f')} ms = {span(part, '%+.1f')} %  added wall {span(late, '%+.0f')} ms"
        print(line)
    if opt.out:
        with open(opt.out, "a") as f:
            f.write(json.dumps({"program": program, "ways": ways, "cpu_wall_s": got}) + "\n")


if __name__ == "__main__":
    main()
