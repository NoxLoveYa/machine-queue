#!/bin/bash
# Runs every test/*.test.sh (bash 3.2 compatible, macOS) and prints the totals. Exit 0 when each passes.
#   bash test/run.sh
# The shell tests cover the macOS worker's scripts (remote/*.sh), which use macOS tools (ps lstart, stat -f, vm_stat): on another system they are
# skipped, with a SKIP line saying why. The controller's tests are Windows PowerShell (test/run.ps1).
here="$(cd "$(dirname "$0")" && pwd)"
if [ "$(uname -s)" != Darwin ]; then
  echo "SKIP: the shell tests need macOS (the worker's scripts use its ps, stat and vm_stat); this system is $(uname -s)"
  exit 0
fi
count=0
failed=0
for f in "$here"/*.test.sh; do
  [ -e "$f" ] || continue
  count=$((count + 1))
  echo "== $(basename "$f")"
  bash "$f" || failed=$((failed + 1))
done
if [ "$count" -eq 0 ]; then
  echo "TOTAL files=0 (no shell tests)"
  exit 0
fi
echo "TOTAL files=$count failed=$failed"
[ "$failed" -eq 0 ]
