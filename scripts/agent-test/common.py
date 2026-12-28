"""Paths and the case list, shared by the agent-test scripts."""
import json
import os
import shutil
import subprocess
from pathlib import Path

HARNESS = Path(__file__).resolve().parent
REPO = HARNESS.parent.parent
CASES = REPO / "fixtures" / "agents"


def workdir() -> Path:
    """Where builds, recordings and results go. Never inside the repository."""
    return Path(os.environ.get("AGENT_TEST_DIR", "/tmp/agent-test")).resolve()


def names(wanted=None):
    every = sorted(p.parent.name for p in CASES.glob("*/truth.json"))
    unknown = [n for n in wanted or [] if n not in every]
    if unknown:
        raise SystemExit("unknown case: " + " ".join(unknown))
    return list(wanted) if wanted else every


def truth(name):
    return json.loads((CASES / name / "truth.json").read_text())


def case_dir(name) -> Path:
    return workdir() / "cases" / name


def binary(name, build) -> str:
    """Relative to the case directory, so recordings carry a neutral command."""
    return f"build/{build}/{name}"


def recorded_tools() -> dict:
    """The perf program and PATH that record.py saw, so the sandbox also works outside the devshell."""
    path = workdir() / "tools.json"
    return json.loads(path.read_text()) if path.exists() else {}


def find_perf() -> str:
    found = os.environ.get("PERF") or shutil.which("perf")
    if found:
        return found
    out = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", "nixpkgs#perf"],
                         capture_output=True, text=True, check=True).stdout.split()
    return next(p for p in (Path(o) / "bin" / "perf" for o in out) if p.exists()).as_posix()
