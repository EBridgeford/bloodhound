#!/usr/bin/env python3
"""A long recording (target P5): the recorder's memory and disk while a command is run again and again.

usage: hour.py --bloodhound PROGRAM --home DIR [--seconds 3600] [--every 10] [--out FILE] -- 'SHELL COMMAND'

Prints one line for each sample and at the end the disk used, the most memory, the time to finish and the summary.
Memory is RssAnon (what the recorder holds itself, stored data included), the shared block being filled and the
kernel's rings (mapped), and all of it (VmRSS). The start value, before the program has produced anything, is
printed too: the growth over it is what stored data takes.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path


def memory(pid):
    text = Path(f"/proc/{pid}/status").read_text()
    return {k: int(m.group(1)) for k in ("VmRSS", "RssAnon", "RssFile", "RssShmem")
            if (m := re.search(rf"^{k}:\s+(\d+)", text, re.M))}


def size(directory):
    return sum(f.stat().st_size for f in directory.rglob("*") if f.is_file())


def main():
    i = sys.argv.index("--")
    p = argparse.ArgumentParser(usage=__doc__)
    p.add_argument("--bloodhound", required=True)
    p.add_argument("--home", type=Path, required=True)
    p.add_argument("--seconds", type=int, default=3600)
    p.add_argument("--every", type=float, default=10)
    p.add_argument("--out")
    opt = p.parse_args(sys.argv[1:i])
    loop = f"while [ $SECONDS -lt {opt.seconds} ]; do {sys.argv[i + 1]}; done >/dev/null 2>&1"
    env = dict(os.environ, BLOODHOUND_HOME=str(opt.home))
    rows, start = [], time.monotonic()
    child = subprocess.Popen([opt.bloodhound, "run", "bash", "-c", loop], env=env, stderr=subprocess.PIPE, text=True)
    pause = 0.2
    last = start
    while child.poll() is None:
        try:
            # one that ended and waits for us has no memory lines
            row = {"t": round(time.monotonic() - start, 1), **memory(child.pid)}
            row["disk"] = max((size(d) for d in (opt.home / "runs").glob("r*") if d.is_dir()), default=0)
        except (OSError, ValueError):
            break
        if "VmRSS" in row:
            rows.append(row)
            if opt.out:
                with open(opt.out, "a") as f:
                    f.write(json.dumps(row) + "\n")
        last = time.monotonic()
        time.sleep(pause)
        pause = opt.every if last - start > 1 and last - start < opt.seconds - opt.every else 0.05 if last - start > 1 else 0.2
    text = child.stderr.read()
    child.wait()
    wall = time.monotonic() - start
    run = json.loads(subprocess.run([opt.bloodhound, "query", "--json", "SELECT wall_ns FROM runs"], env=env,
                                    capture_output=True, text=True, check=True).stdout)["rows"][0][0] / 1e9
    print(text)
    first = next(r for r in rows if r["RssAnon"] > 1024)
    for k in ("RssAnon", "RssFile", "RssShmem", "VmRSS"):
        steady = [r[k] for r in rows if r["t"] < run]
        print(f"{k:9} start {first[k] / 1024:7.1f} MB  most while recording {max(steady) / 1024:7.1f} MB  "
              f"most at the finish {max([r[k] for r in rows if r['t'] >= run], default=0) / 1024:7.1f} MB")
    used = max(size(d) for d in (opt.home / "runs").glob("r*") if d.is_dir())
    print(f"disk {used / 1e6:.1f} MB for {run:.0f} s, {used / 1e6 / run * 3600:.0f} MB an hour; outside the run {wall - run:.2f} s")


main()
