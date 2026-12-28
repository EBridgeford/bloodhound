#!/usr/bin/env python3
"""What recording costs (target P4) and how long the report takes (target P6). Needs a quiet machine.

usage: cost.py [--runs N] [--out FILE] [--prep SHELL] [--cwd DIR] --bloodhound PROGRAM [--tool PROGRAM] CASE...
       cost.py ... -- PROGRAM ARGS...       one program of your own instead

CASE is a program of fixtures/agents built by scripts/agent-test/build.py (its build a), or a command line of
out/known in quotes, such as "split-c 8". The ways are taken in turn, each round starting with another:
  plain    the program alone
  samples  CPU samples and counters only (bh_record_tool --samples-only, given with --tool)
  full     bloodhound run, as a user has it
CPU time is that of everything started, by the kernel's account (rusage): program, profiler, finish and summary.
"""
import argparse
import json
import os
import resource
import shutil
import statistics as st
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def run(argv, cwd, env):
    a, t = resource.getrusage(resource.RUSAGE_CHILDREN), time.monotonic()
    done = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wall, b = time.monotonic() - t, resource.getrusage(resource.RUSAGE_CHILDREN)
    return done.returncode, wall, b.ru_utime + b.ru_stime - a.ru_utime - a.ru_stime


def commands(opt, own):
    if own:
        return [(Path(own[0]).name, opt.cwd or os.getcwd(), own)]
    out = []
    for case in opt.case:
        top = Path(os.environ.get("AGENT_TEST_DIR", "/tmp/agent-test")) / "cases" / case
        if (top / "build" / "a").is_dir():
            out.append((case, top, [str(top / "build" / "a" / case)]))
        else:
            words = case.split()
            out.append((case, REPO, [str(REPO / "out/known" / words[0]), *words[1:]]))
    return out


def facts(home, program):
    sql = ("SELECT wall_ns,running_ns,own_cpu_ns,est_cost_ns,samples,lost_records,lost_call_records,futex_traced,"
           "(SELECT count(*) FROM reductions) AS reductions FROM runs")
    done = subprocess.run([program, "query", "--json", sql], env=dict(os.environ, BLOODHOUND_HOME=str(home)),
                          capture_output=True, text=True, check=True)
    got = json.loads(done.stdout)
    return dict(zip(got["columns"], got["rows"][0]))


def main():
    argv, own = sys.argv[1:], []
    if "--" in argv:
        i = argv.index("--")
        argv, own = argv[:i], argv[i + 1:]
    p = argparse.ArgumentParser(usage=__doc__)
    p.add_argument("--runs", type=int, default=9)
    p.add_argument("--out")
    p.add_argument("--prep", help="shell command before each run")
    p.add_argument("--cwd")
    p.add_argument("--bloodhound", required=True)
    p.add_argument("--tool")
    p.add_argument("case", nargs="*")
    opt = p.parse_args(argv)
    ways = ["plain", "full"] + (["samples"] if opt.tool else [])
    print(f"load {os.getloadavg()[0]:.2f} on {os.cpu_count()} CPUs; medians of {opt.runs}; CPU time of everything")
    print(f"{'program':22}{'plain s':>9}{'samples':>9}{'full':>8}{'full wall':>10}{'own ms':>8}{'estimate':>9}{'after ms':>9}{'traced':>8}  lost")
    for name, cwd, cmd in commands(opt, own):
        got = {w: [] for w in ways}
        for i in range(opt.runs + 1):
            for k in range(len(ways)):
                way = ways[(i + k) % len(ways)]
                if opt.prep:
                    subprocess.run(opt.prep, shell=True, check=True)
                home = Path(tempfile.mkdtemp(prefix="cost-", dir=os.environ.get("TMPDIR", "/tmp")))
                # the ID and name caches are kept, as they are for a user
                keep = Path(tempfile.gettempdir()) / "cost-cache"
                keep.mkdir(exist_ok=True)
                for c in ("trace-ids", "names"):
                    if (keep / c).exists():
                        (shutil.copytree if (keep / c).is_dir() else shutil.copy)(keep / c, home / c)
                env = dict(os.environ, BLOODHOUND_HOME=str(home), KNOWN_TRUTH="/dev/null")
                line = {"plain": cmd, "full": [opt.bloodhound, "run", *cmd],
                        "samples": [opt.tool, str(home), str(home / "out.json"), "--samples-only", "--", *cmd]}[way]
                code, wall, cpu = run(line, cwd, env)
                row = {"program": name, "way": way, "wall": wall, "cpu": cpu, "code": code}
                if way == "full":
                    row |= facts(home, opt.bloodhound)
                    row["after"] = wall - row["wall_ns"] / 1e9
                    for c in ("trace-ids", "names"):
                        if (home / c).is_dir():
                            shutil.copytree(home / c, keep / c, dirs_exist_ok=True)
                        elif (home / c).exists():
                            shutil.copy(home / c, keep / c)
                shutil.rmtree(home, ignore_errors=True)
                if i:    # the first round warms caches
                    got[way].append(row)
                    if opt.out:
                        with open(opt.out, "a") as f:
                            f.write(json.dumps(row) + "\n")
        med = lambda way, key: st.median(r[key] or 0 for r in got[way])
        base, full = med("plain", "cpu"), got["full"]
        pct = lambda way, key: f"{100 * (med(way, key) / med('plain', key) - 1):+.1f}%" if way in got else "-"
        print(f"{name[:21]:22}{base:9.3f}{pct('samples', 'cpu'):>9}{pct('full', 'cpu'):>8}{pct('full', 'wall'):>10}"
              f"{med('full', 'own_cpu_ns') / 1e6:8.0f}{100 * med('full', 'est_cost_ns') / 1e9 / base:+8.1f}%"
              f"{1000 * med('full', 'after'):9.0f}{med('full', 'futex_traced'):8.2f}  "
              f"{max(r['lost_records'] for r in full)} (stops {max(r['lost_records'] - (r['lost_call_records'] or 0) for r in full)})",
              flush=True)


main()
