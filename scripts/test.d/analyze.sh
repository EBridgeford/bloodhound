#!/usr/bin/env bash
# Every finding code analyze can emit must be documented in docs/findings.md and pkg/analyze/README.md.
set -euo pipefail
cd "$(dirname "$0")/../.."
codes=$(grep -ho 'finding("[^"]*"' pkg/analyze/*.blood | sed 's/^finding("//; s/"$//' | sort -u)
if [ -z "$codes" ]; then
  echo "analyze: no finding codes found in pkg/analyze/*.blood" >&2
  exit 1
fi
status=0
for c in $codes; do
  for doc in docs/findings.md pkg/analyze/README.md; do
    if ! grep -qF "\`$c\`" "$doc"; then
      echo "analyze: $c is not documented in $doc" >&2
      status=1
    fi
  done
done
echo "analyze: $(echo "$codes" | wc -w) finding codes documented"
exit $status