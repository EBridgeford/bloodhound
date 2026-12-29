#!/usr/bin/env python3
"""Runs one command line typed by an agent, for one case and arm.

usage: sandbox.py CASE ARM 'COMMAND LINE'

Only the arm's own program may start a pipeline, pipes go only to a few filters that read nothing but
their input, and no argument may name a file outside the recordings. No shell is involved.
"""
import os
import re
import shlex
import shutil
import subprocess
import sys

import common

LIMIT = 30000
TIMEOUT = 100

# For each filter: flags without a value, flags with a value, number of plain arguments allowed.
FILTERS = {
    "head": ("qv", "nc", 0),
    "tail": ("qv", "nc", 0),
    "wc": ("lwcmL", "", 0),
    "uniq": ("cdui", "fsw", 0),
    "sort": ("nrubfhgVsd", "kt", 0),
    "cut": ("s", "dfcb", 0),
    "grep": ("ivcnEFwxohsq", "emABC", 1),
}
FILTERS["egrep"] = FILTERS["grep"]

PERF_COMMANDS = ("report", "diff", "script", "annotate", "evlist", "--version")
# Options of perf that run programs, run scripts, write files or read other places.
PERF_REFUSED = ("--objdump", "--script", "--gen-script", "--dlfilter", "--addr2line", "--vmlinux", "--symfs",
                "--kallsyms", "--output", "--prefix", "--guest", "--debug", "--exec-path")
# Options of `perf script` whose value may be the next word.
PERF_SCRIPT_VALUED = ("-F", "--fields", "-i", "--input", "-C", "--cpu", "-c", "--comms", "-S", "--symbols", "--pid",
                      "--tid", "--time")
PERF_REFUSED_SHORT = {"script": "sgSdo", "report": "o", "annotate": "od", "diff": "o", "evlist": ""}


class Refused(Exception):
    pass


def split(line):
    """Words of a command line, as a list of commands, each a list of pipeline stages."""
    lexer = shlex.shlex(line, posix=True, punctuation_chars="|;&<>")
    lexer.whitespace_split = True
    try:
        words = list(lexer)
    except ValueError as error:
        raise Refused(str(error))
    commands, stages, skip = [], [[]], False
    for i, word in enumerate(words):
        if skip:
            skip = False
        elif word == "|":
            stages.append([])
        elif word in (";", "&&"):
            commands.append(stages)
            stages = [[]]
        elif word in (">", ">&", ">>"):
            # Only 2>&1 and 2>/dev/null, which change nothing here.
            target = words[i + 1] if i + 1 < len(words) else ""
            if stages[-1][-1:] != ["2"] or target not in ("1", "/dev/null"):
                raise Refused("redirection is not available")
            stages[-1].pop()
            skip = True
        elif re.fullmatch(r"[;&|<>]+", word):
            raise Refused(f"{word} is not available; use | ; or &&")
        else:
            stages[-1].append(word)
    commands.append(stages)
    commands = [c for c in commands if c != [[]]]
    if not commands or any(not stage for c in commands for stage in c):
        raise Refused("empty command")
    return commands


def check_filter(words):
    name = words[0]
    if name not in FILTERS:
        raise Refused("pipes go only to head, tail, grep, sort, uniq, cut and wc")
    switches, valued, plain = FILTERS[name]
    patterns, rest, i = 0, 0, 1
    while i < len(words):
        word = words[i]
        if word == "--":
            rest += len(words) - i - 1
            break
        if name in ("head", "tail") and re.fullmatch(r"[-+]\d+", word):
            pass
        elif word.startswith("-") and len(word) > 1:
            if word.startswith("--"):
                raise Refused(f"{name}: long options are not available")
            for at, flag in enumerate(word[1:], 1):
                if flag in valued:
                    if at == len(word) - 1:
                        i += 1
                    patterns += flag == "e"
                    break
                if flag not in switches and not (name.endswith("grep") and flag.isdigit()):
                    raise Refused(f"{name}: -{flag} is not available")
        else:
            rest += 1
        i += 1
    allowed = 0 if patterns else plain
    if rest > allowed:
        raise Refused(f"{name}: files cannot be named; it reads from the pipe")


