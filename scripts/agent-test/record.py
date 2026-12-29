#!/usr/bin/env python3
"""Records both builds of each case, taken in turn. Needs a quiet machine.

usage: record.py [--arm bloodhound|perf]... [--runs N] [--bloodhound PATH] [--run-option=OPTION]... [CASE...]

A "where" case of fixtures/agents-waits is recorded from build A only.
"""
import argparse
import json
import os
import shutil
import subprocess

import common

EVENTS = "task-clock,instructions:u,cycles:u,cache-misses:u,branch-misses:u,page-faults,context-switches"


def quiet(argv, cwd, env=None):
    return subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE, text=True)


def checked(argv, cwd, env=None):
    done = quiet(argv, cwd, env)
    if done.returncode:
        raise SystemExit(f"{' '.join(argv)} failed ({done.returncode}):\n{done.stderr[-2000:]}")


def turns(runs, builds="ab"):
    return [build for _ in range(runs) for build in builds]


def record_bloodhound(name, runs, program, run_options=()):
    top = common.case_dir(name)
    home = top / "bloodhound"
    shutil.rmtree(home, ignore_errors=True)
    env = dict(os.environ, BLOODHOUND_HOME=str(home))
    builds = turns(runs, common.builds(name))
    for build in builds:
        checked([program, "run", *run_options, common.binary(name, build)], top, env)
    # Odd runs are A and even runs are B; the trial tells the agent this.
    (top / "bloodhound.json").write_text(json.dumps(
        {f"r{n}": build.upper() for n, build in enumerate(builds, 1)}))


def record_perf(name, runs, perf, stat_runs):
    top = common.case_dir(name)
    pub = top / "perf"
    shutil.rmtree(pub, ignore_errors=True)
    pub.mkdir(parents=True)
    env = dict(os.environ, HOME=str(top), DEBUGINFOD_URLS="")
    for build in "ab":
        checked([perf, "stat", "-r", str(stat_runs), "-e", EVENTS, "-o", f"perf/stat.{build}.txt", "--",
                 common.binary(name, build)], top, env)
    seen = {"a": 0, "b": 0}
    for build in turns(runs):
        seen[build] += 1
        checked([perf, "record", "-q", "-F", "1000", "-e", "cycles:u", "-g", "--user-callchains", "-m", "64",
                 "-o", f"perf/perf.data.{build}{seen[build]}", "--", common.binary(name, build)], top, env)


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--arm", action="append", choices=["bloodhound", "perf"])
    args.add_argument("--runs", type=int, default=3)
    args.add_argument("--stat-runs", type=int, default=5)
    args.add_argument("--bloodhound", default=os.environ.get("BLOODHOUND_BIN", "bloodhound"))
    args.add_argument("--run-option", action="append", default=[], help="passed to `bloodhound run`")
    args.add_argument("case", nargs="*")
    opt = args.parse_args()
    arms = opt.arm or ["bloodhound", "perf"]
    program = shutil.which(opt.bloodhound)
    if "bloodhound" in arms and not program:
        raise SystemExit("no bloodhound program: pass --bloodhound or set BLOODHOUND_BIN")
    perf = common.find_perf() if "perf" in arms else None
    if perf:
        common.workdir().mkdir(parents=True, exist_ok=True)
        (common.workdir() / "tools.json").write_text(json.dumps({"perf": perf, "path": os.environ["PATH"]}))
    for name in common.names(opt.case):
        if not (common.case_dir(name) / "build").is_dir():
            raise SystemExit(f"{name} is not built")
        load = os.getloadavg()[0]
        note = "  (machine is not quiet)" if load > 1.5 else ""
        print(f"{name}: load {load:.2f} on {os.cpu_count()} CPUs{note}", flush=True)
        if "bloodhound" in arms:
            record_bloodhound(name, opt.runs, os.path.abspath(program), opt.run_option)
        if "perf" in arms:
            record_perf(name, opt.runs, perf, opt.stat_runs)


if __name__ == "__main__":
    main()
