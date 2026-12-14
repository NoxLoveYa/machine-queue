#!/bin/bash
# Runs every test/*.test.sh (bash 3.2 compatible, macOS) and prints the totals. Exit 0 when each passes.
#   bash test/run.sh
# Nothing runs here yet: the controller is Windows (test/run.ps1). The shell tests of the macOS worker arrive with the transport.
here="$(cd "$(dirname "$0")" && pwd)"
count=0
failed=0
for f in "$here"/*.test.sh; do
  [ -e "$f" ] || continue
  count=$((count + 1))
  echo "== $(basename "$f")"
  bash "$f" || failed=$((failed + 1))
done
if [ "$count" -eq 0 ]; then
  echo "TOTAL files=0 (no shell tests yet)"
  exit 0
fi
echo "TOTAL files=$count failed=$failed"
[ "$failed" -eq 0 ]
