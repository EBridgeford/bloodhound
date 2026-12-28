#!/usr/bin/env python3
"""Builds both builds of every case. usage: build.py [--keep-src] [CASE...]   (inside `nix develop`)"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

import common

FRAMES = ["-fno-omit-frame-pointer", "-mno-omit-leaf-frame-pointer"]

# Blood has no flag for frame pointers in leaf functions, so the C compiler it calls is wrapped.
CC_WRAPPER = """#!/bin/sh
for f in "$@"; do
    case "$f" in
        *.ll) sed -i 's/"frame-pointer"="non-leaf"/"frame-pointer"="all"/g' "$f" ;;
    esac
done
exec "$REAL_CC" -fno-omit-frame-pointer -mno-omit-leaf-frame-pointer -gdwarf-aranges -Wno-unused-command-line-argument "$@"
"""


def run(argv, cwd, env=None):
    done = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True)
    if done.returncode:
        raise SystemExit(f"{' '.join(map(str, argv))} failed in {cwd}:\n{done.stdout}{done.stderr}")


def build_c(name, source, src, out, build):
    flags = ["-DALT"] if build == "b" else []
    shutil.copy(source, src / source.name)
    run(["clang", "-O2", "-g", "-Wall", "-pthread", *FRAMES, *flags, "-o", out, src / source.name, "-lm"], src)


def build_rust(name, case, src, out, build):
    shutil.copytree(case / "src", src / "src")
    shutil.copy(case / "Cargo.toml", src)
    flags = ["--features", "alt"] if build == "b" else []
    env = dict(os.environ, RUSTFLAGS="-C force-frame-pointers=yes")
    # One package name for both builds, so each gets its own target directory.
    run(["forge", "build", "--release", "--target-dir", src / "target", *flags], src, env)
    shutil.copy(src / "target" / "release" / name, out)


def build_blood(name, case, src, out, build):
    shutil.copytree(case / build, src, dirs_exist_ok=True)
    wrapper = src.parent / "cc.sh"
    wrapper.write_text(CC_WRAPPER)
    wrapper.chmod(0o755)
    env = dict(os.environ, REAL_CC=shutil.which("clang"), BLOOD_CC=str(wrapper), BLOOD_OBJ_CACHE="0")
    run(["blood", "build", f"{name}.main", "-o", out, "--release", "--symbols", "--db", src.parent / f"store-{build}"],
        src, env)


def build_case(name, keep):
    case = common.CASES / name
    top = common.case_dir(name)
    shutil.rmtree(top, ignore_errors=True)
    for build in "ab":
        src = top / "src" / build
        out = top / common.binary(name, build)
        src.mkdir(parents=True)
        out.parent.mkdir(parents=True)
        if (case / f"{name}.c").exists():
            build_c(name, case / f"{name}.c", src, out, build)
        elif (case / "Cargo.toml").exists():
            build_rust(name, case, src, out, build)
        else:
            build_blood(name, case, src, out, build)
    if not keep:
        # `perf annotate` would print the sources, and with them the answer.
        shutil.rmtree(top / "src")
    print("built", name, flush=True)


def main(argv):
    warning = Path.home() / ".local/state/btrfs-space-warning"
    if warning.exists():
        raise SystemExit("not compiling: " + warning.read_text())
    keep = "--keep-src" in argv
    for name in common.names([a for a in argv if a != "--keep-src"]):
        build_case(name, keep)


if __name__ == "__main__":
    main(sys.argv[1:])
