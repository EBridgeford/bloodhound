#!/usr/bin/env python3
"""Writes the input tree for this case: Python files from a fixed seed. usage: pytree.py OUT_DIR"""
import random
import sys
from pathlib import Path

SEED = 20261228
PACKAGES = 24
FILES = 60

WORDS = ("account batch cache digest entry field group header index job key limit model node offset page "
         "queue record session token user value window").split()
MODULES = ["os", "sys", "re", "json", "math", "time", "logging", "itertools", "functools", "collections",
           "pathlib", "typing", "datetime", "subprocess", "hashlib"]


def name(rng, n=2):
    return "_".join(rng.choice(WORDS) for _ in range(n))


def statement(rng, names, pad):
    a, b, c = (rng.choice(names) for _ in range(3))
    k = rng.randrange(1, 1000)
    fresh = name(rng)
    names.append(fresh)
    pick = rng.randrange(14)
    if pick == 0:
        return [f"{pad}{fresh} = [{b} + {k} for {b} in range(len({a})) if {b} % 3]"]
    if pick == 1:
        return [f"{pad}{fresh} = {{'{name(rng)}': {a}, '{name(rng)}': {b}, 'size': {k}}}"]
    if pick == 2:
        return [f"{pad}if {a} is not None and len({b}) > {k}:", f"{pad}    {fresh} = os.path.join({a}, str({c}))",
                f"{pad}else:", f"{pad}    {fresh} = '%s-%d' % ({a}, {k})"]
    if pick == 3:
        return [f"{pad}for {fresh}, item in enumerate(sorted({a}.items())):",
                f"{pad}    logging.info(f'{{{fresh}}}: {{item!r}} of {{{b}}}')"]
    if pick == 4:
        return [f"{pad}try:", f"{pad}    {fresh} = json.loads({a})",
                f"{pad}except (ValueError, TypeError) as error:", f"{pad}    raise RuntimeError(str(error)) from error"]
    if pick == 5:
        return [f"{pad}{fresh} = functools.reduce(lambda x, y: x * y % {k}, {a}, 1)"]
    if pick == 6:
        return [f"{pad}with open({a}, encoding='utf-8') as handle:", f"{pad}    {fresh} = handle.read().split(',')"]
    if pick == 7:
        return [f"{pad}{fresh} = re.sub(r'\\s+', ' ', str({a})).strip().lower()  # {name(rng, 3)}"]
    if pick == 8:
        return [f"{pad}while {k} > len({a}):", f"{pad}    {a} = {a} + [{b}]", f"{pad}{fresh} = {a}"]
    if pick == 9:
        return [f"{pad}{fresh} = datetime.datetime.now(datetime.timezone.utc).isoformat()"]
    if pick == 10:
        return [f"{pad}# {name(rng, 4)} must follow {name(rng)}",
                f"{pad}{fresh} = max({a}, {b}, key=lambda item: item.{name(rng)})"]
    if pick == 11:
        return [f"{pad}{fresh} = isinstance({a}, (int, float)) and math.floor({a}) == {k}"]
    if pick == 12:
        return [f"{pad}{fresh} = dict(zip({a}, {b}, strict=False))"]
    return [f"{pad}{fresh} = {a}.{name(rng)}({b}, {name(rng, 1)}={c}) or {k}"]


def function(rng, shared, pad, method):
    args = [name(rng) + f"_{i}" for i in range(rng.randrange(1, 5))]
    head = (["self"] if method else []) + [f"{a}: int" if rng.random() < 0.4 else a for a in args]
    lines = [f"{pad}def {name(rng, 3)}({', '.join(head)}):"]
    if rng.random() < 0.6:
        lines.append(f'{pad}    """Return the {name(rng, 1)} for one {name(rng, 1)}."""')
    names = args + shared[-4:]
    for _ in range(rng.randrange(4, 14)):
        lines += statement(rng, names, pad + "    ")
    lines.append(f"{pad}    return {rng.choice(names)}")
    return lines + [""]


def module(rng, size):
    lines = ['"""Generated module."""', ""]
    lines += [f"import {m}" for m in sorted(rng.sample(MODULES, 10))]
    lines += ["from dataclasses import dataclass, field", "from typing import Any, Optional", ""]
    shared = []
    for _ in range(5):
        shared.append(name(rng).upper())
        lines.append(f"{shared[-1]} = {rng.randrange(10000)}")
    lines.append("")
    while len(lines) < size:
        if rng.random() < 0.3:
            lines += ["", "@dataclass", f"class {name(rng).title().replace('_', '')}:",
                      f"    {name(rng)}: Optional[int] = None", f"    {name(rng)}: list = field(default_factory=list)", ""]
            for _ in range(rng.randrange(2, 7)):
                lines += function(rng, shared, "    ", True)
        else:
            lines += [""] + function(rng, shared, "", False)
    return "\n".join(lines) + "\n"


def main(out):
    rng = random.Random(SEED)
    out = Path(out)
    for p in range(PACKAGES):
        package = out / f"pkg{p:02d}"
        package.mkdir(parents=True, exist_ok=True)
        (package / "__init__.py").write_text("")
        for f in range(FILES):
            size = rng.choice([150, 300, 500, 800, 1500, 3000])
            (package / f"mod{f:03d}.py").write_text(module(rng, size))


if __name__ == "__main__":
    main(sys.argv[1])
