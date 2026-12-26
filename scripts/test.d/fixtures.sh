#!/usr/bin/env bash
# fixtures: builds rfx and bfx, runs every scenario with its small arguments under strace, and
# checks the counts against fixtures/{rust,blood/bfx}/expected.json. Also checks that the
# overhead bench runs. Run from the repo root in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

scripts/build-fixtures
scripts/fixtures-expected --check --no-build

# The bench runs a fixture twice (plain and with a prefix) and prints JSON.
scripts/overhead-bench -n 2 -- out/fixtures/rfx noop > out/fixtures-bench.json
jq -e '.runs == 2 and (.min_ms <= .median_ms) and (.max_ms >= .median_ms)' out/fixtures-bench.json >/dev/null
echo "overhead-bench: ok"

echo "fixtures: ok"
