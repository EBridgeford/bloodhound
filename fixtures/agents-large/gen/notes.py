#!/usr/bin/env python3
"""Writes the text tree for this case from a fixed seed. usage: notes.py OUT_DIR"""
import random
import sys
from pathlib import Path

SEED = 31337
WORDS = ("amber basin cedar delta ember fjord grove harbor inlet juniper kestrel lagoon meadow nectar orchard "
         "prairie quarry ridge summit tundra upland valley willow yarrow zephyr a an of to and the in on it "
         "naïve café Ärger 北海 Δέλτα 1024 0x1f error: warning: retry_count user_id").split()


def main(out):
    rng = random.Random(SEED)
    lines = [" ".join(rng.choice(WORDS) for _ in range(rng.randrange(3, 22))) + "\n" for _ in range(20000)]
    blocks = ["".join(rng.choice(lines) for _ in range(40)) for _ in range(3000)]
    out = Path(out)
    for d in range(40):
        folder = out / f"set{d:02d}"
        folder.mkdir(parents=True, exist_ok=True)
        for f in range(500):
            count = rng.choice([1, 2, 4, 8, 16, 40])
            (folder / f"note{f:03d}.txt").write_text("".join(rng.choice(blocks) for _ in range(count)))


if __name__ == "__main__":
    main(sys.argv[1])