def check_first(words, arm):
    """The program and arguments to start a pipeline with."""
    if arm == "bloodhound":
        if words[0] != "bloodhound":
            raise Refused("the only program here is bloodhound")
        verb = next((w for w in words[1:] if w != "--json"), "")
        if verb == "run":
            raise Refused("programs cannot be run again; the recordings are made already")
        if verb not in ("show", "around", "diff", "query", "--help", "help"):
            raise Refused("available: bloodhound show, around, diff, query")
        # `diff --runs` records: it runs the two commands it is given.
        if any(w.split("=")[0] == "--runs" for w in words):
            raise Refused("programs cannot be run again; the recordings are made already")
        return words
    if words[0] == "cat":
        if len(words) > 1 and all(re.fullmatch(r"stat\.[ab]\.txt", w) for w in words[1:]):
            return words
        raise Refused("cat reads only stat.a.txt and stat.b.txt")
    if words[0] != "perf" or len(words) < 2 or words[1] not in PERF_COMMANDS:
        raise Refused("available: perf report, diff, script, annotate, evlist, and cat stat.a.txt stat.b.txt")
    verb = words[1]
    for word in words[2:]:
        # perf accepts any unambiguous beginning of a long option.
        option = word.split("=")[0]
        if option.startswith("--") and len(option) > 2 and any(r.startswith(option) for r in PERF_REFUSED):
            raise Refused(f"{option} is not available")
        if re.match(r"-[A-Za-z]", word) and word[1] in PERF_REFUSED_SHORT.get(verb, ""):
            raise Refused(f"{word[:2]} is not available")
        value = re.sub(r"^-[A-Za-z]", "", word.split("=", 1)[-1])
        if value.startswith(("/", "~")) or ".." in value.split("/"):
            raise Refused("files are in the current directory")
    if verb == "script":
        check_script_words(words[2:])
    stdio = ["--stdio"] if verb in ("report", "annotate") and "--stdio" not in words else []
    return [common.recorded_tools().get("perf") or common.find_perf(), *words[1:], *stdio]


def check_script_words(words):
    """A plain word names a script, or `record`, and both run programs."""
    for before, word in zip(["", *words], words):
        if not word.startswith("-") and before not in PERF_SCRIPT_VALUED:
            raise Refused(f"{word}: perf script takes options only")


def run_pipeline(stages, case, arm):
    first = check_first(stages[0], arm)
    for stage in stages[1:]:
        check_filter(stage)
    top = common.case_dir(case)
    env = {"PATH": common.recorded_tools().get("path") or os.environ.get("PATH", ""), "HOME": str(top), "LC_ALL": "C", "DEBUGINFOD_URLS": "",
           "PERF_CONFIG": "/dev/null", "BLOODHOUND_HOME": str(top / "bloodhound")}
    if arm == "bloodhound":
        program = shutil.which(os.environ.get("BLOODHOUND_BIN", "bloodhound"))
        if not program:
            raise Refused("bloodhound is not installed for this test")
        first = [os.path.abspath(program), *first[1:]]
    cwd = top / ("perf" if arm == "perf" else "bloodhound")
    data = None
    for n, argv in enumerate([first, *stages[1:]]):
        done = subprocess.run(argv, cwd=cwd, env=env, input=data, timeout=TIMEOUT, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT if n == 0 else subprocess.DEVNULL,
                              stdin=subprocess.DEVNULL if data is None else None)
        data = done.stdout
    return data.decode(errors="replace")


def run(case, arm, line):
    """The text the agent sees for one command line."""
    out = []
    try:
        for stages in split(line):
            try:
                out.append(run_pipeline(stages, case, arm))
            except Refused as why:
                out.append(f"refused: {why}\n")
            except subprocess.TimeoutExpired:
                out.append("stopped: the command took too long\n")
    except Refused as why:
        out.append(f"refused: {why}\n")
    text = "".join(out)
    if len(text) > LIMIT:
        text = text[:LIMIT] + f"\n[output cut at {LIMIT} characters]\n"
    return text


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[2] not in ("bloodhound", "perf"):
        raise SystemExit(__doc__)
    common.names([sys.argv[1]])
    sys.stdout.write(run(*sys.argv[1:4]))
