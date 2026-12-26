#!/usr/bin/env python3
# Runs a command with address randomization on (clears ADDR_NO_RANDOMIZE from this process's personality, which
# inherits into the command): `aslr.py CMD ARGS...`. The devshell (nix develop) runs with randomization off, so every
# PIE program maps at 0x555555554000 and bloodhound's symbolizer, which keys mappings by address alone (pkg/symbolize:
# "the latest mapping wins"), names one process's samples from another process's image. See docs/self-observation.md.
import ctypes
import os
import sys

ADDR_NO_RANDOMIZE = 0x0040000
libc = ctypes.CDLL(None, use_errno=True)
cur = libc.personality(0xFFFFFFFF)
if cur != -1 and cur & ADDR_NO_RANDOMIZE:
    libc.personality(cur & ~ADDR_NO_RANDOMIZE)
if len(sys.argv) < 2:
    sys.exit("usage: aslr.py CMD ARGS...")
os.execvp(sys.argv[1], sys.argv[1:])
