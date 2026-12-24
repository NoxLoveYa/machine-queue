#!/bin/bash
# Runs every test/*.test.sh (bash 3.2 compatible, macOS) and prints the totals. Exit 0 when each passes.
#   bash test/run.sh                (FAULT=1 bash test/run.sh adds test/fault-mac.test.sh)
#   JOBS=1 bash test/run.sh         (one suite after the other; default: one per CPU, side by side. Each suite has a temp folder and process tags of its own.)
# A suite's output is printed when it ends (it prints its failures and one total line), the times at the end, slowest first.
# The shell tests cover the macOS worker's scripts (remote/*.sh), which use macOS tools (ps lstart, stat -f, vm_stat): on another system they are
# skipped, with a SKIP line saying why. The controller's tests are Windows PowerShell (test/run.ps1).
here="$(cd "$(dirname "$0")" && pwd)"
if [ "$(uname -s)" != Darwin ]; then
  echo "SKIP: the shell tests need macOS (the worker's scripts use its ps, stat and vm_stat); this system is $(uname -s)"
  exit 0
fi
max="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null)}"
case "$max" in ''|*[!0-9]*|0) max=4 ;; esac
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# Each suite has a process group of its own (set -m at its start): its last checks look at its group for what it left, and must not see the others'.
# (a background job of a script ignores Ctrl-C: TERM each suite's group, so its own EXIT trap ends what it started)
trap 'for p in $(jobs -p); do kill -TERM -- "-$p" 2>/dev/null; done; wait; exit 130' INT TERM HUP
count=0
failed=0
waiting=()      # names of the suites started and not yet reported
one() {         # $1 = suite name: its output to a file, then `<exit code> <seconds>` (the file that says it has ended)
  local s rc
  s="$(date +%s)"
  bash "$here/$1.test.sh" > "$out/$1.out" 2>&1
  rc=$?
  echo "$rc $(($(date +%s) - s))" > "$out/$1.tmp" && mv "$out/$1.tmp" "$out/$1.rc"
}
report() {      # print the suites that have ended
  local n rc sec left=()
  for n in ${waiting[@]+"${waiting[@]}"}; do
    if [ ! -f "$out/$n.rc" ]; then left+=("$n"); continue; fi
    read -r rc sec < "$out/$n.rc"
    echo "== $n.test.sh ended after $sec s"
    cat "$out/$n.out"
    echo "$sec $n" >> "$out/times"
    [ "$rc" -eq 0 ] || failed=$((failed + 1))
  done
  waiting=(${left[@]+"${left[@]}"})
}
start() {
  while [ "${#waiting[@]}" -ge "$max" ]; do sleep 1; report; done
  count=$((count + 1))
  waiting+=("$1")
  set -m
  one "$1" &
  set +m
}
drain() { while [ "${#waiting[@]}" -gt 0 ]; do sleep 1; report; done; }

for f in "$here"/*.test.sh; do
  [ -e "$f" ] || continue
  n="$(basename "$f" .test.sh)"
  [ "$n" = fault-mac ] || start "$n"
done
drain
# the fault-injection suite starts real processes and takes minutes (docs/fault-injection.md): FAULT=1 adds it, alone; `bash test/fault-mac.test.sh` runs it by itself
if [ "${FAULT:-}" = 1 ] && [ -e "$here/fault-mac.test.sh" ]; then start fault-mac; drain; fi

if [ "$count" -eq 0 ]; then
  echo "TOTAL files=0 (no shell tests)"
  exit 0
fi
echo "TIMES (s), slowest first:"
sort -rn "$out/times" | while read -r sec n; do echo "  $sec  $n.test.sh"; done
echo "TOTAL files=$count failed=$failed"
[ "$failed" -eq 0 ]
