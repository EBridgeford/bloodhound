#!/usr/bin/env bash
# fixtures: builds rfx and bfx, runs every scenario with its small arguments under strace, and
# checks the counts against fixtures/{rust,blood/bfx}/expected.json. Run from the repo root in the devshell (just test-scripts does this).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

scripts/build-fixtures
scripts/fixtures-expected --check --no-build

echo "fixtures: ok"
