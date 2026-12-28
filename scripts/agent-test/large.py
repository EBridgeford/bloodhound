#!/usr/bin/env python3
"""Builds, times and records the cases on large programs in fixtures/agents-large.

usage: large.py build [CASE...]                                   (inside `nix develop`)
       large.py time [--runs N] [CASE...]                         wall and CPU medians, builds in turn
       large.py record --bloodhound PATH [CASE...]                one home per case
"""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import time
from pathlib import Path

import common


def config(name):
    return json.loads((common.LARGE / name / "case.json").read_text())


def builds(name):
    """A "compare" case has builds A and B; a "where" case has one build."""
    return "ab" if config(name)["question"] == "compare" else "a"


def command(name, build):
    """Relative to the case directory, like the other cases."""
    case = config(name)
    return case.get("command") or [common.binary(name, build), *case.get("args", [])]


def environment(name, **extra):
    return dict(os.environ, **config(name).get("env", {}), **extra)


def prepare(name):
    argv = config(name).get("prepare")
    if argv:
        subprocess.run(argv, cwd=common.case_dir(name), check=True)


def build_case(name):
    top = common.case_dir(name)
    shutil.rmtree(top, ignore_errors=True)
    (top / "src").mkdir(parents=True)
    env = dict(os.environ, REPO=str(common.REPO), SRC=str(top / "src"), OUT=str(top), NAME=name,
               PYTHONDONTWRITEBYTECODE="1")
    subprocess.run(["bash", str(common.LARGE / name / "build.sh")], cwd=top, env=env, check=True)
    # `perf annotate` would print the sources, and with them the answer.
    shutil.rmtree(top / "src")
    print("built", name, flush=True)


def once(name, build):
    prepare(name)
    start = time.monotonic()
    child = subprocess.Popen(command(name, build), cwd=common.case_dir(name), env=environment(name),
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    _, status, usage = os.wait4(child.pid, 0)
    wall = time.monotonic() - start
    child.returncode = os.waitstatus_to_exitcode(status)
    if child.returncode:
        raise SystemExit(f"{name} {build}: exit {child.returncode}")
    return wall, usage.ru_utime + usage.ru_stime


def time_case(name, runs):
    got = {build: [] for build in builds(name)}
    for _ in range(runs):
        for build in got:
            got[build].append(once(name, build))
    for build, values in got.items():
        walls, cpus = zip(*values)
        print(f"{name} {build}: wall {statistics.median(walls):.3f} s ({min(walls):.3f} to {max(walls):.3f}), "
              f"CPU {statistics.median(cpus):.2f} s, {runs} runs, load {os.getloadavg()[0]:.1f}", flush=True)


def record_case(name, program):
    top = common.case_dir(name)
    home = top / "bloodhound"
    shutil.rmtree(home, ignore_errors=True)
    # "compare": 3 runs of A and B in turn. "where": 2 runs of the one build.
    turns = list(builds(name)) * (3 if config(name)["question"] == "compare" else 2)
    for build in turns:
        prepare(name)
        done = subprocess.run([program, "run", *command(name, build)], cwd=top,
                              env=environment(name, BLOODHOUND_HOME=str(home)), stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if done.returncode:
            raise SystemExit(f"recording {name} failed ({done.returncode}):\n{done.stderr[-2000:]}")
    (top / "bloodhound.json").write_text(json.dumps(
        {f"r{n}": build.upper() for n, build in enumerate(turns, 1)}))


def main():
    args = argparse.ArgumentParser()
    args.add_argument("step", choices=["build", "time", "record"])
    args.add_argument("--runs", type=int, default=10)
    args.add_argument("--bloodhound", default=os.environ.get("BLOODHOUND_BIN", "bloodhound"))
    args.add_argument("case", nargs="*")
    opt = args.parse_args()
    cases = common.names(opt.case) if opt.case else common.large_names()
    if set(cases) - set(common.large_names()):
        raise SystemExit("not a large case; use build.py and record.py")
    program = shutil.which(opt.bloodhound)
    if opt.step == "record" and not program:
        raise SystemExit("no bloodhound program: pass --bloodhound or set BLOODHOUND_BIN")
    warning = Path.home() / ".local/state/btrfs-space-warning"
    if opt.step != "time" and warning.exists():
        raise SystemExit("not building or recording: " + warning.read_text())
    for name in cases:
        if opt.step == "build":
            build_case(name)
            continue
        if not (common.case_dir(name) / "build").is_dir():
            raise SystemExit(f"{name} is not built")
        if opt.step == "time":
            time_case(name, opt.runs)
        else:
            print(f"{name}: load {os.getloadavg()[0]:.2f} on {os.cpu_count()} CPUs", flush=True)
            record_case(name, os.path.abspath(program))


if __name__ == "__main__":
    main()
