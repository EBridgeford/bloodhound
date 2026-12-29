# Agent-test cases about waiting, locks and memory

Laid out like `fixtures/agents` (`scripts/agent-test/README.md`), with a `case.json` in each case like the large ones:
`compare` asks why build B is slower than build A, `where` has its own question. `truth.json` is only for graders: never
copy it next to a recording, and whoever works on the profiler must not read it or the sources. These cases run only when
named.

A `where` case is recorded from build A only. Its build B is a patched program that serves to prove the known answer.

Cases: `heron`, `lupin`, `marten`, `osprey`, `quartz`, `sorrel`, `tansy`. They are held out: use each once, not for tuning
the tool or the skill. Each program prints its own counters on stderr.

```sh
export AGENT_TEST_DIR=/tmp/agent-test PYTHONDONTWRITEBYTECODE=1
python3 scripts/agent-test/build.py heron lupin marten osprey quartz sorrel tansy
python3 scripts/agent-test/record.py --arm bloodhound --bloodhound /path/to/bloodhound heron lupin marten osprey quartz sorrel tansy
```
