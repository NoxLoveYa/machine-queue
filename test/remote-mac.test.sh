#!/bin/bash
# Tests of the macOS side of remote/: the watchdog that goes in front of every call (watchdog.sh), agent.sh (stale-call cleanup, probe, prune, start,
# poll, stop) and runner.sh (the run's own limits). No network; every process the test starts is ended by pid at the end. Run: bash test/remote-mac.test.sh
# Exit code 0 when all pass. Written for bash 3.2 (macOS) and 5.x; it runs on a macOS machine (test/run.sh).
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_DIR="$SELF_DIR/../remote"
ROOT_TMP="$(mktemp -d)"
# The markers of the commands this test starts end in $TAG, which is this run's own: two copies of the test at once (two worktrees) never see each other's processes.
TAG="$$-$RANDOM-t"
T0="$(date +%s)"      # the test began: a process of a recorded group that started later is ours
# Every process the test starts has `<pid> <start>` appended to $ROOT_TMP/pids, and its process group id to $ROOT_TMP/pgids (the test's own group left out); the end (the EXIT trap, and
# before the last check) ends them by pid AND start, never by name and never a pid that now belongs to somebody else (other sessions' processes share the names): TERM first (a stub's
# trap ends its own child), a bounded wait, then KILL; a tracked process that leads a group of its own gets the signal for its whole group. The last check (group_left) finds what a
# command left in those groups. After a run that was killed (no trap): `ps -p` each pid in that file, then end it.
pstart_of() { /usr/bin/env -u TZ LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
pgid_of() { ps -o pgid= -p "$1" 2>/dev/null | tr -d ' '; }
MYPG="$(pgid_of $$)"
track() {
  local p s g
  for p in "$@"; do
    [ -n "$p" ] || continue; s="$(pstart_of "$p")"; [ -n "$s" ] || continue
    echo "$p $s" >> "$ROOT_TMP/pids"
    g="$(pgid_of "$p")"; [ -n "$g" ] && [ "$g" != "$MYPG" ] && echo "$g" >> "$ROOT_TMP/pgids"
  done
  return 0
}
# 0 when $1 is a process this test tracked and it is still the one it recorded (not a stranger that was given its pid)
ours() { local s; s="$(awk -v p="$1" '$1 == p { s = $0; sub(/^[0-9]+ /, "", s) } END { print s }' "$ROOT_TMP/pids" 2>/dev/null)"; [ -n "$s" ] && [ "$(pstart_of "$1")" = "$s" ]; }
tracked_alive() { local p s; while read -r p s; do [ -n "$p" ] && [ "$(pstart_of "$p")" = "$s" ] && return 0; done < "$ROOT_TMP/pids" 2>/dev/null; return 1; }
reap_tracked() {
  local p s sig i
  [ -f "$ROOT_TMP/pids" ] || return 0
  for sig in TERM KILL; do
    while read -r p s; do
      [ -n "$p" ] && [ "$(pstart_of "$p")" = "$s" ] || continue
      [ "$(pgid_of "$p")" = "$p" ] && kill "-$sig" -- "-$p" 2>/dev/null
      kill "-$sig" "$p" 2>/dev/null
    done < "$ROOT_TMP/pids"
    [ "$sig" = TERM ] || break
    i=0; while tracked_alive && [ $i -lt 40 ]; do sleep 0.25; i=$((i + 1)); done
    tracked_alive || return 0
  done
}
cleanup() { reap_tracked; rm -rf "$ROOT_TMP"; }
trap cleanup EXIT
# Processes of this test's own process group that outlived it: its descendants (a leftover `sleep 300` is one) and orphans that went to launchd, never its ancestors
# (the harness that runs it), the check's own `ps` and `awk`, or processes of the harness that have a live parent of their own. Prints them; 0 = none.
strays() {
  local pg anc x
  pg="$(pgid_of $$)"; anc=" "; x=$$
  while [ -n "$x" ] && [ "$x" -gt 1 ]; do anc="$anc$x "; x="$(ps -o ppid= -p "$x" 2>/dev/null | tr -d ' ')"; done
  ps -axo pid=,ppid=,pgid=,command= 2>/dev/null | awk -v me="$$" -v pg="$pg" -v anc="$anc" -v mycmd="$(ps -o command= -p $$ 2>/dev/null)" '
    { pid[NR] = $1; ppid[NR] = $2; pgd[NR] = $3; cmd[NR] = $0; sub(/^ *[0-9]+ +[0-9]+ +[0-9]+ +/, "", cmd[NR]); n = NR }
    END {
      d[me] = 1; grew = 1
      while (grew) { grew = 0; for (i = 1; i <= n; i++) if (!(pid[i] in d) && (ppid[i] in d)) { d[pid[i]] = 1; grew = 1 } }
      for (i = 1; i <= n; i++) {
        if (pgd[i] != pg || pid[i] == me || index(anc, " " pid[i] " ")) continue
        if (cmd[i] ~ /^(\/bin\/)?ps -axo / || cmd[i] ~ /^(\/usr\/bin\/)?awk -v me/ || cmd[i] ~ /^\(.*\)$/) continue
        if (ppid[i] == me && cmd[i] == mycmd) continue
        if (ppid[i] == 1 || (pid[i] in d)) { found = 1; print pid[i] " " cmd[i] }
      }
      exit found ? 1 : 0
    }'
}
# 0 when nothing is left of this test's group, waiting (bounded) for a process that is on its way out
no_strays() { local i=0 out; while :; do out="$(strays)" && return 0; [ $i -ge 50 ] && { echo "$out" >&2; return 1; }; sleep 0.2; i=$((i + 1)); done; }
PASS=0; FAIL=0
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; fi; }
# A hook that never ends writes its own pid (`echo $$ >> <file>; exec sleep 900`: the exec keeps the pid), and is found by that pid, never by its command line: a sleep of the same length that
# another run's hook has (bash 3.2's RANDOM is the same in shells started together, so two runs drew the same length) is not ours. True when one of the pids in $1 lives.
hook_left() { local p; for p in $(cat "$1" 2>/dev/null); do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
export -f hook_left
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
wait_gone() { local i=0; while kill -0 "$1" 2>/dev/null && [ $i -lt "${2:-250}" ]; do sleep 0.2; i=$((i + 1)); done; ! kill -0 "$1" 2>/dev/null; }
wait_for() { local i=0; while ! grep -qE -- "$2" "$1" 2>/dev/null && [ $i -lt "${3:-250}" ]; do sleep 0.2; i=$((i + 1)); done; grep -qE -- "$2" "$1" 2>/dev/null; }
has() { grep -qE -- "$2" "$1"; }
# the pid of a run's command: `child` is `<pid> <start>`
cpid() { cut -d' ' -f1 "$1" 2>/dev/null; }
lacks() { ! grep -qE -- "$2" "$1" 2>/dev/null; }
# watchdog text with its limit
dog() { sed -e "s/@@SEC@@/$1/" -e "s/@@CALL@@/${2:-$1}/" "$REMOTE_DIR/watchdog.sh"; }      # $1 = the watchdog's limit, $2 = the caller's timeout (default: the same)

# ---- etime_sec: the formats of ps -o etime ----
eval "$(sed -n '/^etime_sec()/,/^}/p' "$REMOTE_DIR/agent.sh")"
# seconds a process has lived
age_of() { etime_sec "$(ps -o etime= -p "$1" 2>/dev/null | tr -d ' ')"; }
check "etime_sec: mm:ss" [ "$(etime_sec 05:09)" = 309 ]
check "etime_sec: leading zeros are not octal" [ "$(etime_sec 08:08)" = 488 ]
check "etime_sec: hh:mm:ss" [ "$(etime_sec 01:02:03)" = 3723 ]
check "etime_sec: dd-hh:mm:ss" [ "$(etime_sec 2-01:02:03)" = 176523 ]

# ---- 1. the watchdog ends the call at its limit, its child, and leaves a runner alone ----
T="$ROOT_TMP/dog"; mkdir -p "$T/bin"
# A fake runner (its command line names bin/runner.sh) that ends its own child: the TERM trap kills the sleep and records nothing else; the sleep's pid is in <root>/runner.kid
# (never a `pkill -P` after the parent is gone: the child would be reparented and live on).
write_stub_runner() { printf '#!/bin/bash\ntrap '"'"'kill "$k" 2>/dev/null; exit 0'"'"' TERM INT HUP\nsleep 300 & k=$!\necho "$k" > "${0%%/bin/runner.sh}/runner.kid"\nwait "$k"\n' > "$1"; }
write_stub_runner "$T/bin/runner.sh"
{
  dog 3
  cat <<EOS
nohup bash "$T/bin/runner.sh" </dev/null >/dev/null 2>&1 &
echo \$! > "$T/runner.pid"
sh -c 'echo \$\$ > "$T/sleep.pid"; exec sleep 300'
EOS
} > "$T/call.sh"
bash -s < "$T/call.sh" > "$T/call.out" 2>&1 &
CALL=$!; track "$CALL"; disown "$CALL"
wait_for "$T/sleep.pid" '^[0-9]+$' 100; wait_for "$T/runner.pid" '^[0-9]+$' 100; wait_for "$T/runner.kid" '^[0-9]+$' 100
SLEEP="$(cat "$T/sleep.pid" 2>/dev/null)"; RUNNER="$(cat "$T/runner.pid" 2>/dev/null)"; RKID="$(cat "$T/runner.kid" 2>/dev/null)"; track "$SLEEP" "$RUNNER" "$RKID"
gone_pid() { [ -n "$1" ] && ! kill -0 "$1" 2>/dev/null; }
live_pid() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
wait_gone "$CALL" 100
check "watchdog: the call ended at its limit (3 s + 2 s grace)" dead "$CALL"
check "watchdog: its foreground sleep is gone" gone_pid "$SLEEP"
check "watchdog: the runner it started with nohup lives" live_pid "$RUNNER"
kill "$RUNNER" 2>/dev/null; wait_gone "$RUNNER" 30; wait_gone "$RKID" 30
check "watchdog: the fake runner ended its own child when the test ended it (nothing of section 1 is left)" gone_pid "$RKID"

# ---- 2. a call that ends on its own leaves no watchdog and no orphan sleep ----
SEC=$((4000 + RANDOM % 1000))
{ dog "$SEC"; echo 'sleep 1; echo quick-done'; } > "$T/quick.sh"
bash -s < "$T/quick.sh" > "$T/quick.out" 2>&1 &
QUICK=$!; track "$QUICK"
wait_gone "$QUICK" 150
check "normal call: ends at once with its answer" has "$T/quick.out" 'quick-done'
sleep 1
check "normal call: no mq-watchdog process is left" lacks <(ps -axo command=) "[m]q-watchdog $QUICK $SEC"
check "normal call: no orphan sleep of the watchdog is left" lacks <(ps -axo command=) "^sleep $SEC\$"

# ---- 3. the cleanup of agent.sh: stops our own old calls, never a runner, never a call of another shape ----
# A leftover is the real shape of a call: `bash -s <marker>` with its script on a stdin that never closes (a stand-in for `bash -s`: a test never
# matches another session's live call). It starts a sleep (must die) and a fake runner (bin/runner.sh, must live), then blocks in `wait`.
C="$ROOT_TMP/clean"; mkdir -p "$C/root/bin"
MARK="mq-test-$$-$RANDOM"
write_stub_runner "$C/root/bin/runner.sh"
mkfifo "$C/in1" "$C/in2" "$C/in3"
bash -s "$MARK" < "$C/in1" > /dev/null 2>&1 &
LEFT=$!; track "$LEFT"
# a call of another shape (decoy) that is as old as the leftover
bash -s "decoy-$MARK" < "$C/in2" > /dev/null 2>&1 &
DECOY=$!; track "$DECOY"
# a stranger: a `bash -s` of the very shape of a call (the user's own `ssh host bash -s`), as old, that no agent call registered: it is never ours to stop
bash -s "$MARK" < "$C/in3" > /dev/null 2>&1 &
STRANGER=$!; track "$STRANGER"
exec 7> "$C/in1" 8> "$C/in2" 9> "$C/in3"       # the scripts arrive, their stdin stays open (the client has died, sshd keeps the pipe)
printf 'wait\n' >&9
# every agent call is on record while it runs: `<root>/calls/<pid>` = `<pid> <start>`; a leftover of the controller's is one whose record is there
register_call() { mkdir -p "$C/root/calls"; echo "$1 $(pstart_of "$1")" > "$C/root/calls/$1"; }
register_call "$LEFT"
printf 'sleep 301 &\necho $! > "%s/kid.pid"\nnohup bash "%s/root/bin/runner.sh" </dev/null >/dev/null 2>&1 &\necho $! > "%s/runner.pid"\nwait\n' "$C" "$C" "$C" >&7
printf 'wait\n' >&8
wait_for "$C/kid.pid" '^[0-9]+$' 100; wait_for "$C/runner.pid" '^[0-9]+$' 100; wait_for "$C/root/runner.kid" '^[0-9]+$' 100
KID="$(cat "$C/kid.pid" 2>/dev/null)"; CRUNNER="$(cat "$C/runner.pid" 2>/dev/null)"; CRKID="$(cat "$C/root/runner.kid" 2>/dev/null)"; track "$KID" "$CRUNNER" "$CRKID"
agent() { # action, then VAR=value pairs for the environment of the agent
  local act=$1; shift
  env ACTION="$act" ROOT="$C/root" BOOT_CMD='bash -s' STALE_LONG_SEC=2400 "$@" bash "$REMOTE_DIR/agent.sh"
}
agent prepare TEST_BOOT_CMD="bash -s $MARK" > "$C/p1.out" 2>&1
check "cleanup: a call younger than its limit (40 min) is left alone" alive "$LEFT"
check "cleanup: prepare answers" has "$C/p1.out" '^RC-OK busy='
lacks_p1() { lacks "$C/p1.out" 'mq-cleanup'; }; check "cleanup: and says nothing" lacks_p1
# older than 2 s: with the limit at 1 s
i=0; while [ "$(age_of "$LEFT")" -lt 2 ] 2>/dev/null && [ $i -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
agent prepare TEST_BOOT_CMD="bash -s $MARK" TEST_STALE_LONG_SEC=1 > "$C/p2.out" 2>&1
check "cleanup: the old call is stopped" dead "$LEFT"
check "cleanup: its sleep is stopped with it" gone_pid "$KID"
check "cleanup: the runner it started lives" live_pid "$CRUNNER"
check "cleanup: a call of another shape (bash -s decoy) is spared" alive "$DECOY"
check "cleanup (Q7T 5): a bash -s of the very shape and age that no agent call registered (the user's own) is spared" alive "$STRANGER"
check "cleanup (Q7T 5): the stopped call's record is gone, and no record of a stranger was made" bash -c "[ ! -e '$C/root/calls/$LEFT' ] && [ ! -e '$C/root/calls/$STRANGER' ]"
register_call "$DECOY"
check "cleanup: one mq-cleanup line, naming the pid" has "$C/p2.out" "^mq-cleanup: stopped leftover agent call pid $LEFT \\(age [0-9]+ min, [0-9]+ processes\\)"
check "cleanup: the log has the line too" has "$C/root/agent-cleanup.log" "pid $LEFT "
# probe runs it as well: the decoy's shape, now listed, goes; the answer stays whole
agent probe TEST_BOOT_CMD="bash -s decoy-$MARK" TEST_STALE_LONG_SEC=1 > "$C/p3.out" 2>&1
check "cleanup: probe runs it too (the second call, now listed, is stopped)" dead "$DECOY"
check "cleanup: and the runner still lives" live_pid "$CRUNNER"
check "cleanup: probe still answers" has "$C/p3.out" '^host='
agent probe TEST_BOOT_CMD="bash -s $MARK" TEST_STALE_LONG_SEC=1 > "$C/p4.out" 2>&1
lacks_p4() { lacks "$C/p4.out" 'mq-cleanup'; }; check "cleanup: and finds nothing more to stop" lacks_p4
check "cleanup (Q7T 5): after every call above the stranger is still there (it never was registered)" alive "$STRANGER"
# a record whose process is gone (or is another process now: a reused pid) is dropped by the next cleanup, nothing signalled
echo "999999 Mon Jan  1 00:00:00 2001" > "$C/root/calls/999999"
agent probe TEST_BOOT_CMD="bash -s $MARK-d2" TEST_STALE_LONG_SEC=1 > "$C/p4b.out" 2>&1
check "cleanup (Q7T 5): the record of a dead call is dropped" bash -c "[ ! -e '$C/root/calls/999999' ]"
kill "$CRUNNER" 2>/dev/null; wait_gone "$CRUNNER" 30; wait_gone "$CRKID" 30
check "cleanup: the fake runner and its sleep are gone when the test ended it" gone_pid "$CRKID"
exec 7>&- 8>&- 9>&-

# ---- 3b. (Q2T 5) a call stuck before its script arrived is on no record (the script writes the record): it is found by its exact command line alone ----
# Our calls are `bash -s mq-call` (agent.sh UNREG_CMD); the test uses a command line of its own (TEST_UNREG_CMD, TEST_STALE_UNREG_SEC) so that it never ends another session's call. A call of
# that exact shape, older than the limit, with no record, is ended with what it started; a plain `bash -s` (the user's own) and a call of another shape live.
U="$ROOT_TMP/unreg"; mkdir -p "$U"
UMARK="mq-test-unreg-$$-$RANDOM"
mkfifo "$U/in1" "$U/in2" "$U/in3"
bash -s "$UMARK" < "$U/in1" > /dev/null 2>&1 &
STUCK=$!; track "$STUCK"
bash -s < "$U/in2" > /dev/null 2>&1 &
PLAIN=$!; track "$PLAIN"
bash -s "other-$UMARK" < "$U/in3" > /dev/null 2>&1 &
OTHER=$!; track "$OTHER"
exec 7> "$U/in1" 8> "$U/in2" 9> "$U/in3"
printf 'sleep 302 &\necho $! > "%s/kid.pid"\nwait\n' "$U" >&7
printf 'wait\n' >&8; printf 'wait\n' >&9
wait_for "$U/kid.pid" '^[0-9]+$' 100
UKID="$(cat "$U/kid.pid" 2>/dev/null)"; track "$UKID"
check "unregistered call: the stuck call has no record" bash -c "[ ! -e '$C/root/calls/$STUCK' ]"
agent prepare TEST_UNREG_CMD="bash -s $UMARK" TEST_BOOT_CMD="bash -s nomatch-$UMARK" > "$U/p0.out" 2>&1
check "unregistered call: younger than the limit (40 min here) it is left alone" alive "$STUCK"
i=0; while [ "$(age_of "$STUCK")" -lt 2 ] 2>/dev/null && [ $i -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
agent prepare TEST_UNREG_CMD="bash -s $UMARK" TEST_STALE_UNREG_SEC=1 TEST_BOOT_CMD="bash -s nomatch-$UMARK" > "$U/p1.out" 2>&1
check "unregistered call: the exact command line, older than the limit, no record: ended" dead "$STUCK"
check "unregistered call: its sleep is ended with it" gone_pid "$UKID"
check "unregistered call: a plain bash -s (the user's own) and a call of another shape live" bash -c "kill -0 $PLAIN && kill -0 $OTHER"
check "unregistered call: one mq-cleanup line names it" has "$U/p1.out" "^mq-cleanup: stopped leftover agent call pid $STUCK \\(age [0-9]+ min, [0-9]+ processes\\)"
exec 7>&- 8>&- 9>&-

# ---- 4. the probe's capacity and the machine's `Heavy` section (a heavy job is busy; a process the section ignores, such as a server, is not) ----
agent probe TEST_BOOT_CMD="bash -s $MARK-d2" > "$C/p5.out" 2>&1
total_ok() { awk -F= '/^mem_total_gb=/ {t = $2} /^mem_free_gb=/ {f = $2} /^cpus=/ {c = $2} END {exit !(t > 0 && c > 0 && t >= f)}' "$C/p5.out"; }
check "probe: mem_total_gb and cpus are reported, the memory above what is free" total_ok
check "probe: no toolchain asked (no CHANNEL), so no rustc= line, and no xwin= line" lacks "$C/p5.out" '^(rustc|xwin)='
check "probe: no Heavy section gives heavy= and no heavy_heap or heavy_cpu line" bash -c "grep -qx 'heavy=' '$C/p5.out' && ! grep -qE '^heavy_(heap|cpu)=' '$C/p5.out'"
# The agent under test looks for processes that match HEAVY_MATCH (and not HEAVY_IGNORE) where a project would name its heavy tool: a real process of another
# session cannot change these checks, because the pattern names a word of this test's own ($HP). A stub is `bash -c 'sleep 60; :'` with $HP, a class word and arguments
# as its own arguments: its command line is that of a heavy tool, its `sleep` child is its only child. Each stub is ended by its pid and its child's (no process group
# is needed), and the test waits, bounded, until `ps` shows the stub's command line before the probe looks for it.
HP="mq-test-heavy-$$-$RANDOM"
STUB=; STUBKID=; ALLKIDS=
start_stub() {    # $1: the class word (analyze.Run or another), then the arguments of the stub
  local i=0
  bash -c 'sleep 60; :' "$HP" "$@" </dev/null >/dev/null 2>&1 &
  STUB=$!; track "$STUB"; STUBKID=
  while [ $i -lt 50 ]; do
    if ps -p "$STUB" -o command= 2>/dev/null | grep -qF -- "$HP $1"; then STUBKID="$(pgrep -P "$STUB" 2>/dev/null | head -1)"; [ -n "$STUBKID" ] && break; fi
    sleep 0.1; i=$((i + 1))
  done
  track "$STUBKID"; ALLKIDS="$ALLKIDS $STUBKID"
}
stop_stub() { ours "$1" || return 0; pkill -KILL -P "$1" 2>/dev/null; kill -KILL "$1" 2>/dev/null; }
HEAVY_IGN='(^|[ "])--serve($|[ "])'
heavy_probe() { agent probe TEST_BOOT_CMD="bash -s $MARK-d2" HEAVY_MATCH="$HP.*analyze" HEAVY_IGNORE="$HEAVY_IGN" HEAVY_STATE_GLOB="$C/root/projects/*.state" HEAVY_NAME=analysis "$@" > "$C/$HP_OUT" 2>&1; }
HP_OUT=p6.out
start_stub analyze.Run -process x --serve
heavy_probe; stop_stub "$STUB"
check "probe: a heavy tool with the ignored word (--serve, a server) is not heavy" has "$C/p6.out" '^heavy=$'
mkdir -p "$C/root/projects"
printf 'status=running\nheap=12\ncpu=6\n' > "$C/root/projects/mq-test-run.state"
printf 'status=failed\nheap=30\ncpu=9\n' > "$C/root/projects/mq-test-old.state"
HP_OUT=p7.out
start_stub analyze.Run -import /x/y.exe
heavy_probe; stop_stub "$STUB"
check "probe: a heavy tool that imports (a job) gives heavy=<HEAVY_NAME>" has "$C/p7.out" '^heavy=analysis$'
check "probe: its settings come from a running state file (heavy_heap=12, heavy_cpu=6), a failed one's are ignored" bash -c "grep -qx 'heavy_heap=12' '$C/p7.out' && grep -qx 'heavy_cpu=6' '$C/p7.out'"
HP_OUT=p8.out
start_stub analyze.Run '"-process"' x '"--serve"'
heavy_probe; stop_stub "$STUB"
check "probe: the server's own quoted tokens are not heavy" has "$C/p8.out" '^heavy=$'
HP_OUT=p9.out
start_stub other.Main -import /x/y.exe
heavy_probe; stop_stub "$STUB"
check "probe: a process whose command line does not match is not heavy" has "$C/p9.out" '^heavy=$'
HP_OUT=p10.out
heavy_probe
check "probe: with every stub gone it gives heavy= again" has "$C/p10.out" '^heavy=$'
check "probe: no heavy_heap or heavy_cpu line without a heavy job, whatever state files lie there" lacks "$C/p10.out" '^heavy_(heap|cpu)='
rm -f "$C/root/projects/mq-test-run.state"
HP_OUT=p11.out
start_stub analyze.Run -import /x/y.exe
heavy_probe; stop_stub "$STUB"
check "probe: a heavy job with no running state file gives heavy= and no heavy_heap line (the machine's configured values are used)" bash -c "grep -qx 'heavy=analysis' '$C/p11.out' && ! grep -q '^heavy_heap=' '$C/p11.out'"
printf 'status=running\nheap=7\ncpu=3\n' > "$C/root/projects/mq-test-rel.state"
HP_OUT=p12.out
start_stub analyze.Run -import /x/y.exe
heavy_probe HEAVY_STATE_GLOB="projects/*.state" HEAVY_NAME=; stop_stub "$STUB"
check "probe: no HEAVY_NAME gives heavy=yes, and a glob that is not absolute is read from the root" bash -c "grep -qx 'heavy=yes' '$C/p12.out' && grep -qx 'heavy_heap=7' '$C/p12.out' && grep -qx 'heavy_cpu=3' '$C/p12.out'"
HP_OUT=p13.out
start_stub analyze.Run -import /x/y.exe
heavy_probe HEAVY_MATCH=; stop_stub "$STUB"
check "probe: an empty HEAVY_MATCH never reports a heavy job" has "$C/p13.out" '^heavy=$'
none_left() { local k; for k in $ALLKIDS; do kill -0 "$k" 2>/dev/null && return 1; done; return 0; }
check "probe: no stub child (sleep 60) is left behind" none_left
# the toolchain and cross-tool lines appear only when asked; a CHANNEL no tool knows gives an empty value, not a missing line
agent probe TEST_BOOT_CMD="bash -s $MARK-d2" CHANNEL=mq-test-no-such-channel PROBE_XWIN=1 > "$C/p14.out" 2>&1
check "probe: CHANNEL asks for the rustc= line and PROBE_XWIN for the xwin= line" bash -c "grep -q '^rustc=' '$C/p14.out' && grep -q '^xwin=' '$C/p14.out'"
# the prefix names the cleanup line; a prefix with a character that does not belong in a file name is refused
agent probe TEST_BOOT_CMD="bash -s $MARK-d2" MQ_PREFIX='a b' > "$C/p15.out" 2>&1; echo $? > "$C/p15.rc"
check "probe: a bad prefix answers RC-FAIL bad prefix, exit 3" bash -c "grep -qx 'RC-FAIL bad prefix' '$C/p15.out' && [ \"\$(cat '$C/p15.rc')\" = 3 ]"

# ---- 5. the runner records the peak memory of the command's process group (a small command, a few MB, never 0) ----
# The command waits until <run>/peak exists (the watchdog loop samples every 2 s), bounded at 30 s: no fixed sleep decides whether a tick came.
K="$ROOT_TMP/peak"; mkdir -p "$K/root/run/20261213-120000-abcd" "$K/src"
git init -q "$K/src" && git -C "$K/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
  && git init -q --bare "$K/root/repo.git" && git -C "$K/src" push -q "$K/root/repo.git" HEAD:refs/heads/wip/t
RD5="$K/root/run/20261213-120000-abcd"
cat > "$RD5/job.sh" <<EOS
JOB_RUN_ID='20261213-120000-abcd'
JOB_ROOT='$K/root'
JOB_WORKTREE='t'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$K/src" rev-parse HEAD)'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_PREFIX='zz'
JOB_PATH_APPEND='~/mq-test-bin:/mq-test-abs'
JOB_ENV+=(MQ_TEST_ENV='from-job-file')
JOB_CMD=(bash -c 'i=0; while [ ! -f "\$1/peak" ] && [ \$i -lt 150 ]; do sleep 0.2; i=\$((i + 1)); done; echo "rr=\$MQ_REMOTE_RUN"; echo "env=\$MQ_TEST_ENV"; echo "path=\$PATH"' x '$RD5')
EOS
bash "$REMOTE_DIR/runner.sh" "$RD5" </dev/null >/dev/null 2>&1 &
RUN5=$!; track "$RUN5"
wait_for "$RD5/exit" '^[0-9]+$' 300
check "peak: the run ended with exit 0" has "$RD5/exit" '^0$'
check "peak: the command saw MQ_REMOTE_RUN" has "$RD5/log" '^rr=20261213-120000-abcd$'
check "job file: a JOB_ENV line reaches the command" has "$RD5/log" '^env=from-job-file$'
check "job file: PathAppend is appended to PATH, a leading ~/ meaning HOME" bash -c "grep '^path=' '$RD5/log' | grep -qF ':$HOME/mq-test-bin:/mq-test-abs'"
check "job file: the prefix names the owner marker (.zz-owner, not .mq-owner)" bash -c "[ -f '$K/root/wt/t/.zz-owner' ] && [ ! -e '$K/root/wt/t/.mq-owner' ]"
peak_ok() { local v; v="$(cat "$RD5/peak" 2>/dev/null)"; case "$v" in ''|*[!0-9]*) return 1 ;; esac; [ "$v" -ge 1 ] && [ "$v" -lt 2048 ]; }
check "peak: <run>/peak is a whole number of MB, 1 or more and under 2048 for a small command" peak_ok
env ACTION=poll ROOT="$K/root" RUN_ID=20261213-120000-abcd OFFSET=0 bash "$REMOTE_DIR/agent.sh" > "$K/poll.out" 2>&1
poll_peak() { local f; f="$(grep '^RC|' "$K/poll.out" | tail -1 | awk -F'|' '{print $8}')"; [ -n "$f" ] && [ "$f" = "$(cat "$RD5/peak")" ]; }
check "peak: the poll line carries it as its 8th field" poll_peak
check "peak: no temp file is left in the run folder" lacks <(ls "$RD5") '^peak\.tmp$'

# ---- 5b. the usage of a run (docs/transport/limits-and-usage.md, "Usage"), with the hang rule off (JOB_IDLE_SECONDS unset): the sampler runs all the same ----
# The stub commits 200 MB and burns 4 CPU-seconds (perl loops until its OWN user + system time reaches 4 s: a fixed amount of work, whatever the load, never a wall-clock
# span), and its grandchild (a subshell's perl) uses 0.5 CPU-seconds and is gone in under a second: no tick can see it, `times` counts it. Run A is gated by a go file so the
# probe can look at it; run B is only the short grandchild.
M="$ROOT_TMP/usage"; mkdir -p "$M/root/run/20261214-120000-abcd" "$M/root/run/20261214-120001-abcd" "$M/src"
git init -q "$M/src" && git -C "$M/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
  && git init -q --bare "$M/root/repo.git" && git -C "$M/src" push -q "$M/root/repo.git" HEAD:refs/heads/wip/t
cat > "$M/stub.sh" <<'EOS'
#!/bin/bash
# $1 = the file to make once the 200 MB are committed, $2 = a go file to wait for (at most 30 s) after the work
perl -e '$s = "x" x (200 * 1024 * 1024); open F, ">", $ARGV[0]; print F "up"; close F; 1 while (times)[0] + (times)[1] < 4;' "$1" &
( perl -e '$x = 0; $x++ while (times)[0] < 0.5;' )
wait
i=0; while [ -n "$2" ] && [ ! -f "$2" ] && [ $i -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
echo stub-done
EOS
cat > "$M/grandchild.sh" <<'EOS'
#!/bin/bash
( perl -e '$x = 0; $x++ while (times)[0] < 0.5;' )
echo grandchild-done
EOS
write_usage_job() {     # $1 run id, then the command words
  local id="$1"; shift
  cat > "$M/root/run/$id/job.sh" <<EOS
JOB_RUN_ID='$id'
JOB_ROOT='$M/root'
JOB_WORKTREE='t'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$M/src" rev-parse HEAD)'
JOB_SLOTS=2
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=($*)
EOS
}
ufig() { sed -n "s/.*[ ^]$2=\([0-9.][0-9.]*\).*/\1/p" "$1" 2>/dev/null | head -1; }      # one figure of a usage file
ubetween() { awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v != "" && v + 0 >= lo && v + 0 <= hi) }'; }
RDA="$M/root/run/20261214-120000-abcd"
write_usage_job 20261214-120000-abcd bash "'$M/stub.sh'" "'$M/up'" "'$M/go'"
bash "$REMOTE_DIR/runner.sh" "$RDA" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$M/up" '.' 900
wait_for "$RDA/usage" '^v=1 run_sec=[0-9]+ mem_mb=[0-9]+ mem_max60_mb=[0-9]+ peak_mb=[2-9][0-9][0-9] ' 900
check "usage: a tick writes one whole line of key=value tokens (v=1, no final yet) with the peak at 200 MB or more" has "$RDA/usage" '^v=1 run_sec=[0-9]+ mem_mb=[0-9]+ mem_max60_mb=[0-9]+ peak_mb=[0-9]+ cores30=[0-9.]+ peak_cores=[0-9.]+ cpu_sec=[0-9.]+$'
check "usage: the live tick has no final=1 and its peak_mb is 200 or more" bash -c "! grep -q final=1 '$RDA/usage' && [ \"\$(sed -n 's/.* peak_mb=\\([0-9]*\\) .*/\\1/p' '$RDA/usage')\" -ge 200 ]"
env ACTION=probe ROOT="$M/root" bash "$REMOTE_DIR/agent.sh" > "$M/probe.out" 2>&1
check "probe: a run= line for the live run with mem_mb, mem_max60_mb, peak_mb (200 or more), cores30 and run_sec" has "$M/probe.out" '^run=20261214-120000-abcd mem_mb=[0-9]+ mem_max60_mb=[0-9]+ peak_mb=([2-9][0-9][0-9]|[0-9]{4,}) cores30=[0-9.]+ run_sec=[0-9]+$'
check "probe: mem_pressure is 1, 2 or 4" has "$M/probe.out" '^mem_pressure=(1|2|4)$'
check "probe: runners counts the live run" has "$M/probe.out" '^runners=1$'
: > "$M/go"
wait_for "$RDA/exit" '^[0-9]+$' 900
check "usage: the run ended with exit 0" has "$RDA/exit" '^0$'
check "usage: the final line (before the exit file) says final=1 and carries avg_cores" has "$RDA/usage" '^v=1 final=1 run_sec=[0-9]+ mem_mb=[0-9]+ mem_max60_mb=[0-9]+ peak_mb=[0-9]+ cores30=[0-9.]+ peak_cores=[0-9.]+ cpu_sec=[0-9.]+ avg_cores=[0-9.]+$'
check "usage: cpu_sec is 4 or more (the stub's own 4 CPU-seconds, the grandchild's 0.5 s on top), with room above for the load's overhead" ubetween "$(ufig "$RDA/usage" cpu_sec)" 4 8
check "usage: peak_mb is 200 or more" ubetween "$(ufig "$RDA/usage" peak_mb)" 200 100000
check "usage: avg_cores is above 0 and peak_cores at least avg_cores" bash -c "awk -v a='$(ufig "$RDA/usage" avg_cores)' -v p='$(ufig "$RDA/usage" peak_cores)' 'BEGIN { exit !(a > 0 && p >= a) }'"
check "usage: no temp or lock folder is left in the run folder" lacks <(ls "$RDA") '^(usage\.tmp|usage\.tick\.tmp|ulock|times\.[01])$'
env ACTION=poll ROOT="$M/root" RUN_ID=20261214-120000-abcd OFFSET=0 bash "$REMOTE_DIR/agent.sh" > "$M/poll.out" 2>&1
check "poll: the 9th field is the final tokens joined by commas, the 8th is still the peak" bash -c "grep '^RC|' '$M/poll.out' | tail -1 | awk -F'|' 'NF == 9 && \$9 ~ /^v=1,final=1,run_sec=[0-9]+,.*,cpu_sec=[0-9.]+,avg_cores=[0-9.]+\$/ && \$8 ~ /^[0-9]+\$/ { ok = 1 } END { exit !ok }'"
# B: only the short grandchild (under a second, between two ticks): its CPU is in cpu_sec all the same, and the sampler never saw it
RDB="$M/root/run/20261214-120001-abcd"
write_usage_job 20261214-120001-abcd bash "'$M/grandchild.sh'"
bash "$REMOTE_DIR/runner.sh" "$RDB" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RDB/exit" '^[0-9]+$' 900
check "grandchild: the run ended with exit 0" has "$RDB/exit" '^0$'
check "grandchild: a grandchild that lived under 1 s still counts in cpu_sec (0.4 to 2)" ubetween "$(ufig "$RDB/usage" cpu_sec)" 0.4 2
check "grandchild: the final line is there although no tick ran" has "$RDB/usage" '^v=1 final=1 '

# ---- 6. every run keeps its own runner copy (<run>/bin/runner.sh): a runner waiting in it finishes its own text, whoever rewrites bin/runner.sh ----
# Run A waits for a flag file inside its command. Run B starts with another runner text: the same up to the `wait` line, a different tail (`finish 42`).
# Written in place (the same inode), bash would read A's next commands from B's text at the old offset: A would end with 42 and B's log line. A checkout
# without this code rewrites the shared bin/runner.sh in place on every start; the test does that to the file while A waits.
W="$ROOT_TMP/swap"; mkdir -p "$W/root/run" "$W/root/bin" "$W/src"      # (bin: the agent's `prepare` makes it, the start under test does not)
git init -q "$W/src" && git -C "$W/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
  && git init -q --bare "$W/root/repo.git" && git -C "$W/src" push -q "$W/root/repo.git" HEAD:refs/heads/wip/t
b64() { base64 < "$1" | tr -d '\n'; }
WAITLINE="$(grep -n '^wait "\$CHILD"$' "$REMOTE_DIR/runner.sh" | head -1 | cut -d: -f1)"
{ head -n "$WAITLINE" "$REMOTE_DIR/runner.sh"; printf 'log "SECOND-RUNNER-TAIL"\nfinish 42\n'; } > "$W/runner-b.sh"
CUR_ROOT=      # the root the helpers below use; empty = $W/root (one block of the QH-M tests has a root of its own)
write_job() {     # $1 run id, $2 worktree, $3 the command (bash words), to $W/job-$1.sh
  cat > "$W/job-$1.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='${CUR_ROOT:-$W/root}'
JOB_WORKTREE='$2'
JOB_REF='wip/t'
JOB_COMMIT='$(git --git-dir "${CUR_ROOT:-$W/root}/repo.git" rev-parse refs/heads/wip/t)'
JOB_SLOTS=2
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=($3)
EOS
}
RA=20261213-130000-aaaa; RB=20261213-130001-bbbb
write_job "$RA" a "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$W/flagA'"
write_job "$RB" b "true"
# START_PATH (a folder of stubs, set around one start): the runner and everything it starts inherit it in front of PATH (the job's `Env` reaches the command only, never the runner)
start_run() { ( [ -z "$START_PATH" ] || export PATH="$START_PATH:$PATH"; env ACTION=start ROOT="${CUR_ROOT:-$W/root}" RUN_ID="$1" RUNNER_B64="$(b64 "$2")" JOB_B64="$(b64 "$W/job-$1.sh")" bash "$REMOTE_DIR/agent.sh" ); }
start_run "$RA" "$REMOTE_DIR/runner.sh" > "$W/startA.out" 2>&1
track "$(sed -n 's/^RC-STARTED //p' "$W/startA.out")"
wait_for "$W/root/run/$RA/child" '^[0-9]+( |$)' 300
track "$(cpid "$W/root/run/$RA/child")" "$(cut -d' ' -f1 "$W/root/run/$RA/pid" 2>/dev/null)"
check "runner swap: run A started and its command runs" has "$W/root/run/$RA/state" '^running$'
runner_names_run() { local c; c="$(ps -o command= -p "$(cut -d' ' -f1 "$W/root/run/$RA/pid")" 2>/dev/null)"; case "$c" in *"bin/runner.sh"*"$W/root/run/$RA"*) return 0 ;; esac; return 1; }
# What a checkout without this code does: it rewrites the shared bin/runner.sh IN PLACE (the same inode) with its own runner text.
cat "$W/runner-b.sh" > "$W/root/bin/runner.sh"
start_run "$RB" "$W/runner-b.sh" > "$W/startB.out" 2>&1
track "$(sed -n 's/^RC-STARTED //p' "$W/startB.out")"
wait_for "$W/root/run/$RB/exit" '^[0-9]+$' 300
check "runner swap: run B used the new runner text (exit 42, its tail line in its log)" has "$W/root/run/$RB/exit" '^42$'
check "runner swap: each run keeps its own copy, A's is still the first text" cmp -s "$REMOTE_DIR/runner.sh" "$W/root/run/$RA/bin/runner.sh"
check "runner swap: B's copy is the second text" cmp -s "$W/runner-b.sh" "$W/root/run/$RB/bin/runner.sh"
check "runner swap: no temp copy is left in a run's bin" lacks <(ls "$W/root/run/$RA/bin" "$W/root/run/$RB/bin") 'runner\.sh\.'
check "runner swap: the runner's command line names bin/runner.sh and its run folder (the call-tree skips and -Stop look for both)" runner_names_run

touch "$W/flagA"
wait_for "$W/root/run/$RA/exit" '^[0-9]+$' 300
check "runner swap: run A, still waiting when B started, ends with exit 0 (its own text, not B's)" has "$W/root/run/$RA/exit" '^0$'
last_is_took() { tail -n 1 "$W/root/run/$RA/log" | grep -qE '^remote: command took [0-9]+ s, exit 0$'; }
check "runner swap: A's log ends with A's own 'command took' line" last_is_took
check "runner swap: A's log does not carry B's tail" lacks "$W/root/run/$RA/log" 'SECOND-RUNNER-TAIL'

# ---- 7. a repeated `start` of one run id (the controller repeats it when ssh ends with 255) makes no second runner ----
# Two starts at once with the same run id and one job file: the call whose mkdir of <run>/claim succeeds starts the runner, the other waits for the
# runner's pid file and answers with that pid.
RC7=20261213-140000-cccc; RDC="$W/root/run/$RC7"
write_job "$RC7" c "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$W/flagC'"
start_run "$RC7" "$REMOTE_DIR/runner.sh" > "$W/startC1.out" 2>&1 &
S1=$!
start_run "$RC7" "$REMOTE_DIR/runner.sh" > "$W/startC2.out" 2>&1 &
S2=$!
wait "$S1" "$S2"
wait_for "$RDC/child" '^[0-9]+( |$)' 300
PC1="$(sed -n 's/^RC-STARTED //p' "$W/startC1.out")"; PC2="$(sed -n 's/^RC-STARTED //p' "$W/startC2.out")"
track "$PC1" "$PC2" "$(cpid "$RDC/child")" "$(cut -d' ' -f1 "$RDC/pid" 2>/dev/null)"
# runner processes of the run: bash processes whose command line names <run>/bin/runner.sh, not counting their own forks (a subshell has the same command line)
count_runners() {
  ps -axo pid=,ppid=,command= | awk -v rd="$RDC/bin/runner.sh" '
    { hit = ($3 ~ /bash$/ && index($0, rd)); if (hit) { m[$1] = 1; pp[$1] = $2 } }
    END { n = 0; for (p in m) if (!(pp[p] in m)) n++; print n }'
}
same_pid() { [ -n "$PC1" ] && [ "$PC1" = "$PC2" ]; }
check "start retry: both calls answer RC-STARTED with the same pid ('$PC1', '$PC2')" same_pid
check "start retry: that pid is the runner's own (the first word of its pid file)" [ "$PC1" = "$(cut -d' ' -f1 "$RDC/pid")" ]
check "start retry: one runner process names the run folder (bash .../bin/runner.sh)" [ "$(count_runners)" = 1 ]
touch "$W/flagC"
wait_for "$RDC/exit" '^[0-9]+$' 300
check "start retry: the run ends with exit 0" has "$RDC/exit" '^0$'
check "start retry: the log has one 'run $RC7 on' line" [ "$(grep -c "^remote: run $RC7 on " "$RDC/log")" = 1 ]

# ---- 8. a runner text that cannot be written starts nothing ----
# A text that does not decode, an empty one and one that does not parse: RC-FAIL, exit 3, no runner (no pid, no runner.out), no temp file left, and the
# run id is free to try again (the claim is given back).
bad_start() {     # $1 run id, $2 the runner text in base64, to $W/bad-$1.out; the exit code is in $W/bad-$1.rc
  env ACTION=start ROOT="$W/root" RUN_ID="$1" RUNNER_B64="$2" JOB_B64="$(b64 "$W/job-$RA.sh")" bash "$REMOTE_DIR/agent.sh" > "$W/bad-$1.out" 2>&1
  echo $? > "$W/bad-$1.rc"
}
no_leftovers() { [ ! -f "$W/root/run/$1/pid" ] && [ ! -e "$W/root/run/$1/runner.out" ] && [ ! -e "$W/root/run/$1/claim" ] && [ ! -e "$W/root/run/$1/bin/runner.sh" ] && [ -z "$(find "$W/root/bin" "$W/root/run/$1" -name 'runner.sh.*' 2>/dev/null)" ]; }
n=0
for kind in 'not-base64:!!!' 'empty:' "syntax:$(printf 'if then fi (((\n' | base64 | tr -d '\n')"; do
  n=$((n + 1)); BID="20261213-15000$n-dddd"; name="${kind%%:*}"; text="${kind#*:}"
  bad_start "$BID" "$text"
  check "bad runner write ($name): answers 'RC-FAIL cannot write the runner'" has "$W/bad-$BID.out" '^RC-FAIL cannot write the runner$'
  check "bad runner write ($name): exit code 3" has "$W/bad-$BID.rc" '^3$'
  check "bad runner write ($name): no runner, no pid file, no temp file, no claim" no_leftovers "$BID"
done

# ---- 9. `prepare` removes the temp copies of the runner that a dead start left (older than 10 minutes), the shared one and the per-run ones ----
mkdir -p "$W/root/bin" "$W/root/run/$RA/bin"
touch -t 202001010000 "$W/root/bin/runner.sh.111" "$W/root/run/$RA/bin/runner.sh.222"
: > "$W/root/bin/runner.sh.333"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare.out" 2>&1
check "prepare: an old temp copy in bin and one in a run's bin are gone" lacks <(ls "$W/root/bin" "$W/root/run/$RA/bin") 'runner\.sh\.(111|222)'
check "prepare: a young temp copy (a start may be writing it) stays, and the runner copy of the run stays" [ -f "$W/root/bin/runner.sh.333" -a -f "$W/root/run/$RA/bin/runner.sh" ]
# Q11t 2: a push never runs its own `gc --auto` (the prune's bounded gc is the one): prepare sets receive.autogc = false, on a repo.git it made and on one that was there, and twice is the same
PG="$ROOT_TMP/q11t-autogc"; mkdir -p "$PG"
env ACTION=prepare ROOT="$PG/new" bash "$REMOTE_DIR/agent.sh" > "$PG/prepare1.out" 2>&1; env ACTION=prepare ROOT="$PG/new" bash "$REMOTE_DIR/agent.sh" > "$PG/prepare2.out" 2>&1
check "prepare (Q11t 2): receive.autogc is false in the repo.git it created (and after a second prepare), and in the one that was there" bash -c "[ \"\$(git --git-dir '$PG/new/repo.git' config --get receive.autogc)\" = false ] && [ \"\$(git --git-dir '$W/root/repo.git' config --get receive.autogc)\" = false ] && [ \"\$(git --git-dir '$PG/new/repo.git' config --get-all receive.autogc | wc -l | tr -d ' ')\" = 1 ]"

# Q12t 4: a second prepare does not rewrite repo.git/config (a rewrite makes a new file: its inode changes) when receive.autogc is false already; a changed value is set to false again
CFG="$W/root/repo.git/config"; CFG_A="$(stat -f '%i %m' "$CFG")"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare-q12.out" 2>&1
CFG_B="$(stat -f '%i %m' "$CFG")"
git --git-dir "$W/root/repo.git" config receive.autogc true
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare-q12.out" 2>&1
check "prepare (Q12t 4): a second prepare leaves repo.git/config as it is ($CFG_A / $CFG_B), a changed receive.autogc is set to false again" bash -c "[ '$CFG_A' = '$CFG_B' ] && [ \"\$(git --git-dir '$W/root/repo.git' config --get receive.autogc)\" = false ]"
# Q12t 3: `stop` is written whole (temp, then rename): a hand stop over a `stop` that stands is never seen empty by a reader looping on the file meanwhile (bounded: 3 stops, 20000 reads each at most)
Q12E=0; Q12R=0
for n in 1 2 3; do
  Q12=20261216-100001-ccc$n; Q12D="$W/root/run/$Q12"; mkdir -p "$Q12D"
  sh -c 'echo $$' > "$Q12D/pid"; printf stop > "$Q12D/stop"      # a pid that is gone (no start recorded: not a live runner)
  env ACTION=stop ROOT="$W/root" RUN_ID="$Q12" WHY=hand bash "$REMOTE_DIR/agent.sh" > "$W/stop-$Q12.out" 2>&1 &
  Q12P=$!; track "$Q12P"; i=0
  while kill -0 "$Q12P" 2>/dev/null && [ $i -lt 20000 ]; do
    if [ -f "$Q12D/stop" ]; then Q12R=$((Q12R + 1)); [ -s "$Q12D/stop" ] || Q12E=$((Q12E + 1)); fi
    i=$((i + 1))
  done
  wait "$Q12P" 2>/dev/null
done
check "stop file (Q12t 3): $Q12R reads of it while 3 hand stops rewrote it, none empty ($Q12E), it says hand, the stop closed the run (exit 130), no stop.tmp is left" bash -c "[ $Q12R -gt 0 ] && [ $Q12E -eq 0 ] && [ \"\$(cat '$Q12D/stop')\" = hand ] && [ \"\$(cat '$Q12D/exit')\" = 130 ] && [ ! -e '$Q12D/stop.tmp' ] && grep -q '^RC-STOPPED .* not a live runner' '$W/stop-$Q12.out'"

# ---- 9b. prune judges a folder by the marker of its prefix: a folder of this clone whose controller worktree is gone is `stale`, any other marker is `foreign` ----
mkdir -p "$W/root/wt/pn"
printf 'repo=R1\npath=/p/one\nclone=/c\nname=pn\n' > "$W/root/wt/pn/.zz-owner"
prune_line() { # $1 prefix ('' = none sent: the default `mq`); the WT line of the folder `pn`
  env ACTION=prune ROOT="$W/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 ${1:+MQ_PREFIX=$1} bash "$REMOTE_DIR/agent.sh" 2>&1 | grep '^WT|pn|' | awk -F'|' '{print $5 "|" $6}'
}
check "prune: with its prefix (zz) the marker is ours: stale, nothing deleted (APPLY=0)" [ "$(prune_line zz)" = 'stale|0' ]
check "prune: with the default prefix (mq) a .zz-owner marker is no marker: foreign" [ "$(prune_line)" = 'foreign|0' ]
check "prune: the folder is still there (APPLY=0)" [ -d "$W/root/wt/pn" ]

# ---- 10. the hang rule (CPU of the command's process group), the runner's own time limit and a stop by hand: exit 124 / 130, not infrastructure ----
# Each run starts the way the controller starts it (agent start), with the job file's JOB_IDLE_SECONDS / JOB_IDLE_CPU / JOB_LIMIT shortened to seconds. The idle command
# prints a line a second and runs `sleep`: no CPU, but output (so output must not count as progress). Its processes are looked for by a word in their command line.
start_with() {     # $1 run id, $2 worktree, $3 the command (bash words), $4 the extra job lines
  write_job "$1" "$2" "$3"; printf '%s\n' "$4" >> "$W/job-$1.sh"
  start_run "$1" "$REMOTE_DIR/runner.sh" > "$W/start-$1.out" 2>&1
  track "$(sed -n 's/^RC-STARTED //p' "$W/start-$1.out")"
}
val() { cat "$1" 2>/dev/null; }
# The first process whose command line holds $1 AND that is this test's own: it names $ROOT_TMP, descends from the test, or has an ancestor that names $ROOT_TMP (a runner's
# command line holds its run folder). $2 = `orphans`: also a process that went to launchd (its runner is gone: a leftover of a run of this test, for `unmarked`), never for `track`,
# which signals what it finds. The markers carry $TAG, so a process of another copy of the test never matches by name either.
marked() {
  ps -axo pid=,ppid=,command= 2>/dev/null | awk -v pat="$1" -v me="$$" -v root="$ROOT_TMP" -v orph="$2" '
    { pid[NR] = $1; pp[NR] = $2; c = $0; sub(/^ *[0-9]+ +[0-9]+ +/, "", c); cmd[NR] = c; at[$1] = NR; n = NR }
    END {
      for (i = 1; i <= n; i++) {
        if (!index(cmd[i], pat) || pid[i] == me || cmd[i] ~ /^(\/usr\/bin\/)?awk /) continue
        ok = index(cmd[i], root) > 0
        x = pp[i]; k = 0
        while (!ok && x > 1 && k++ < 64) {
          if (x == me) ok = 1
          else if ((x in at) && index(cmd[at[x]], root)) ok = 1
          if (!(x in at)) break
          x = pp[at[x]]
        }
        if (!ok && orph != "" && pp[i] == 1) ok = 1
        if (ok) { print pid[i]; exit }
      }
    }'
}
# the processes of a command's group are gone: the runner ends the group (TERM, then KILL after 5 s) and writes the exit file when the leader has gone, so a straggler of the group
# may still be on its way out when the exit file appears (under load): wait, bounded, on the event (nothing with the marker left)
unmarked() { local i=0; while [ -n "$(marked "$1" orphans)" ] && [ $i -lt 150 ]; do sleep 0.2; i=$((i + 1)); done; [ -z "$(marked "$1" orphans)" ]; }
RH=20261213-160000-aaa1; RDH="$W/root/run/$RH"
start_with "$RH" h1 "bash -c 'while :; do echo beat; sleep 1; done # hungmark-aaa1-$TAG'" "$(printf 'JOB_IDLE_SECONDS=6\nJOB_IDLE_CPU=1')"
wait_for "$RDH/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDH/child")"
wait_for "$RDH/exit" '^[0-9]+$' 300
check "hung: the run ends with exit 124 (not 3, not the command's)" has "$RDH/exit" '^124$'
check "hung: the reason is in infra: 'hung: no CPU for N s (tree: ...)' with a process of the group named" has "$RDH/infra" '^hung: no CPU for [0-9]+ s \(tree: .+ [0-9]+ [0-9.]+ s'
check "hung: a hung file, and no stop was involved" [ -f "$RDH/hung" -a ! -f "$RDH/stop" ]
check "hung: its output kept coming (the log has beats): output is not progress" has "$RDH/log" '^beat$'
check "hung: the log says why" has "$RDH/log" '^remote: stopped: hung: no CPU for '
hung_gone() { unmarked hungmark-aaa1-$TAG && [ ! -d "$W/root/lock/h1" ]; }
check "hung: the whole process group was ended (nothing with the command's word is left) and the lock is freed" hung_gone
PL="$(env ACTION=poll ROOT="$W/root" RUN_ID="$RH" OFFSET=0 bash "$REMOTE_DIR/agent.sh" | grep '^RC|' | tail -1 | awk -F'|' '{print $3 "|" $7}')"
check "hung: the poll line carries exit 124 and the reason (what the follower reads)" bash -c "case '$PL' in '124|hung: no CPU for '*) exit 0 ;; *) exit 1 ;; esac"

RL=20261213-160001-aaa2; RDL="$W/root/run/$RL"
start_with "$RL" l1 "bash -c 'while :; do echo x; sleep 1; done # limitmark-aaa2-$TAG'" "$(printf 'JOB_LIMIT=5\nJOB_IDLE_SECONDS=0')"
wait_for "$RDL/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDL/child")"
wait_for "$RDL/exit" '^[0-9]+$' 300
check "limit: the runner ends the command itself at JOB_LIMIT: exit 124" [ "$(val "$RDL/exit")" = 124 ]
check "limit: the reason is 'time limit 5 s', a limit file, no stop file" [ "$(val "$RDL/infra")" = 'time limit 5 s' -a -f "$RDL/limit" -a ! -f "$RDL/stop" ]
check "limit: its process group is gone" unmarked limitmark-aaa2-$TAG

# an active command is left alone: it spins (a count of turns, no time: it stops at once when the go file appears, and at 5,000,000 turns whatever happens) while the
# test watches a whole window (4 s) and two ticks (2 s each) go by with no hung file and no exit; only then the test makes the go file and the command ends
RB2=20261213-160002-aaa3; RDB="$W/root/run/$RB2"; GOB="$W/busy-go"
start_with "$RB2" b1 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 5000000 ]; do i=\$((i + 1)); done; echo spun' x '$GOB'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1')"
wait_for "$RDB/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDB/child")"
# the command is the leader of a process group of its own (set -m): the hang rule and every stop end that group, never the runner's
own_group() { local c rp; c="$(cpid "$RDB/child")"; rp="$(cut -d' ' -f1 "$RDB/pid")"; [ "$(ps -o pgid= -p "$c" | tr -d ' ')" = "$c" ] && [ "$(ps -o pgid= -p "$rp" | tr -d ' ')" != "$c" ]; }
check "group: the command leads a process group of its own, apart from the runner's" own_group
w=0; while [ $w -lt 8 ] && [ ! -f "$RDB/exit" ] && [ ! -f "$RDB/hung" ]; do sleep 1; w=$((w + 1)); done
check "busy: a window and two ticks with the spin in the group: no hung file, the run still going" [ ! -f "$RDB/hung" -a ! -f "$RDB/exit" ]
: > "$GOB"
wait_for "$RDB/exit" '^[0-9]+$' 300
check "busy: a command that uses CPU inside the window is not touched (exit 0, its output, no hung file)" [ "$(val "$RDB/exit")" = 0 -a ! -f "$RDB/hung" ]
check "busy: its output arrived" has "$RDB/log" '^spun$'

# the hang rule counts the descendants of the command's leader that left its process group too: the command only waits, its child (a group of its own: `set -m`)
# spins. Counted by the group alone, the run would be hung.
RB3=20261213-160005-aaa6; RDC="$W/root/run/$RB3"; GOC="$W/busy-go-child"
cat > "$W/spinchild.sh" <<'EOS'
#!/bin/bash
set -m
bash -c 'i=0; while [ ! -f "$1" ] && [ $i -lt 5000000 ]; do i=$((i + 1)); done; echo spun-child' x "$1" &
wait
EOS
start_with "$RB3" b3 "bash $W/spinchild.sh $GOC" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1')"
wait_for "$RDC/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDC/child")"
w=0; while [ $w -lt 8 ] && [ ! -f "$RDC/exit" ] && [ ! -f "$RDC/hung" ]; do sleep 1; w=$((w + 1)); done
check "busy child outside the group: a window and two ticks, no hung file, the run still going" [ ! -f "$RDC/hung" -a ! -f "$RDC/exit" ]
: > "$GOC"
wait_for "$RDC/exit" '^[0-9]+$' 300
rb3_ok() { [ "$(val "$RDC/exit")" = 0 ] && has "$RDC/log" '^spun-child$'; }
check "busy child outside the group: exit 0 and its output" rb3_ok

# a stop by hand (WHY=hand) is exit 130 with its own reason; a stop of any other kind stays exit 3, infrastructure
RS=20261213-160003-aaa4; RDS="$W/root/run/$RS"
start_with "$RS" s1 "bash -c 'sleep 120 # handmark-aaa4-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS" WHY=hand bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS.out" 2>&1
wait_for "$RDS/exit" '^[0-9]+$' 100
check "stop by hand: exit 130" [ "$(val "$RDS/exit")" = 130 ]
check "stop by hand: the reason 'stopped by hand: -Stop' and the stop file says hand" [ "$(val "$RDS/infra")" = 'stopped by hand: -Stop' -a "$(val "$RDS/stop")" = hand ]
check "stop by hand: its process group is gone" unmarked handmark-aaa4-$TAG
RS2=20261213-160004-aaa5; RDS2="$W/root/run/$RS2"
start_with "$RS2" s2 "bash -c 'sleep 120 # plainmark-aaa5-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS2/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS2/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS2" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS2.out" 2>&1
wait_for "$RDS2/exit" '^[0-9]+$' 100
check "stop (any other kind): exit 3 and 'stopped by -Stop' as before (the follower's own limit stop, an internal stop)" [ "$(val "$RDS2/exit")" = 3 -a "$(val "$RDS2/infra")" = 'stopped by -Stop' ]

# ---- 11. Q7 round 0: a runner that dies takes its command with it (H3), a run whose runner is gone is closed (M6), a full disk still ends the run (M5) ----
# H3: kill -9 of the runner (no trap runs): its command, in a process group of its own, must not go on with no limit and no watchdog
RK=20261214-170000-aaa1; RDK="$W/root/run/$RK"
start_with "$RK" k1 "bash -c 'sleep 120 # killmark-aaa1-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDK/child" '^[0-9]+( |$)' 150
KC="$(cpid "$RDK/child")"; KR="$(cut -d' ' -f1 "$RDK/pid")"; track "$KC" "$KR"
check "runner killed: the child file is '<pid> <start>' (the start is what lets anyone end the command later without hitting a stranger)" has "$RDK/child" '^[0-9]+ [A-Z][a-z][a-z] '
kill -9 "$KR"
wait_gone "$KC" 30
check "runner killed (kill -9): the command is gone within 6 s (it was left running for ever)" gone_pid "$KC"
wait_for "$RDK/exit" '^[0-9]+$' 50
check "runner killed: the run ends: exit 3, the reason 'runner died', state done, no child file" [ "$(val "$RDK/exit")" = 3 -a -n "$(grep -E '^runner died' "$RDK/infra")" -a "$(val "$RDK/state")" = done -a ! -f "$RDK/child" ]
check "runner killed: the log says the command was ended, and the worktree lock of the dead runner is freed" bash -c "grep -q 'the runner died; its command (pid $KC) was ended' '$RDK/log' && [ ! -d '$W/root/lock/k1' ]"
# the same with a stop by hand written first (agent stop kills a runner that does not answer): the run ends as that stop does, exit 130
RK2=20261214-170002-aaa3; RDK2="$W/root/run/$RK2"
start_with "$RK2" k2 "bash -c 'sleep 120 # killmark-aaa3-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDK2/child" '^[0-9]+( |$)' 150
KC2="$(cpid "$RDK2/child")"; KR2="$(cut -d' ' -f1 "$RDK2/pid")"; track "$KC2" "$KR2"
echo hand > "$RDK2/stop"; kill -9 "$KR2"
wait_for "$RDK2/exit" '^[0-9]+$' 80
check "runner killed after a stop by hand: exit 130 and the command is gone" bash -c "[ \"\$(cat '$RDK2/exit')\" = 130 ] && ! kill -0 $KC2 2>/dev/null"

# M6: prepare closes the run of a runner that is gone (no exit, a dead pid, a heartbeat older than twice the poll limit), and ends its command if it still lives
DEADPID=61000; while kill -0 "$DEADPID" 2>/dev/null; do DEADPID=$((DEADPID + 1)); done
mkrun() {     # $1 run id, $2 pid file text, $3 heartbeat age in seconds, $4 child file text ('' = none); makes the folder $W/root/run/$1 with a job file
  local d="$W/root/run/$1"; mkdir -p "$d"
  write_job "$1" "m6-$1" true; cp "$W/job-$1.sh" "$d/job.sh"
  printf %s "$2" > "$d/pid"; : > "$d/log"; echo 1 > "$d/heartbeat"
  touch -t "$(date -v-"$3"S +%Y%m%d%H%M.%S)" "$d/heartbeat"
  [ -n "$4" ] && printf %s "$4" > "$d/child"
  return 0
}
sleep 300 & ORPH=$!; track "$ORPH"
RM1=20261214-170010-aaa4; RM2=20261214-170011-aaa5; RM3=20261214-170012-aaa6
mkrun "$RM1" "$DEADPID 123" 2000 "$ORPH $(pstart_of "$ORPH")"
sleep 300 & ORPH2=$!; track "$ORPH2"
mkrun "$RM2" "$DEADPID 123" 100 "$ORPH2 $(pstart_of "$ORPH2")"
sleep 300 & ORPH3=$!; track "$ORPH3"
# a runner that lives: a process whose command line names its run folder, with its start recorded
bash -c 'trap "kill \$k 2>/dev/null; exit 0" TERM INT HUP; sleep 300 & k=$!; echo "$k" > "$1"; wait "$k"' "$W/root/run/$RM3/bin/runner.sh" "$W/liver.kid" & LIVER=$!; track "$LIVER"
wait_for "$W/liver.kid" '^[0-9]+$' 100; track "$(cat "$W/liver.kid" 2>/dev/null)"
mkrun "$RM3" "$LIVER $(pstart_of "$LIVER")" 2000 "$ORPH3 $(pstart_of "$ORPH3")"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare6.out" 2>&1
check "prepare (M6): a run with a dead runner and an old heartbeat is closed: exit 3, 'runner gone ...', the log says so" bash -c "[ \"\$(cat '$W/root/run/$RM1/exit')\" = 3 ] && grep -q '^runner gone (machine restarted or runner killed)' '$W/root/run/$RM1/infra' && grep -q 'runner is gone' '$W/root/run/$RM1/log'"
wait_gone "$ORPH" 30
check "prepare (M6): its command, still running, was ended (the child file named its pid and start)" gone_pid "$ORPH"
check "prepare (M6): a run with a young heartbeat is left alone, command and all" bash -c "[ ! -f '$W/root/run/$RM2/exit' ] && kill -0 $ORPH2"
check "prepare (M6): a run whose runner lives is left alone whatever its heartbeat says" bash -c "[ ! -f '$W/root/run/$RM3/exit' ] && kill -0 $ORPH3 && kill -0 $LIVER"
# -Stop of a run whose runner is gone ends its command too (it used to leave it)
sleep 300 & ORPH4=$!; track "$ORPH4"
RM4=20261214-170013-aaa7; mkrun "$RM4" "$DEADPID 123" 10 "$ORPH4 $(pstart_of "$ORPH4")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RM4" bash "$REMOTE_DIR/agent.sh" > "$W/stop6.out" 2>&1
wait_gone "$ORPH4" 30
check "stop (H3): a run whose runner is gone: the stop ends its command and closes the run (exit 3)" bash -c "kill -0 $ORPH4 2>/dev/null; [ \$? -ne 0 ] && [ \"\$(cat '$W/root/run/$RM4/exit')\" = 3 ]"
# a child file whose start does not match (a pid that now belongs to a stranger) ends nothing
sleep 300 & STRANGER=$!; track "$STRANGER"
RM5=20261214-170014-aaa8; mkrun "$RM5" "$DEADPID 123" 2000 "$STRANGER Mon Jan  1 00:00:00 2001"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare6b.out" 2>&1
check "prepare (M6): a child file whose start is not the process's start (a stranger with a reused pid) ends nothing: the run is closed, the process lives" bash -c "[ \"\$(cat '$W/root/run/$RM5/exit')\" = 3 ] && kill -0 $STRANGER"

# M5: the run folder cannot be written (test hook: every write of the runner fails until it clears the log): the exit file still appears and the reason says so
RF=20261214-170020-aaa9; RDF="$W/root/run/$RF"
printf 'now' > "$W/root/busy"
start_with "$RF" f1 "bash -c 'sleep 5'" "$(printf 'JOB_TEST_DISK_FULL=1')"
wait_for "$RDF/exit" '^[0-9]+$' 150
rm -f "$W/root/busy"
check "disk full (M5): the run still ends with its exit file (3)" [ "$(val "$RDF/exit")" = 3 ]
check "disk full (M5): the reason is 'disk full on <root>: ...' (the log was cleared to make room), the hook is lifted" bash -c "grep -q '^disk full on $W/root: preempted' '$RDF/infra' && [ ! -f '$RDF/testfull' ]"
RF2=20261214-170021-aaa0; RDF2="$W/root/run/$RF2"
start_with "$RF2" f2 "bash -c 'echo hello'" "$(printf 'JOB_TEST_DISK_FULL=1')"
wait_for "$RDF2/exit" '^[0-9]+$' 150
check "disk full (M5): a command that ran and ended keeps its own exit code (0) and the exit file is written although state and usage writes failed" [ "$(val "$RDF2/exit")" = 0 ]

# Q7F1: a runner killed (kill -9) or stopped in the middle of the sync's `git fetch` ends that git call too: it used to leave it writing into a worktree whose lock was freed.
# The fetch is slowed by a fake upload-pack (a script that sleeps); its process and the fake's are looked for by the fake's own file name.
mkslow() {     # $1 worktree, $2 the fake's name: a worktree whose origin is the test's repo.git and whose fetch waits on the fake for 30 s
  mkdir -p "$W/fakebin" "$W/root/wt/$1"; printf '#!/bin/bash\nsleep 30\n' > "$W/fakebin/$2"; chmod +x "$W/fakebin/$2"
  git init -q "$W/root/wt/$1"; git -C "$W/root/wt/$1" remote add origin "$W/root/repo.git"; git -C "$W/root/wt/$1" config remote.origin.uploadpack "$W/fakebin/$2"
}
wait_slow() {     # $1 run folder, $2 the fake's name: the sync file is written and the fake runs; sets SYP (git's pid) and SLP (the fake's)
  wait_for "$1/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
  local i=0; while [ -z "$(pgrep -f "$W/fakebin/$2")" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  SYP="$(cpid "$1/sync")"; SLP="$(pgrep -f "$W/fakebin/$2" | head -1)"; track "$SYP" "$SLP" "$(cut -d' ' -f1 "$1/pid")"
}
mkslow sy1 slowpack1
RY=20261214-170030-aaaa; RDY="$W/root/run/$RY"
start_with "$RY" sy1 "bash -c 'sleep 60 # neverrun-aaaa'" "JOB_IDLE_SECONDS=0"
wait_slow "$RDY" slowpack1
check "sync (Q7F1): while git fetch runs the run says so: state syncing, a sync file '<pid> <start>' and the fake upload-pack running" bash -c "[ \"\$(cat '$RDY/state')\" = syncing ] && [ -n '$SYP' ] && [ -n '$SLP' ] && kill -0 $SYP"
check "sync (Q7F1): git fetch leads a process group of its own, apart from the runner's" bash -c "[ \"\$(ps -o pgid= -p $SYP | tr -d ' ')\" = $SYP ] && [ \"\$(ps -o pgid= -p $(cut -d' ' -f1 "$RDY/pid") | tr -d ' ')\" != $SYP ]"
kill -9 "$(cut -d' ' -f1 "$RDY/pid")"
wait_for "$RDY/exit" '^[0-9]+$' 100
wait_gone "$SYP" 30; wait_gone "$SLP" 30
check "sync killed (Q7F1): the run ends exit 3 and git fetch and its upload-pack are gone when the exit file is there (they were left running)" bash -c "[ -n '$SYP' ] && [ -n '$SLP' ] && [ \"\$(cat '$RDY/exit')\" = 3 ] && ! kill -0 $SYP 2>/dev/null && ! kill -0 $SLP 2>/dev/null"
check "sync killed (Q7F1): the reason says the git sync was ended, the worktree lock is freed, no sync file is left" bash -c "grep -q 'its git sync was ended' '$RDY/infra' && [ ! -d '$W/root/lock/sy1' ] && [ ! -f '$RDY/sync' ] && [ ! -f '$RDY/child' ]"
mkslow sy2 slowpack2
RY2=20261214-170031-aaab; RDY2="$W/root/run/$RY2"
start_with "$RY2" sy2 "bash -c 'sleep 60 # neverrun-aaab'" "JOB_IDLE_SECONDS=0"
wait_slow "$RDY2" slowpack2
env ACTION=stop ROOT="$W/root" RUN_ID="$RY2" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RY2.out" 2>&1
wait_for "$RDY2/exit" '^[0-9]+$' 100
wait_gone "$SYP" 30; wait_gone "$SLP" 30
check "sync stopped (Q7F1): a -Stop in the middle of the fetch ends git fetch and its upload-pack too, exit 3, the lock is freed" bash -c "[ -n '$SYP' ] && [ -n '$SLP' ] && [ \"\$(cat '$RDY2/exit')\" = 3 ] && ! kill -0 $SYP 2>/dev/null && ! kill -0 $SLP 2>/dev/null && [ ! -d '$W/root/lock/sy2' ] && [ ! -f '$RDY2/sync' ]"

# ---- 12. QH: the hang guard and the L1 audit's findings on the macOS runner ----
# 12a. a `ps` that fails (or returns no row of the command's group) is not "nothing used any CPU": the sample gives no figure, so no verdict (as the Windows watch does for a process
# list it cannot read). The hook JOB_TEST_SAMPLE_PS_FAIL makes the watchdog's sample (its one `ps` call) fail; the command is idle, so the old code would have ended it as hung
# after the 4 s window. (The job's `Env` no longer reaches the runner, so a stub `ps` in the job's PATH is no way to fail the runner's own `ps`.)
QA=20261214-180000-ddd1; RDQA="$W/root/run/$QA"
start_with "$QA" qa1 "bash -c 'sleep 14; echo done-failps # failpsmark-ddd1-$TAG'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1\nJOB_TEST_SAMPLE_PS_FAIL=1')"
wait_for "$RDQA/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDQA/child")"
wait_for "$RDQA/exit" '^[0-9]+$' 300
check "ps failure: an idle command whose process list cannot be read is not ended as hung (no hung file)" [ ! -f "$RDQA/hung" ]
check "ps failure: it ran to its own end (exit 0, its output)" bash -c "[ \"\$(cat '$RDQA/exit')\" = 0 ] && grep -q '^done-failps\$' '$RDQA/log'"

# 12b. `syncing` (a git fetch or checkout that hangs) has no bound in the runner: the poller (`mq remote`) stops a run that stays in it for over 600 s. A stop must end a runner that
# sits in `syncing`: exit 3 as infrastructure, its lock and slot freed, the command never started. The hook makes the runner's sync a `sleep` of 60 s (a sync call: its own `sync`
# file and group).
QS=20261214-180001-ddd2; RDQS="$W/root/run/$QS"
start_with "$QS" qs1 "bash -c 'echo ran > $W/sync-ran'" "JOB_TEST_DELAY_IN_SYNC_MS=60000"
wait_for "$RDQS/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
SLQ="$(cpid "$RDQS/sync")"; track "$SLQ" "$(cut -d' ' -f1 "$RDQS/pid")"
check "sync bound: the run sits in syncing (the hook's sleep is its sync call)" bash -c "[ \"\$(cat '$RDQS/state')\" = syncing ] && [ -n '$SLQ' ] && kill -0 $SLQ"
env ACTION=stop ROOT="$W/root" RUN_ID="$QS" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$QS.out" 2>&1
wait_for "$RDQS/exit" '^[0-9]+$' 100
check "sync bound: a stop ends a run that hangs in syncing: exit 3, no command ran, the hook's sleep is gone" bash -c "[ \"\$(cat '$RDQS/exit')\" = 3 ] && [ ! -e '$W/sync-ran' ] && ! kill -0 $SLQ 2>/dev/null"
check "sync bound: its reason is infrastructure ('stopped by -Stop ...'), and its worktree lock is freed" bash -c "grep -q '^stopped by -Stop' '$RDQS/infra' && [ ! -d '$W/root/lock/qs1' ]"

# 12c. (L7) a stop (TERM to the runner) ends the command, reaps it and writes the usage's final line, as a command that ended by itself: a stopped run reports what it used.
QL=20261214-180002-ddd3; RDQL="$W/root/run/$QL"
start_with "$QL" ql1 "bash -c 'sleep 120 # l7mark-ddd3'" "JOB_IDLE_SECONDS=0"
wait_for "$RDQL/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDQL/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$QL" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$QL.out" 2>&1
wait_for "$RDQL/exit" '^[0-9]+$' 100
check "stop (L7): the run ended as a stop (exit 3, 'stopped by -Stop')" [ "$(val "$RDQL/exit")" = 3 -a "$(val "$RDQL/infra")" = 'stopped by -Stop' ]
check "stop (L7): the final usage line is there (final=1, cpu_sec, avg_cores), written after the command was ended" has "$RDQL/usage" '^v=1 final=1 run_sec=[0-9]+ mem_mb=[0-9]+ mem_max60_mb=[0-9]+ peak_mb=[0-9]+ cores30=[0-9.]+ peak_cores=[0-9.]+ cpu_sec=[0-9.]+ avg_cores=[0-9.]+$'
check "stop (L7): no child, lock or temp file is left in the run folder" lacks <(ls "$RDQL") '^(child|ulock|usage\.tmp|times\.[01])$'

# 12d. (L6) the command's seconds are two readings around the command itself: the hook's 5 s delay before the fork is not its time (bash's $SECONDS counted it)
QR=20261214-180003-ddd4; RDQR="$W/root/run/$QR"
start_with "$QR" qr1 "bash -c 'echo quick-qr'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_DELAY_BEFORE_RUN_MS=5000')"
wait_for "$RDQR/exit" '^[0-9]+$' 300
run_sec_small() { local n; n="$(ufig "$RDQR/usage" run_sec)"; [ -n "$n" ] && [ "$n" -lt 4 ] && grep -qE '^remote: command took [0-3] s, exit 0$' "$RDQR/log"; }
check "run seconds (L6): the 5 s delay before the fork is not the command's time (run_sec and 'command took' are under 4)" run_sec_small

# 12e. (L3) <run>/peak is the usage's peak_mb (the sampler's figure), and the tick makes no second `ps` call for it (a stub `ps` counts every call and logs the ones that ask for a group)
mkdir -p "$W/stubps3"
cat > "$W/stubps3/ps" <<EOS
#!/bin/bash
echo "\$*" >> "$W/ps3.all"
case "\$*" in *"rss= -g"*) echo "\$*" >> "$W/ps3.group" ;; esac
exec /bin/ps "\$@"
EOS
chmod +x "$W/stubps3/ps"
QP=20261214-180004-ddd5; RDQP="$W/root/run/$QP"; GOP="$W/go-qp"
START_PATH="$W/stubps3"      # the stub is in front of PATH for this runner (and the command): the runner's own `ps` calls are the ones counted
start_with "$QP" qp1 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$GOP'" "JOB_IDLE_SECONDS=0"
START_PATH=
wait_for "$RDQP/peak" '^[0-9]+$' 300
: > "$GOP"
wait_for "$RDQP/exit" '^[0-9]+$' 300
peak_is_usage() { local pk; pk="$(ufig "$RDQP/usage" peak_mb)"; [ -n "$pk" ] && [ "$pk" -ge 1 ] && [ "$pk" = "$(cat "$RDQP/peak")" ]; }
check "peak (L3): <run>/peak is the usage's peak_mb (1 MB or more)" peak_is_usage
check "peak (L3): the stub ps saw the sampler's calls and none that asks for the group's rss (-g): one ps per tick" bash -c "[ -s '$W/ps3.all' ] && [ ! -e '$W/ps3.group' ]"

# 12f. (M4) the final line against the last tick: the first tick stalls (test hook, 9 s) while it holds the usage lock, and the command ends meanwhile (it waits for that lock to
# appear). The final line waits for the tick (it used to give up after 5 s and be overwritten when the tick woke); the tick that wakes late writes nothing over it.
QM=20261214-180005-ddd6; RDQM="$W/root/run/$QM"
start_with "$QM" qm1 "bash -c 'i=0; while [ ! -d \"\$1/ulock\" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done' x '$RDQM'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_DELAY_IN_TICK_MS=9000')"
wait_for "$RDQM/exit" '^[0-9]+$' 600
wait_for "$RDQM/tickdone" '.' 300      # the stalled tick (a final line that did not wait for it is overwritten by it) has finished: the hook says so
check "final line vs the last tick (M4): the run ended with exit 0 and the usage's last word is the final line (final=1), nothing left over" bash -c "[ \"\$(cat '$RDQM/exit')\" = 0 ] && grep -q '^v=1 final=1 ' '$RDQM/usage' && [ ! -e '$RDQM/ulock' ] && [ ! -e '$RDQM/usage.tmp' ]"

# 12f2. (Q8t 3) a command that ended on its own keeps its code: the first heartbeat round stalls in its tick (3 s, test hook) after it saw the child; the command ends meanwhile (exit 0) and the busy flag is
# set meanwhile, so the round that wakes writes `preempted` AFTER the wait. The run is exit 0 with no infra, not 3 (a retry on another machine of a job that had passed).
QB=20261214-180099-ddd9; RDQB="$W/root/run/$QB"
start_with "$QB" qb1 "bash -c 'i=0; while [ ! -d \"\$1/ulock\" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done' x '$RDQB'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_DELAY_IN_TICK_MS=3000')"
w=0; while [ ! -d "$RDQB/ulock" ] && [ "$w" -lt 300 ]; do sleep 0.1; w=$((w + 1)); done      # the stalled tick holds the lock: the round is asleep in it
printf 'now' > "$W/root/busy"
wait_for "$RDQB/exit" '^[0-9]+$' 600
rm -f "$W/root/busy"
wait_for "$RDQB/tickdone" '.' 300
check "a command that ended on its own (Q8t 3): the busy flag set while the first round stalls does not turn exit 0 into 3 (exit 0, no infra)" bash -c "[ \"\$(cat '$RDQB/exit')\" = 0 ] && [ ! -s '$RDQB/infra' ]"

# 12g. peak_cores counts only from a full 10 s window: every usage line of a run younger than 10 s has peak_cores 0.00 although the command burns CPU, and an older one has it above 0
QW=20261214-180006-ddd7; RDQW="$W/root/run/$QW"; GOW="$W/go-qw"
start_with "$QW" qw1 "perl -e '\$e = time + 150; 1 while !-e \$ARGV[0] && time < \$e;' '$GOW'" "JOB_IDLE_SECONDS=0"
wait_for "$RDQW/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDQW/child")"
pkseen=; w=0
while [ "$w" -lt 600 ]; do
  u="$(cat "$RDQW/usage" 2>/dev/null)"
  if [ -n "$u" ] && [ "$u" != "$pkseen" ]; then pkseen="$u"; echo "$u" >> "$W/qw.lines"; fi
  rs="$(ufig "$RDQW/usage" run_sec)"; [ "${rs:-0}" -ge 12 ] && break
  sleep 0.2; w=$((w + 1))
done
: > "$GOW"
wait_for "$RDQW/exit" '^[0-9]+$' 300
qw_early_zero() { awk '{ for (i = 1; i <= NF; i++) { split($i, a, "="); v[a[1]] = a[2] } if (v["run_sec"] < 10 && v["peak_cores"] + 0 > 0) bad = 1 } END { exit bad }' "$W/qw.lines"; }
qw_early_busy() { awk '{ for (i = 1; i <= NF; i++) { split($i, a, "="); v[a[1]] = a[2] } if (v["run_sec"] < 10 && v["cpu_sec"] + 0 > 0) ok = 1 } END { exit !ok }' "$W/qw.lines"; }
qw_late_up() { awk '{ for (i = 1; i <= NF; i++) { split($i, a, "="); v[a[1]] = a[2] } if (v["run_sec"] >= 12) { seen = 1; if (v["peak_cores"] + 0 > 0) up = 1 } } END { exit !(seen && up) }' "$W/qw.lines"; }
check "peak_cores: a run younger than 10 s shows 0.00 in every line (a window of 2 s is a burst, not the 10 s average)" qw_early_zero
check "peak_cores: and that run did use CPU in those lines (the check is not empty)" qw_early_busy
check "peak_cores: a line from a run of 12 s or more has it above 0 (the full window counts)" qw_late_up

# 12h. a process that holds the leader's pid under another start is not the command's: the sample does not adopt it, and nothing ends it. The `child` file of a running command is
# rewritten to name a stranger (an idle `sleep`) with a start that is not its own, as a leader pid that was given away; the hang rule is on (4 s). The old walk adopted the
# stranger by its pid, saw it idle and ended it as hung. The wait is on the runner's own clock: its heartbeat (one tick per 2 s) advances by 10 s, or `hung` appears.
QX=20261214-180007-ddd8; RDQX="$W/root/run/$QX"; GOX="$W/go-qx"
start_with "$QX" qx1 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 600 ]; do sleep 0.2; i=\$((i + 1)); done; echo ended-qx' x '$GOX'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1')"
wait_for "$RDQX/child" '^[0-9]+ [A-Z][a-z][a-z] ' 150
QXC="$(cpid "$RDQX/child")"; track "$QXC"
sleep 300 & STX=$!; track "$STX"
printf '%s Mon Jan  1 00:00:00 2001' "$STX" > "$RDQX/child.tmp" && mv -f "$RDQX/child.tmp" "$RDQX/child"
hb0="$(date +%s)"; i=0
while :; do
  hbn="$(cat "$RDQX/heartbeat" 2>/dev/null)"; case "$hbn" in ''|*[!0-9]*) hbn=0 ;; esac
  [ "$hbn" -ge $((hb0 + 10)) ] || [ -f "$RDQX/hung" ] || [ $i -ge 400 ] && break
  sleep 0.2; i=$((i + 1))
done
check "leader pid reuse: the stranger that holds the leader's pid under another start is not adopted: no hung file, and it lives" bash -c "[ ! -f '$RDQX/hung' ] && kill -0 $STX"
: > "$GOX"
wait_for "$RDQX/exit" '^[0-9]+$' 300
check "leader pid reuse: the real command ran on and ended by itself (exit 0, its output)" bash -c "[ \"\$(cat '$RDQX/exit')\" = 0 ] && grep -q '^ended-qx\$' '$RDQX/log'"
kill "$STX" 2>/dev/null
# the runner's tree kill (its own functions, taken from runner.sh): it ends the process it is told the start of, with its tree, and a stranger that holds the pid (another start)
# with its tree is left alone; the old kill went by the pid alone
eval "$(sed -n '/^lps() /p;/^pstart() /p;/^tree_pids() /p;/^tree_procs()/,/^}/p;/^signal_procs()/,/^}/p;/^procs_alive()/,/^}/p;/^killtree()/,/^}/p' "$REMOTE_DIR/runner.sh")"
bash -c 'sleep 300 & echo $! > "$1"; wait' x "$W/qk-kid.pid" & QKL=$!; track "$QKL"
wait_for "$W/qk-kid.pid" '^[0-9]+$' 100; QKK="$(cat "$W/qk-kid.pid")"; track "$QKK"
killtree "$QKL" "Mon Jan  1 00:00:00 2001"
check "tree kill (pid reuse): a process with another start than the one named, and its child, are left alone" bash -c "kill -0 $QKL && kill -0 $QKK"
killtree "$QKL" "$(pstart_of "$QKL")"
wait_gone "$QKL" 30; wait_gone "$QKK" 30
check "tree kill: with its own start the process and its child are ended" bash -c "! kill -0 $QKL 2>/dev/null && ! kill -0 $QKK 2>/dev/null"

# 12i. `prepare` and `stop` end the git sync of a run whose runner is gone, from its `sync` file (`<pid> <start>`, as `child`): the call and its child, never a stranger that has the pid
SYNCA="$W/qsy-a.pid"
sleep 300 & QY1=$!; track "$QY1"
bash -c 'sleep 300 & echo $! > "$1"; wait' x "$SYNCA" & QY2=$!; track "$QY2"
wait_for "$SYNCA" '^[0-9]+$' 100; QY2K="$(cat "$SYNCA")"; track "$QY2K"
sleep 300 & QY3=$!; track "$QY3"
sleep 300 & QY4=$!; track "$QY4"
RQ1=20261214-180010-eee1; RQ2=20261214-180011-eee2; RQ3=20261214-180012-eee3; RQ4=20261214-180013-eee4
mkrun "$RQ1" "$DEADPID 123" 2000 ""; printf '%s %s' "$QY1" "$(pstart_of "$QY1")" > "$W/root/run/$RQ1/sync"
mkrun "$RQ2" "$DEADPID 123" 2000 ""; printf '%s %s' "$QY2" "$(pstart_of "$QY2")" > "$W/root/run/$RQ2/sync"
mkrun "$RQ3" "$DEADPID 123" 2000 ""; printf '%s Mon Jan  1 00:00:00 2001' "$QY3" > "$W/root/run/$RQ3/sync"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare12.out" 2>&1
wait_gone "$QY1" 30; wait_gone "$QY2" 30; wait_gone "$QY2K" 30
check "prepare (sync): a dead runner's git call is ended, the run is closed (exit 3), the log says so, the sync file is gone" bash -c "! kill -0 $QY1 2>/dev/null && [ \"\$(cat '$W/root/run/$RQ1/exit')\" = 3 ] && grep -q 'its git sync (pid $QY1) was ended' '$W/root/run/$RQ1/log' && [ ! -e '$W/root/run/$RQ1/sync' ]"
check "prepare (sync): the git call's own child is ended with it" bash -c "! kill -0 $QY2 2>/dev/null && ! kill -0 $QY2K 2>/dev/null"
check "prepare (sync): a sync file whose start is not the process's (a stranger with a reused pid) ends nothing: the run is closed, the process lives" bash -c "[ \"\$(cat '$W/root/run/$RQ3/exit')\" = 3 ] && kill -0 $QY3"
mkrun "$RQ4" "$DEADPID 123" 10 ""; printf '%s %s' "$QY4" "$(pstart_of "$QY4")" > "$W/root/run/$RQ4/sync"
env ACTION=stop ROOT="$W/root" RUN_ID="$RQ4" bash "$REMOTE_DIR/agent.sh" > "$W/stop12.out" 2>&1
wait_gone "$QY4" 30
check "stop (sync): a run whose runner is gone: the stop ends its git call and closes the run (exit 3)" bash -c "! kill -0 $QY4 2>/dev/null && [ \"\$(cat '$W/root/run/$RQ4/exit')\" = 3 ] && [ ! -e '$W/root/run/$RQ4/sync' ]"
kill "$QY3" 2>/dev/null

# ---- 13. QH-M: the macOS runner's audit (the job's Env, a bound on the blind watchdog, the sync fork, stop times, an empty start) ----
wait_dir() { local i=0; while [ ! -d "$1" ] && [ $i -lt "${2:-150}" ]; do sleep 0.2; i=$((i + 1)); done; [ -d "$1" ]; }
# 13a. (H1) the job's `Env` reaches the command ONLY: JOB_ENV lines are applied by `env` to the command. With the old `export` lines a TZ or LC_* of the job changed the text of
# `ps -o lstart` for the runner: the second run found the first one's worktree lock owner "gone" and took the lock (the probe counted no runner). A root of its own, so that the probe's
# runner count is exact. TZ is a zone far from any local one (+14 h).
H="$ROOT_TMP/h1"; mkdir -p "$H/root/run" "$H/src"
git init -q "$H/src" && git -C "$H/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
  && git init -q --bare "$H/root/repo.git" && git -C "$H/src" push -q "$H/root/repo.git" HEAD:refs/heads/wip/t
CUR_ROOT="$H/root"
R13A=20261215-100000-bbb1; RD13A="$H/root/run/$R13A"; GO13A="$W/go-13a"
start_with "$R13A" tz1 "bash -c 'echo tz=\$TZ; i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$GO13A'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_ENV+=(TZ=Pacific/Kiritimati)')"
wait_for "$RD13A/child" '^[0-9]+ [A-Z][a-z][a-z] ' 150
track "$(cpid "$RD13A/child")"
env ACTION=probe ROOT="$H/root" bash "$REMOTE_DIR/agent.sh" > "$H/probe.out" 2>&1
check "Env TZ (H1): the probe counts the live run: runners=1 (the runner's start is read in its own zone, whatever the job's TZ)" has "$H/probe.out" '^runners=1$'
check "Env TZ (H1): the command itself saw the job's TZ" has "$RD13A/log" '^tz=Pacific/Kiritimati$'
R13B=20261215-100001-bbb2; RD13B="$H/root/run/$R13B"
start_with "$R13B" tz1 "true" "JOB_IDLE_SECONDS=0"
wait_for "$RD13B/state" '^waiting-worktree$' 150
w=0; while [ $w -lt 16 ] && [ "$(val "$RD13B/state")" = waiting-worktree ] && [ ! -f "$RD13B/exit" ]; do sleep 0.5; w=$((w + 1)); done
check "Env TZ (H1): a second run on the same worktree stays waiting-worktree for 8 s (4 lock polls): the first run's lock owner is alive" [ "$(val "$RD13B/state")" = waiting-worktree -a ! -f "$RD13B/exit" ]
check "Env TZ (H1): the worktree lock still names the first run's runner" [ "$(cat "$H/root/lock/tz1/pid" 2>/dev/null)" = "$(cat "$RD13A/pid")" ]
: > "$GO13A"
wait_for "$RD13A/exit" '^[0-9]+$' 300; wait_for "$RD13B/exit" '^[0-9]+$' 300
check "Env TZ (H1): the first run ends with exit 0, then the second takes the lock and ends with exit 0" [ "$(val "$RD13A/exit")" = 0 -a "$(val "$RD13B/exit")" = 0 ]
CUR_ROOT=
# a busy command under a locale whose `lstart` has other words than the C locale's (ja_JP has 4, ko_KR 7): its CPU is counted all the same (the old sample read NF >= 11 and saw none)
R13C=20261215-100002-bbb3; RD13C="$W/root/run/$R13C"
start_with "$R13C" lc1 "perl -e '\$e = time + 9; 1 while time < \$e;'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1\nJOB_ENV+=(LC_ALL=ja_JP.UTF-8)')"
wait_for "$RD13C/exit" '^[0-9]+$' 300
check "Env LC_ALL=ja_JP.UTF-8 (H1): a command that is busy for 9 s with a 4 s idle window ends with exit 0, no hung file" [ "$(val "$RD13C/exit")" = 0 -a ! -f "$RD13C/hung" ]
# a child outside the command's group under ko_KR: a stop ends it too (the tree walk reads the start in the C locale)
cat > "$W/spinko.sh" <<'EOS'
#!/bin/bash
set -m
perl -e '$e = time + 60; 1 while time < $e;' "$1" &
wait
EOS
R13D=20261215-100003-bbb4; RD13D="$W/root/run/$R13D"
start_with "$R13D" ko1 "bash $W/spinko.sh spinmark-ko13-$TAG" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_ENV+=(LC_ALL=ko_KR.UTF-8)')"
wait_for "$RD13D/child" '^[0-9]+( |$)' 150
track "$(cpid "$RD13D/child")"
i=0; while [ -z "$(marked spinmark-ko13-$TAG)" ] && [ $i -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
track "$(marked spinmark-ko13-$TAG)"
env ACTION=stop ROOT="$W/root" RUN_ID="$R13D" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$R13D.out" 2>&1
wait_for "$RD13D/exit" '^[0-9]+$' 100
check "Env LC_ALL=ko_KR.UTF-8 (H1): a stop ends a spinning child that left the command's group (nothing with its marker is left)" unmarked spinmark-ko13-$TAG
# the runner's own variables are not the Env's: JOB_LIMIT, JOB_IDLE_SECONDS and RUNDIR as Env names reach the command and nothing else
R13E=20261215-100004-bbb5; RD13E="$W/root/run/$R13E"
start_with "$R13E" lm1 "bash -c 'echo lim=\$JOB_LIMIT rd=\$RUNDIR; while :; do sleep 1; done # envlimitmark13-$TAG'" "$(printf 'JOB_LIMIT=5\nJOB_IDLE_SECONDS=0\nJOB_ENV+=(JOB_LIMIT=0)\nJOB_ENV+=(RUNDIR=/nonexistent)')"
wait_for "$RD13E/exit" '^[0-9]+$' 300
check "Env JOB_LIMIT / RUNDIR (H1): the runner kept its own limit (exit 124, 'time limit 5 s') and its run folder; the command saw the Env's values" bash -c "[ \"\$(cat '$RD13E/exit')\" = 124 ] && [ \"\$(cat '$RD13E/infra')\" = 'time limit 5 s' ] && grep -q '^lim=0 rd=/nonexistent\$' '$RD13E/log'"
check "Env JOB_LIMIT (H1): its process group is gone" unmarked envlimitmark13-$TAG

# a `PATH=` in the Env is the command's PATH alone, built as the runner's own is: brew in front of it, the machine's PathAppend at its end (it replaced the whole path once)
R13K=20261215-100010-bbc1; RD13K="$W/root/run/$R13K"
start_with "$R13K" pa1 "/bin/bash -c 'echo path=\$PATH'" "$(printf "JOB_PATH_APPEND='/mq-pa-$TAG'\nJOB_ENV+=(PATH=/custom/bin:/usr/bin:/bin)")"
wait_for "$RD13K/exit" '^[0-9]+$' 300
EXP_PATH="/custom/bin:/usr/bin:/bin:/mq-pa-$TAG"
BREW_PFX="$(/opt/homebrew/bin/brew --prefix 2>/dev/null)"; [ -n "$BREW_PFX" ] && EXP_PATH="$BREW_PFX/bin:$BREW_PFX/sbin:$EXP_PATH"
check "Env PATH: the command's PATH is the Env's value with brew in front and PathAppend at the end ($EXP_PATH)" bash -c "[ \"\$(cat '$RD13K/exit')\" = 0 ] && grep -qxF 'path=$EXP_PATH' '$RD13K/log'"
# a command whose first word starts with `-` is the command, not an option of env (nothing in the Env: env gets the command straight after its `--`)
mkdir -p "$W/dashbin"; printf '#!/bin/bash\necho dash-ok\n' > "$W/dashbin/-mq-dash"; chmod +x "$W/dashbin/-mq-dash"
R13L=20261215-100011-bbc2; RD13L="$W/root/run/$R13L"
start_with "$R13L" da1 "-mq-dash" "JOB_PATH_APPEND='$W/dashbin'"
wait_for "$RD13L/exit" '^[0-9]+$' 300
check "Env (empty): a command whose first word starts with - runs (env reads no option from it)" bash -c "[ \"\$(cat '$RD13L/exit')\" = 0 ] && grep -qxF 'dash-ok' '$RD13L/log'"
# a heartbeat dated in the future (the clock stepped back) is age 0 in the poll, never a negative number the poller reads as `no heartbeat`; no heartbeat file stays -1
HB="$W/hbroot/run/20261215-100012-bbc3"; mkdir -p "$HB"; printf running > "$HB/state"; touch -t 203701010000 "$HB/heartbeat"
env ACTION=poll ROOT="$W/hbroot" RUN_ID=20261215-100012-bbc3 OFFSET=0 bash "$REMOTE_DIR/agent.sh" 2>&1 | grep '^RC|' | tail -1 | awk -F'|' '{print $4}' > "$W/hb-future.age"
check "poll: a heartbeat dated in the future gives age 0, not a negative number" [ "$(cat "$W/hb-future.age")" = 0 ]
rm -f "$HB/heartbeat"
env ACTION=poll ROOT="$W/hbroot" RUN_ID=20261215-100012-bbc3 OFFSET=0 bash "$REMOTE_DIR/agent.sh" 2>&1 | grep '^RC|' | tail -1 | awk -F'|' '{print $4}' > "$W/hb-none.age"
check "poll: no heartbeat file is still age -1" [ "$(cat "$W/hb-none.age")" = -1 ]

# 13b. (M1) a sample that fails for ever ends the command: exit 3 after max(5 x JOB_IDLE_SECONDS, 60) s, with the reason (the hook makes the watchdog's `ps` fail)
R13F=20261215-100005-bbb6; RD13F="$W/root/run/$R13F"
start_with "$R13F" bl1 "bash -c 'sleep 90 # blindmark13-$TAG'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1\nJOB_TEST_SAMPLE_PS_FAIL=1')"
wait_for "$RD13F/child" '^[0-9]+( |$)' 150
track "$(cpid "$RD13F/child")"
wait_for "$RD13F/exit" '^[0-9]+$' 450
blind_ok() { local n; [ "$(val "$RD13F/exit")" = 3 ] && [ ! -f "$RD13F/hung" ] || return 1; n="$(sed -n 's/^watchdog: the process list cannot be read for \([0-9][0-9]*\) s$/\1/p' "$RD13F/infra")"; [ -n "$n" ] && [ "$n" -ge 60 ] && [ "$n" -lt 80 ]; }
check "blind watchdog (M1): ps failing on every tick ends the run with exit 3 and 'watchdog: the process list cannot be read for N s' (60 <= N < 80), no hung file" blind_ok
check "blind watchdog (M1): its command is gone" unmarked blindmark13-$TAG

# 13c. (L1) a stop in the window between the sync call's fork and its record leaves no git behind: the hook delays the call's own registration by 3 s and the sync is a unique sleep
R13G=20261215-100006-bbb7; RD13G="$W/root/run/$R13G"
# the sleep's length is this run's own (61.001 .. 61.998 s: never a whole number), so no other copy of the test and no stranger's `sleep` has it
SYNC_MS=$((61001 + $$ % 998)); SYNC_SLEEP="sleep $(awk -v ms="$SYNC_MS" 'BEGIN { print ms / 1000 }')"
start_with "$R13G" sp1 "bash -c 'echo ran > $W/sp-ran'" "$(printf 'JOB_TEST_DELAY_IN_SYNC_MS=%s\nJOB_TEST_DELAY_IN_SPAWN_MS=3000' "$SYNC_MS")"
wait_for "$RD13G/state" '^syncing$' 150
# the sync call's pid (the runner records it right after the fork; the process becomes the sleep when the 3 s are over, with the same pid and start) is tracked BEFORE the stop: a call that
# lived on is ended by pid at the end, whatever its parent is
wait_for "$RD13G/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
track "$(cut -d' ' -f1 "$RD13G/pid")" "$(cpid "$RD13G/sync")"
env ACTION=stop ROOT="$W/root" RUN_ID="$R13G" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$R13G.out" 2>&1
wait_for "$RD13G/exit" '^[0-9]+$' 100
w=0; while [ -z "$(marked "$SYNC_SLEEP" orphans)" ] && [ $w -lt 12 ]; do sleep 0.5; w=$((w + 1)); done      # the delay is 3 s: a registration that was lost shows as the sleep by then
check "sync fork (L1): a stop right after the fork ends the run (exit 3, 'stopped by -Stop'), no command ran" [ "$(val "$RD13G/exit")" = 3 -a "$(val "$RD13G/infra")" = 'stopped by -Stop' -a ! -e "$W/sp-ran" ]
sync_gone() { [ -z "$(marked "$SYNC_SLEEP" orphans)" ] && [ ! -e "$RD13G/sync" ] && [ ! -d "$W/root/lock/sp1" ]; }
check "sync fork (L1): and the sync call did not live on (no '$SYNC_SLEEP' 6 s later, no sync file, the lock is freed)" sync_gone

# 13d. (L2) the sync file stays until the call is gone: a git that ignores TERM, a runner killed by pid, and a -Stop that comes while the watchdog is ending the call. The stop waits for the
# call too (it used to find no sync file, free the lock and answer while git still ran)
mkdir -p "$W/stubgit"; REALGIT="$(command -v git)"
cat > "$W/stubgit/git" <<EOS
#!/bin/bash
case " \$* " in *" fetch "*) trap '' TERM; echo \$\$ > "$W/stubgit.pid"; sleep 40 & wait ;; esac
exec "$REALGIT" "\$@"
EOS
chmod +x "$W/stubgit/git"
# the runner runs `brew shellenv`, which puts /opt/homebrew/bin in front of PATH: where Homebrew has a git (a hosted CI runner) the stub is never run, and the checks below would prove nothing
git_stub_wins() { [ "$(PATH="$W/stubgit:$PATH" bash -c 'eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"; command -v git')" = "$W/stubgit/git" ]; }
if git_stub_wins; then
R13H=20261215-100007-bbb8; RD13H="$W/root/run/$R13H"
START_PATH="$W/stubgit"; start_with "$R13H" gt1 "bash -c 'sleep 60 # neverrun-gt1'" "JOB_IDLE_SECONDS=0"; START_PATH=
wait_for "$W/stubgit.pid" '^[0-9]+$' 150; wait_for "$RD13H/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
GSTUB="$(cat "$W/stubgit.pid" 2>/dev/null)"; track "$GSTUB" "$(cut -d' ' -f1 "$RD13H/pid")" "$(cpid "$RD13H/sync")"
kill -9 "$(cut -d' ' -f1 "$RD13H/pid")"
wait_for "$RD13H/log" 'the runner died' 100
env ACTION=stop ROOT="$W/root" RUN_ID="$R13H" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$R13H.out" 2>&1
check "sync file (L2): when the stop answers, the git that ignores TERM is gone (the lock is freed only after it)" gone_pid "$GSTUB"
check "sync file (L2): the run is closed (exit 3), no sync file, the worktree lock is freed" bash -c "[ \"\$(cat '$RD13H/exit')\" = 3 ] && [ ! -e '$RD13H/sync' ] && [ ! -d '$W/root/lock/gt1' ]"
else
echo "SKIP: sync file (L2): Homebrew's git (/opt/homebrew/bin) comes before the test's git stub in the runner's PATH, so the stub that ignores TERM never runs"
fi

# 13e. (L3) a stop outlasts the old 12 s: the command ignores TERM (5 s until KILL) and the first usage tick stalls (14 s) holding the usage lock. The runner waits 2 s for that lock, not
# 10 s, and writes the final line; the agent waits for it: 'stopped by -Stop', not 'the runner was killed by pid'. The late tick writes nothing over the final line.
R13I=20261215-100008-bbb9; RD13I="$W/root/run/$R13I"
start_with "$R13I" st1 "bash -c 'trap \"\" TERM; sleep 120 # termignmark13-$TAG'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_DELAY_IN_TICK_MS=14000')"
wait_for "$RD13I/child" '^[0-9]+( |$)' 150
track "$(cpid "$RD13I/child")"
wait_dir "$RD13I/ulock" 150
env ACTION=stop ROOT="$W/root" RUN_ID="$R13I" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$R13I.out" 2>&1
wait_for "$RD13I/exit" '^[0-9]+$' 100
check "slow stop (L3): the runner ended it by itself in time: exit 3, 'stopped by -Stop' (not killed by pid), the command is gone" bash -c "[ \"\$(cat '$RD13I/exit')\" = 3 ] && [ \"\$(cat '$RD13I/infra')\" = 'stopped by -Stop' ] && ! grep -q 'killed by pid' '$RD13I/log'"
check "slow stop (L3): the final usage line is there" has "$RD13I/usage" '^v=1 final=1 '
wait_for "$RD13I/tickdone" '.' 300
check "slow stop (L3): the stalled tick that woke later wrote nothing over it, and left no temp file" bash -c "grep -q '^v=1 final=1 ' '$RD13I/usage' && [ ! -e '$RD13I/usage.tick.tmp' ] && [ ! -e '$RD13I/usage.tmp' ] && [ ! -e '$RD13I/ulock' ]"
check "slow stop (L3): its command is gone" unmarked termignmark13-$TAG

# 13f. (L4) a command whose own registration cannot read its start (a `ps` that fails for the registering process only) still has a `child` with a start: the runner writes it,
# and a runner killed by pid takes the command with it. The stub `ps` is first in the runner's PATH and fails the one call whose parent is named `mq-run` (the registration).
mkdir -p "$W/stubps4"
cat > "$W/stubps4/ps" <<'EOS'
#!/bin/bash
case "$*" in *lstart=*-p*) case "$(/bin/ps -o command= -p $PPID 2>/dev/null)" in *mq-run*) exit 1 ;; esac ;; esac
exec /bin/ps "$@"
EOS
chmod +x "$W/stubps4/ps"
R13J=20261215-100009-bbba; RD13J="$W/root/run/$R13J"
START_PATH="$W/stubps4"; start_with "$R13J" sr1 "bash -c 'sleep 120 # spawnmark13-$TAG'" "JOB_IDLE_SECONDS=0"; START_PATH=
wait_for "$RD13J/child" '^[0-9]+ [A-Z][a-z][a-z] ' 100
KC13="$(cpid "$RD13J/child")"; KR13="$(cut -d' ' -f1 "$RD13J/pid")"; track "$KC13" "$KR13"
check "empty start (L4): the child file holds '<pid> <start>' although the command could not read its own start" has "$RD13J/child" '^[0-9]+ [A-Z][a-z][a-z] [A-Z][a-z][a-z] +[0-9]+ [0-9:]+ [0-9]{4}$'
kill -9 "$KR13"
wait_gone "$KC13" 30; wait_for "$RD13J/exit" '^[0-9]+$' 50
check "empty start (L4): a runner killed by pid ends the command (it used to find a start-less record and leave it running), exit 3" bash -c "! kill -0 '$KC13' 2>/dev/null && [ \"\$(cat '$RD13J/exit')\" = 3 ]"

# 13g. (N2) the `date` fallback of the command's seconds (no perl): the run still ends with its usage line, run_sec a whole number
R13K=20261215-100010-bbbb; RD13K="$W/root/run/$R13K"
start_with "$R13K" np1 "bash -c 'echo hi-noperl'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_NO_PERL=1')"
wait_for "$RD13K/exit" '^[0-9]+$' 300
check "no perl (N2): the run ends with exit 0, run_sec in the usage line and in 'command took' are whole numbers" bash -c "[ \"\$(cat '$RD13K/exit')\" = 0 ] && grep -qE '^v=1 final=1 run_sec=[0-9]+ ' '$RD13K/usage' && grep -qE '^remote: command took [0-9]+ s, exit 0\$' '$RD13K/log'"

# ---- 7. submodules: the runner builds each one from repo.git (refs wipsub-run/<run id>/<key of its path>), nested ones too, never from the URL ----
# The repositories are made by hand the way the controller's sync leaves them: the parent's commit has the gitlinks, the submodule's commit has the nested
# gitlink, each commit is pushed to the bare repo under its own ref. .gitmodules names a URL nothing can reach: a runner that used it would fail.
M="$ROOT_TMP/subs"; mkdir -p "$M/root/run/20261214-100000-aaaa" "$M/root/run/20261214-100001-bbbb" "$M/root/run/20261214-100002-cccc"
g() { git -c user.name=t -c user.email=t@t "$@"; }
sub_key_of() { printf %s "$1" | shasum | cut -c1-16; }
check "submodule key: the keys of libs/sub and libs/sub/inner are the ones the controller computes (pinned)" [ "$(sub_key_of libs/sub)" = 2848795fc7d0df61 -a "$(sub_key_of libs/sub/inner)" = 4f4cb1834023d0f6 ]
g init -q "$M/inner" && echo nested > "$M/inner/n.txt" && echo keep > "$M/inner/k.txt" && g -C "$M/inner" add -A && g -C "$M/inner" commit -q -m inner
INNER_SHA="$(git -C "$M/inner" rev-parse HEAD)"
g init -q "$M/sub" && echo sub-one > "$M/sub/s.txt" && printf '[submodule "inner"]\n\tpath = inner\n\turl = https://invalid.invalid/inner.git\n' > "$M/sub/.gitmodules" \
  && g -C "$M/sub" add -A && git -C "$M/sub" update-index --add --cacheinfo "160000,$INNER_SHA,inner" && g -C "$M/sub" commit -q -m sub
SUB_SHA="$(git -C "$M/sub" rev-parse HEAD)"
g init -q "$M/par" && echo top > "$M/par/p.txt" && printf '[submodule "libs/sub"]\n\tpath = libs/sub\n\turl = https://invalid.invalid/sub.git\n' > "$M/par/.gitmodules" \
  && g -C "$M/par" add -A && git -C "$M/par" update-index --add --cacheinfo "160000,$SUB_SHA,libs/sub" \
  && git -C "$M/par" update-index --add --cacheinfo "160000,$INNER_SHA,libs/uninit" && g -C "$M/par" commit -q -m par
git init -q --bare "$M/root/repo.git"
# a run's submodule refs are its own (wipsub-run/<run id>/<key>, deleted by its runner after the checkout): pushed for each run just before it, $2 = the submodule's commit
push_subs() { git -C "$M/inner" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wipsub-run/$1/$(sub_key_of libs/sub/inner)" && git -C "$M/sub" push -q -f "$M/root/repo.git" "$2:refs/heads/wipsub-run/$1/$(sub_key_of libs/sub)"; }
git -C "$M/par" push -q "$M/root/repo.git" HEAD:refs/heads/wip/t
sub_job() {     # $1 run id, $2 the command words
  cat > "$M/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$M/root'
JOB_WORKTREE='t'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$M/par" rev-parse HEAD)'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=($2)
EOS
}
RM1="$M/root/run/20261214-100000-aaaa"
push_subs 20261214-100000-aaaa "$SUB_SHA"
sub_job 20261214-100000-aaaa "bash -c 'cat libs/sub/s.txt libs/sub/inner/n.txt; ls -A libs/uninit | wc -l | tr -d \" \"'"
bash "$REMOTE_DIR/runner.sh" "$RM1" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RM1/exit" '^[0-9]+$' 300
check "submodules: the run ended with exit 0" has "$RM1/exit" '^0$'
check "submodules: the submodule and the nested one arrive whole (the URL is never used)" bash -c "grep -qx 'sub-one' '$RM1/log' && grep -qx 'nested' '$RM1/log' && [ -f '$M/root/wt/t/libs/sub/inner/k.txt' ]"
check "submodules: a gitlink the controller sent nothing for stays an empty folder, with a log line" bash -c "grep -qx '0' '$RM1/log' && grep -q 'submodule libs/uninit not synced' '$RM1/log' && [ -d '$M/root/wt/t/libs/uninit' ]"
check "submodules: the log names both, the nested one by its path from the top" bash -c "grep -q 'submodule libs/sub at ' '$RM1/log' && grep -q 'submodule libs/sub/inner at ' '$RM1/log'"
stat_of() { stat -f '%i %Fm' "$1"; }
BEFORE_N="$(stat_of "$M/root/wt/t/libs/sub/inner/n.txt")"; BEFORE_P="$(stat_of "$M/root/wt/t/p.txt")"
# a second sync: only libs/sub/s.txt changed
echo sub-two > "$M/sub/s.txt" && g -C "$M/sub" commit -q -am sub2
SUB2_SHA="$(git -C "$M/sub" rev-parse HEAD)"
push_subs 20261214-100001-bbbb "$SUB2_SHA"
git -C "$M/par" update-index --cacheinfo "160000,$SUB2_SHA,libs/sub" && g -C "$M/par" commit -q -m par2
git -C "$M/par" push -q -f "$M/root/repo.git" HEAD:refs/heads/wip/t
RM2="$M/root/run/20261214-100001-bbbb"
sub_job 20261214-100001-bbbb "bash -c 'cat libs/sub/s.txt'"
bash "$REMOTE_DIR/runner.sh" "$RM2" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RM2/exit" '^[0-9]+$' 300
check "submodules: a second run brings the changed file" bash -c "grep -qx 'sub-two' '$RM2/log' && grep -q '^0\$' '$RM2/exit'"
check "submodules: a second run leaves the unchanged files alone (inode and mtime of the nested file and of the parent's)" [ "$(stat_of "$M/root/wt/t/libs/sub/inner/n.txt")" = "$BEFORE_N" -a "$(stat_of "$M/root/wt/t/p.txt")" = "$BEFORE_P" ]
# a gitlink whose commit was never pushed (the ref holds an older one) is not synced, and the run goes on
echo three > "$M/sub/s.txt" && g -C "$M/sub" commit -q -am sub3
git -C "$M/par" update-index --cacheinfo "160000,$(git -C "$M/sub" rev-parse HEAD),libs/sub" && g -C "$M/par" commit -q -m par3
git -C "$M/par" push -q -f "$M/root/repo.git" HEAD:refs/heads/wip/t
push_subs 20261214-100002-cccc "$SUB2_SHA"      # (the ref holds the commit before sub3: the gitlink names one that was never pushed)
RM3="$M/root/run/20261214-100002-cccc"
sub_job 20261214-100002-cccc "true"
bash "$REMOTE_DIR/runner.sh" "$RM3" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RM3/exit" '^[0-9]+$' 300
check "submodules: a gitlink whose commit was never pushed is not synced and the run goes on (the command runs)" bash -c "grep -q '^0\$' '$RM3/exit' && grep -q 'submodule libs/sub not synced' '$RM3/log'"

# ---- 8. every run has refs of its own and tests the commit it was given; a per-run class has a folder per run (docs/transport/sync.md "Sync", docs/scheduler.md "Checkout") ----
# The refs are pushed by hand, as the controller does (wip-run/<run id>), the job files are written by hand. The runner's test hook JOB_TEST_HOLD_SYNC keeps a run pushed and started
# but not fetched until <run>/sync-go exists. Every wait is for a file, a state or a process, never a time.
Q="$ROOT_TMP/perrun"; mkdir -p "$Q/root/run" "$Q/src"
git init -q "$Q/src" && git init -q --bare "$Q/root/repo.git"
echo ONE > "$Q/src/tree.txt" && g -C "$Q/src" add -A && g -C "$Q/src" commit -q -m one; SHA_A="$(git -C "$Q/src" rev-parse HEAD)"
echo TWO > "$Q/src/tree.txt" && g -C "$Q/src" commit -q -am two; SHA_B="$(git -C "$Q/src" rev-parse HEAD)"
cat > "$Q/cmd.sh" <<'EOS'
#!/bin/bash
# $1 = a mark file (made when the command starts: its tree and commit), $2 = a go file to wait for (at most 60 s)
echo "$(cat tree.txt) $(git rev-parse HEAD)" > "$1"
i=0; while [ ! -f "$2" ] && [ $i -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
echo "TREE=$(cat tree.txt)"; echo "HEAD=$(git rev-parse HEAD)"; echo "DIR=$PWD"
EOS
: > "$Q/go-open"
q_push() { git -C "$Q/src" push -q -f "$Q/root/repo.git" "$2:refs/heads/wip-run/$1"; }      # run id, commit
q_job() {     # run id, commit, checkout mode, the mark file, the go file, extra job lines
  mkdir -p "$Q/root/run/$1"
  cat > "$Q/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$Q/root'
JOB_WORKTREE='t'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='$3'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
$6
JOB_CMD=(bash '$Q/cmd.sh' '$4' '$5')
EOS
}
q_start() { bash "$REMOTE_DIR/runner.sh" "$Q/root/run/$1" </dev/null >/dev/null 2>&1 & track "$!"; }
q_run() { echo "$Q/root/run/$1"; }
run_refs_left() { git --git-dir "$Q/root/repo.git" for-each-ref refs/heads/wip-run refs/heads/wipsub-run; }
# the race: a second run of the worktree is pushed while the first is pushed but not fetched; the first still tests its own commit
J1=20261214-110001-aa01; J2=20261214-110002-aa02; D1="$(q_run $J1)"; D2="$(q_run $J2)"
q_push $J1 "$SHA_A"; q_job $J1 "$SHA_A" shared "$Q/mark1" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $J1
wait_for "$D1/state" '^syncing$' 300
q_push $J2 "$SHA_B"; q_job $J2 "$SHA_B" shared "$Q/mark2" "$Q/go-open"; q_start $J2
check "refs: the second run waits for the worktree's folder while the first is held before its fetch" wait_for "$D2/state" '^waiting-worktree$' 300
touch "$D1/sync-go"
wait_for "$D1/exit" '^[0-9]+$' 300; wait_for "$D2/exit" '^[0-9]+$' 300
check "refs: the first run tests ITS commit and tree (TREE=ONE, HEAD=A), exit 0" bash -c "grep -qx 'TREE=ONE' '$D1/log' && grep -qx 'HEAD=$SHA_A' '$D1/log' && grep -qx 0 '$D1/exit'"
check "refs: the second run tests its own (TREE=TWO, HEAD=B), exit 0" bash -c "grep -qx 'TREE=TWO' '$D2/log' && grep -qx 'HEAD=$SHA_B' '$D2/log' && grep -qx 0 '$D2/exit'"
check "refs: both runners deleted the refs of their runs" [ -z "$(run_refs_left)" ]
check "refs: the folder keeps no tracking ref of a run" [ -z "$(git -C "$Q/root/wt/t" for-each-ref refs/remotes)" ]
# a ref overwritten before the fetch: infrastructure with the reason, the command never starts, the ref is deleted all the same
J3=20261214-110003-aa03; D3="$(q_run $J3)"
q_push $J3 "$SHA_A"; q_job $J3 "$SHA_A" shared "$Q/mark3" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $J3
wait_for "$D3/state" '^syncing$' 300
q_push $J3 "$SHA_B"; touch "$D3/sync-go"
wait_for "$D3/exit" '^[0-9]+$' 300
check "sha: the ref holds another commit at the fetch: exit 3, infrastructure, 'not at the commit this run was given', the command never ran" bash -c "grep -qx 3 '$D3/exit' && grep -q 'not at the commit this run was given' '$D3/infra' && grep -q \"checkout is at '$SHA_B'\" '$D3/infra' && [ ! -e '$Q/mark3' ]"
check "sha: and the run's ref is gone" [ -z "$(run_refs_left)" ]
# a job file with no commit: the same refusal (a runner never runs what it cannot check)
J3B=20261214-110013-aa03; D3B="$(q_run $J3B)"
q_push $J3B "$SHA_A"; q_job $J3B "" shared "$Q/mark3b" "$Q/go-open"; q_start $J3B
wait_for "$D3B/exit" '^[0-9]+$' 300
check "sha: a job file with no commit ends as infrastructure and runs nothing" bash -c "grep -qx 3 '$D3B/exit' && grep -q 'not at the commit this run was given' '$D3B/infra' && [ ! -e '$Q/mark3b' ]"
# per-run: two runs of one worktree side by side
J4=20261214-110004-aa04; J5=20261214-110005-aa05; D4="$(q_run $J4)"; D5="$(q_run $J5)"
q_push $J4 "$SHA_A"; q_push $J5 "$SHA_B"
q_job $J4 "$SHA_A" per-run "$Q/mark4" "$Q/go-pr"; q_job $J5 "$SHA_B" per-run "$Q/mark5" "$Q/go-pr"
q_start $J4; wait_for "$Q/mark4" '.' 300
q_start $J5; wait_for "$Q/mark5" '.' 300
check "per-run: both runs of the same worktree are in their command at once, in folders t@1 and t@2, each holding its folder's lock, none the worktree's" bash -c "grep -qx running '$D4/state' && grep -qx running '$D5/state' && [ -d '$Q/root/wt/t@1/.git' ] && [ -d '$Q/root/wt/t@2/.git' ] && [ -f '$Q/root/lock/t@1/pid' ] && [ -f '$Q/root/lock/t@2/pid' ] && [ ! -e '$Q/root/lock/t' ]"
check "per-run: each tests its own tree and commit (marks)" bash -c "[ \"\$(cat '$Q/mark4')\" = 'ONE $SHA_A' ] && [ \"\$(cat '$Q/mark5')\" = 'TWO $SHA_B' ]"
touch "$Q/go-pr"
wait_for "$D4/exit" '^[0-9]+$' 300; wait_for "$D5/exit" '^[0-9]+$' 300
check "per-run: both end with exit 0 in folders of their own, each log names its folder" bash -c "grep -qx 0 '$D4/exit' && grep -qx 0 '$D5/exit' && [ \"\$(cat '$D4/log' '$D5/log' | grep -E '^remote: per-run folder t@[12]\$' | sort -u | wc -l | tr -d ' ')\" = 2 ] && grep -qE '^DIR=.*/wt/t@[12]\$' '$D4/log'"
check "per-run: the folder locks are released at the end" lacks <(ls "$Q/root/lock") '^t'
check "per-run: the owner marker of a folder names the folder (prune compares it)" has "$Q/root/wt/t@2/.mq-owner" '^name=t@2$'
J6=20261214-110006-aa06; D6="$(q_run $J6)"
q_push $J6 "$SHA_A"; q_job $J6 "$SHA_A" per-run "$Q/mark6" "$Q/go-pr"; q_start $J6
wait_for "$D6/exit" '^[0-9]+$' 300
check "per-run: a later run reuses t@1, and the number of folders stays 2" bash -c "grep -qx 0 '$D6/exit' && grep -qx 'remote: per-run folder t@1' '$D6/log' && [ \"\$(ls -d '$Q'/root/wt/t@* | wc -l | tr -d ' ')\" = 2 ]"
# a shared class still waits for the worktree's one folder
J7=20261214-110007-aa07; J8=20261214-110008-aa08; D7="$(q_run $J7)"; D8="$(q_run $J8)"
q_push $J7 "$SHA_A"; q_push $J8 "$SHA_B"
q_job $J7 "$SHA_A" shared "$Q/mark7" "$Q/go-sh"; q_job $J8 "$SHA_B" shared "$Q/mark8" "$Q/go-sh"
q_start $J7; wait_for "$Q/mark7" '.' 300
q_start $J8
wait_for "$D8/state" '^waiting-worktree$' 300
check "shared: the second run is in waiting-worktree while the first holds the folder, and has not started" bash -c "grep -qx waiting-worktree '$D8/state' && [ ! -e '$Q/mark8' ]"
touch "$Q/go-sh"
wait_for "$D7/exit" '^[0-9]+$' 300; wait_for "$D8/exit" '^[0-9]+$' 300
check "shared: both end with exit 0 in the one folder wt/t (no per-run folder named)" bash -c "grep -qx 0 '$D7/exit' && grep -qx 0 '$D8/exit' && grep -qE '^DIR=.*/wt/t\$' '$D7/log' && grep -qE '^DIR=.*/wt/t\$' '$D8/log' && ! grep -q 'per-run folder' '$D7/log'"
# a killed runner frees its folder's lock (its supervisor does, before it writes the exit file), and the number is the next run's
J9=20261214-110009-aa09; D9="$(q_run $J9)"
rm -f "$Q/go-k"
q_push $J9 "$SHA_A"; q_job $J9 "$SHA_A" per-run "$Q/mark9" "$Q/go-k"; q_start $J9
wait_for "$Q/mark9" '.' 300
RP9="$(cut -d' ' -f1 "$D9/pid")"
check "killed run: the run is in its command, holding the lock of t@1" [ -f "$Q/root/lock/t@1/pid" ]
kill -9 "$RP9" 2>/dev/null
wait_for "$D9/exit" '^[0-9]+$' 300
check "killed run: the exit file says 3 (infrastructure) and the lock of t@1 is released" bash -c "grep -qx 3 '$D9/exit' && [ ! -e '$Q/root/lock/t@1' ]"
J10=20261214-110010-aa10; D10="$(q_run $J10)"; : > "$Q/go-k"
q_push $J10 "$SHA_A"; q_job $J10 "$SHA_A" per-run "$Q/mark10" "$Q/go-k"; q_start $J10
wait_for "$D10/exit" '^[0-9]+$' 300
check "killed run: the next run takes t@1 and ends with exit 0" bash -c "grep -qx 0 '$D10/exit' && grep -qx 'remote: per-run folder t@1' '$D10/log'"
# prune: the refs of dead runs and of the older layout go once their commit is a day old (APPLY only); a young one stays; a per-run folder is locked when its lock or its worktree is
OLD_SHA="$(GIT_COMMITTER_DATE='2020-01-01T00:00:00' g -C "$Q/src" commit-tree -m old "$(git -C "$Q/src" rev-parse 'HEAD^{tree}')")"
for rf in wip/old-layout-x wipsub/old-layout-x/0123456789abcdef wip-run/20200101-000000-dead wipsub-run/20200101-000000-dead/0123456789abcdef; do git -C "$Q/src" push -q -f "$Q/root/repo.git" "$OLD_SHA:refs/heads/$rf"; done
git -C "$Q/src" push -q -f "$Q/root/repo.git" "$SHA_B:refs/heads/wip-run/29990101-000000-beef"
prune_refs() { env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" bash "$REMOTE_DIR/agent.sh" 2>&1; }
prune_refs 0 > "$Q/prune0.out"
check "prune refs: without APPLY nothing is deleted and the 4 stale refs are counted (REFS|4|stale)" bash -c "grep -qx 'REFS|4|stale' '$Q/prune0.out' && [ \"\$(git --git-dir '$Q/root/repo.git' for-each-ref refs/heads/wip refs/heads/wipsub refs/heads/wip-run refs/heads/wipsub-run | wc -l | tr -d ' ')\" = 5 ]"
prune_refs 1 > "$Q/prune1.out"
check "prune refs: APPLY deletes the 4 old ones (dead run, older layout, the submodule refs of both) and keeps the young run ref (REFS|4|deleted)" bash -c "grep -qx 'REFS|4|deleted' '$Q/prune1.out' && [ \"\$(git --git-dir '$Q/root/repo.git' for-each-ref --format='%(refname)' refs/heads/wip refs/heads/wipsub refs/heads/wip-run refs/heads/wipsub-run)\" = 'refs/heads/wip-run/29990101-000000-beef' ]"
mkdir -p "$Q/root/wt/pn@2"; printf 'repo=R1\npath=/p/gone\nclone=/c\nname=pn@2\n' > "$Q/root/wt/pn@2/.mq-owner"
env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 LEASED=pn bash "$REMOTE_DIR/agent.sh" > "$Q/prune2.out" 2>&1
env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 bash "$REMOTE_DIR/agent.sh" > "$Q/prune3.out" 2>&1
check "prune: a per-run folder (pn@2) is locked while its worktree (pn) is leased" has "$Q/prune2.out" '^WT\|pn@2\|[0-9]+\|[0-9]+\|locked\|0$'
check "prune: and stale (its controller worktree is gone) when it is not" has "$Q/prune3.out" '^WT\|pn@2\|[0-9]+\|[0-9]+\|stale\|0$'

# ---- 9. the audit of M-B: the negotiation refs (H1), a run id two jobs drew (M1), the submodules a job lists (M2), what a killed runner leaves (L2), the leftovers of a reused folder (L3) ----
# H1: a run that has run before sends and fetches only what is new. The controller's push is a plain `git push` of the sync commit here (done by hand, as in 8); git's own count of the
# objects it packs (trace2 `write_pack_file/wrote`) measures the push, and the fetch (the runner inherits the variable: upload-pack's pack-objects writes the count too).
N="$ROOT_TMP/audit"; mkdir -p "$N/root/run" "$N/src"
git init -q "$N/src" && git init -q --bare "$N/root/repo.git"
i=1; while [ $i -le 60 ]; do echo "file $i" > "$N/src/f$i.txt"; i=$((i + 1)); done
g -C "$N/src" add -A && g -C "$N/src" commit -q -m init
packed() { grep -o '"key":"write_pack_file/wrote","value":"[0-9]*"' "$1" 2>/dev/null | sed 's/.*"value":"\([0-9]*\)"/\1/' | awk '{ s += $1 } END { print s + 0 }'; }
n_job() {     # run id, commit, checkout mode, the command words
  mkdir -p "$N/root/run/$1"
  cat > "$N/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$N/root'
JOB_WORKTREE='n'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='$3'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=($4)
EOS
}
n_run() {     # run id, the file to change, checkout mode, the command words: a new commit, pushed and fetched with the objects counted, the run waited for
  echo "change $RANDOM$RANDOM" > "$N/src/$2"; g -C "$N/src" add -A; g -C "$N/src" commit -q -m "$1"
  N_SHA="$(git -C "$N/src" rev-parse HEAD)"
  GIT_TRACE2_EVENT="$N/push-$1.trace" git -C "$N/src" push -q -f "$N/root/repo.git" "$N_SHA:refs/heads/wip-run/$1"
  n_job "$1" "$N_SHA" "$3" "$4"
  GIT_TRACE2_EVENT="$N/fetch-$1.trace" bash "$REMOTE_DIR/runner.sh" "$N/root/run/$1" </dev/null >/dev/null 2>&1 &
  N_PID=$!; track "$N_PID"
  [ -n "$N_NOWAIT" ] || wait_for "$N/root/run/$1/exit" '^[0-9]+$' "${N_WAIT:-300}"      # N_NOWAIT: the caller waits for what it needs
}
NK="$(sub_key_of n)"
n_run 20261214-130001-aa000001 f1.txt shared true; n_run 20261214-130002-aa000002 f2.txt shared true
P1="$(packed "$N/push-20261214-130001-aa000001.trace")"; P2="$(packed "$N/push-20261214-130002-aa000002.trace")"; F2="$(packed "$N/fetch-20261214-130002-aa000002.trace")"
check "negotiation (H1): the first push of a worktree sends its history ($P1 objects), the second only what is new ($P2), and the second fetch too ($F2); both runs end with exit 0" bash -c "[ '$P1' -ge 60 ] && [ '$P2' -gt 0 ] && [ '$P2' -lt 10 ] && [ '$F2' -gt 0 ] && [ '$F2' -lt 10 ] && grep -qx 0 '$N/root/run/20261214-130001-aa000001/exit' && grep -qx 0 '$N/root/run/20261214-130002-aa000002/exit'"
check "negotiation (H1): repo.git keeps refs/mq-base/<key of the worktree> and the folder refs/mq/base, both at the checked-out HEAD; no run ref and no tracking ref is left" bash -c "H=\$(git -C '$N/root/wt/n' rev-parse HEAD) && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = \"\$H\" ] && [ \"\$(git -C '$N/root/wt/n' rev-parse refs/mq/base)\" = \"\$H\" ] && [ -z \"\$(git --git-dir '$N/root/repo.git' for-each-ref refs/heads/wip-run)\" ] && [ -z \"\$(git -C '$N/root/wt/n' for-each-ref refs/remotes)\" ]"
# the same in a per-run folder, reused by the second run (n@1); and L3: what the first run left untracked is gone for the second, the owner marker stays
n_run 20261214-130003-aa000003 f3.txt per-run "bash -c 'echo left > junk.txt'"; n_run 20261214-130004-aa000004 f4.txt per-run "bash -c '[ ! -e junk.txt ]'"
P4="$(packed "$N/push-20261214-130004-aa000004.trace")"; F4="$(packed "$N/fetch-20261214-130004-aa000004.trace")"
check "negotiation (H1): per-run, the push ($P4) and the fetch ($F4) of a later run into the reused folder n@1 are small too" bash -c "[ '$P4' -gt 0 ] && [ '$P4' -lt 10 ] && [ '$F4' -gt 0 ] && [ '$F4' -lt 10 ] && [ \"\$(git -C '$N/root/wt/n@1' rev-parse refs/mq/base)\" = \"\$(git -C '$N/root/wt/n@1' rev-parse HEAD)\" ]"
check "per-run leftovers (L3): run 2 in the reused folder does not see run 1's junk.txt (exit 0), the owner marker is still there" bash -c "grep -qx 0 '$N/root/run/20261214-130004-aa000004/exit' && grep -qx 'remote: per-run folder n@1' '$N/root/run/20261214-130004-aa000004/log' && [ ! -e '$N/root/wt/n@1/junk.txt' ] && grep -qx 'name=n@1' '$N/root/wt/n@1/.mq-owner'"

# N1: a git that hangs while the runner deletes its refs (a reference-transaction hook that never ends for the delete of a run ref) is ended after 20 s together with what it started (the
# hook); the run still ends with exit 0 and nothing is left running (the end checks of this test look for a leftover `sleep`)
mkdir -p "$N/root/repo.git/hooks"
cat > "$N/root/repo.git/hooks/reference-transaction" <<'EOS'
#!/bin/bash
[ "$1" = prepared ] || exit 0
if grep -q ' 0\{40\} refs/heads/wip-run/'; then exec sleep 300; fi
exit 0
EOS
chmod +x "$N/root/repo.git/hooks/reference-transaction"
N_WAIT=900 n_run 20261214-130005-aa000005 f5.txt shared true
rm -f "$N/root/repo.git/hooks/reference-transaction"
check "bounded refs (N1): the run ends with exit 0 although deleting its refs hangs; the log says the deletion was ended after 20 s" bash -c "grep -qx 0 '$N/root/run/20261214-130005-aa000005/exit' && grep -q 'deleting the run.s refs did not end in 20 s' '$N/root/run/20261214-130005-aa000005/log'"
# (the bounded kill of the runner's update-ref may leave lock files, a `packed-refs.lock` among them, which stop every later delete: this cleanup clears what the kill left, then deletes)
find "$N/root/repo.git" -name '*.lock' -delete 2>/dev/null; git --git-dir "$N/root/repo.git" for-each-ref --format='%(refname)' refs/heads/wip-run | while read -r rf; do git --git-dir "$N/root/repo.git" update-ref -d "$rf"; done
check "bounded refs (N1): after the cleanup no lock file is left in repo.git and no run ref is left" bash -c "[ -z \"\$(find '$N/root/repo.git' -name '*.lock')\" ] && [ -z \"\$(git --git-dir '$N/root/repo.git' for-each-ref refs/heads/wip-run)\" ]"

# MBF2 (nice 1): a base ref that a killed `update-ref` left a lock on (older than 1 h) is updated by the next run all the same; a fresh lock is not touched.
# (the lock's mtime is 2 h ago: `touch -t` in local time)
OLD_STAMP="$(date -v-2H +%Y%m%d%H%M)"
RB_BEFORE="$(git --git-dir "$N/root/repo.git" rev-parse "refs/mq-base/$NK")"
: > "$N/root/repo.git/refs/mq-base/$NK.lock"; : > "$N/root/wt/n/.git/refs/mq/base.lock"
touch -t "$OLD_STAMP" "$N/root/repo.git/refs/mq-base/$NK.lock" "$N/root/wt/n/.git/refs/mq/base.lock"
n_run 20261214-130006-aa000006 f6.txt shared true
RB_HEAD="$(git -C "$N/root/wt/n" rev-parse HEAD)"
check "stale base lock (nice 1): the run ends with exit 0 and moves refs/mq-base/<key> and refs/mq/base to its HEAD ($RB_HEAD, was $RB_BEFORE); both old locks are gone" bash -c "grep -qx 0 '$N/root/run/20261214-130006-aa000006/exit' && [ '$RB_HEAD' != '$RB_BEFORE' ] && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = '$RB_HEAD' ] && [ \"\$(git -C '$N/root/wt/n' rev-parse refs/mq/base)\" = '$RB_HEAD' ] && [ ! -e '$N/root/repo.git/refs/mq-base/$NK.lock' ] && [ ! -e '$N/root/wt/n/.git/refs/mq/base.lock' ] && grep -q 'removed a stale' '$N/root/run/20261214-130006-aa000006/log'"
: > "$N/root/repo.git/refs/mq-base/$NK.lock"
n_run 20261214-130007-aa000007 f7.txt shared true
check "stale base lock (nice 1): a lock of the last minutes stays (a live git may hold it): the base keeps the earlier commit, the run ends with exit 0 all the same" bash -c "grep -qx 0 '$N/root/run/20261214-130007-aa000007/exit' && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = '$RB_HEAD' ] && [ -e '$N/root/repo.git/refs/mq-base/$NK.lock' ]"
rm -f "$N/root/repo.git/refs/mq-base/$NK.lock"

# MBF2 (nice 2): a `reference-transaction` hook that never ends for the base refs: the run's command still starts, the update is ended after 20 s together with the hook, the run ends with exit 0
HSLF="$N/hook-sl.pids"; rm -f "$HSLF"
cat > "$N/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if grep -q ' refs/mq-base/'; then echo \$\$ >> "$HSLF"; exec sleep 900; fi
exit 0
EOS
chmod +x "$N/root/repo.git/hooks/reference-transaction"
rm -f "$N/ran-hook"
N_WAIT=900 n_run 20261214-130008-aa000008 f8.txt shared "bash -c 'echo ran > $N/ran-hook'"
rm -f "$N/root/repo.git/hooks/reference-transaction"
check "bounded base refs (nice 2): the command ran and the run ends with exit 0 although updating the base refs hangs; the log says it was ended after 20 s" bash -c "grep -qx 0 '$N/root/run/20261214-130008-aa000008/exit' && [ -f '$N/ran-hook' ] && grep -q 'updating the base refs did not end in 20 s' '$N/root/run/20261214-130008-aa000008/log'"
check "bounded base refs (nice 2): the hook ran (its pid is on record) and no hook process is left" bash -c "[ -s '$HSLF' ] && ! hook_left '$HSLF'"
rm -f "$N/root/repo.git/refs/mq-base/$NK.lock" "$N/root/wt/n/.git/refs/mq/base.lock"

# Q3T 1: the runner deletes its refs in a `capped` git call (a hook that never ends); the call's `<pid> <start>` is in <run>/capped. A `-Stop` (TERM: on_stop) or a `kill -9` of the runner (the
# watcher's dead-runner path) in the middle of it must end the git call's group too, not leave it with parent pid 1. The hook is taken away once the call hangs: the deletion that `finish` / the watcher
# makes after it is quick, and only the first call's hook is what could be left.
# (`late`: the stop comes during the deletion in `finish`, after the command ended on its own with 0; Q4T L1)
for QM in stop kill late; do
  HQF="$N/hook-q-$QM.pids"; rm -f "$HQF"; case $QM in stop) QRUN=20261214-130009-aa000009 ;; kill) QRUN=20261214-130010-aa000010 ;; late) QRUN=20261214-130011-aa000011 ;; esac
  cat > "$N/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if [ -f "$N/hook-on" ] && grep -q ' 0\{40\} refs/heads/wip-run/'; then echo \$\$ >> "$HQF"; exec sleep 900; fi
exit 0
EOS
  chmod +x "$N/root/repo.git/hooks/reference-transaction"
  rm -f "$N/hook-on" "$N/late-go"; [ $QM = late ] || : > "$N/hook-on"
  # (late: the command waits for a go file; the hook hangs only from then on, so the deletion before the command is quick and the one in `finish` hangs)
  # (the command puts the run's ref back before it ends: the runner's deletion in `finish` has something to delete, and so runs the hook)
  printf '#!/bin/bash\ni=0; while [ ! -f "%s" ] && [ $i -lt 600 ]; do sleep 0.2; i=$((i + 1)); done\ngit --git-dir "%s" update-ref "refs/heads/wip-run/%s" "$(git --git-dir "%s" rev-parse refs/mq-base/%s)"\n' "$N/late-go" "$N/root/repo.git" "$QRUN" "$N/root/repo.git" "$NK" > "$N/late-cmd.sh"
  if [ $QM = late ]; then N_NOWAIT=1 n_run "$QRUN" "fq-$QM.txt" shared "bash $N/late-cmd.sh"; else N_NOWAIT=1 n_run "$QRUN" "fq-$QM.txt" shared true; fi
  QRD="$N/root/run/$QRUN"
  if [ $QM = late ]; then wait_for "$QRD/child" '^[0-9]+ ' 300; track "$(cpid "$QRD/child")"; : > "$N/hook-on"; : > "$N/late-go"; wait_for "$QRD/log" 'command took' 300; fi
  wait_for "$QRD/capped" '^[0-9]+ [A-Z][a-z][a-z] ' 300
  track "$(cpid "$QRD/capped")"
  # (the hook must be hanging before it is taken away: `capped` is recorded when git starts, the hook runs a moment later)
  i=0; while ! hook_left "$HQF" && [ $i -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
  check "capped ended with its runner (Q3T 1, $QM): the hook of the refs deletion hangs while the run is stopped / killed" hook_left "$HQF"
  rm -f "$N/root/repo.git/hooks/reference-transaction"
  if [ $QM != kill ]; then env ACTION=stop ROOT="$N/root" RUN_ID="$QRUN" bash "$REMOTE_DIR/agent.sh" > "$N/stop-$QRUN.out" 2>&1
  else kill -KILL "$N_PID" 2>/dev/null; fi
  wait_for "$QRD/exit" '^[0-9]+$' 400
  # (a late stop, after the command `true` ended on its own with 0, keeps that 0 (Q4T L1); a stop before the command, or a killed runner, is 3)
  QWANT=3; [ $QM = late ] && QWANT=0
  check "capped ended with its runner (Q3T 1, $QM): the run is closed (exit $QWANT), no capped record and no hook process is left" bash -c "grep -qx $QWANT '$QRD/exit' && [ ! -e '$QRD/capped' ] && ! hook_left '$HQF'"
  [ $QM = kill ] && check "capped ended with its runner (Q3T 1, kill -9): the watcher's log says it ended the runner's git call on the refs" grep -q 'its git call on the refs was ended' "$QRD/log"
  find "$N/root/repo.git" -name '*.lock' -delete 2>/dev/null
done
N_NOWAIT=

# M1: two controllers drew one run id. The agent: a second `start` of the id with ANOTHER job is refused and never answers the first run's pid; the same job again answers that pid.
RBN="$(base64 < "$REMOTE_DIR/runner.sh" | tr -d '\n')"
a_job() {     # run id, commit: the job file text (the Q repo's worktree 't', a command that waits for its go file)
  cat <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$Q/root'
JOB_WORKTREE='t'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='per-run'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=(bash '$Q/cmd.sh' '$Q/mark-col' '$Q/go-col')
EOS
}
a_start() { env ACTION=start ROOT="$Q/root" RUN_ID="$1" RUNNER_B64="$RBN" JOB_B64="$(a_job "$1" "$2" | base64 | tr -d '\n')" bash "$REMOTE_DIR/agent.sh" 2>&1 | tail -1; }
COL=20261214-120000-c0de0001; DCOL="$(q_run $COL)"
q_push $COL "$SHA_A"
CA="$(a_start $COL "$SHA_A")"; track "${CA#RC-STARTED }"
wait_for "$Q/mark-col" '.' 300
q_push $COL "$SHA_B"      # the other controller's push of the same name: A has fetched, so only its job and its pid are at stake
CB="$(a_start $COL "$SHA_B")"
CA2="$(a_start $COL "$SHA_A")"
: > "$Q/go-col"
wait_for "$DCOL/exit" '^[0-9]+$' 300
check "collision (M1): the first start answers RC-STARTED <pid>, the second (another commit, one run id) RC-FAIL run id taken by another job, the first job's own retry the same pid ($CA | $CB | $CA2)" bash -c "case '$CA' in 'RC-STARTED '[0-9]*) ;; *) exit 1 ;; esac && [ '$CB' = 'RC-FAIL run id taken by another job' ] && [ '$CA2' = '$CA' ]"
check "collision (M1): A ends with exit 0 and its own tree and commit (TREE=ONE, HEAD=A); its job file still names A's commit; B was never run" bash -c "grep -qx 0 '$DCOL/exit' && grep -qx 'TREE=ONE' '$DCOL/log' && grep -qx 'HEAD=$SHA_A' '$DCOL/log' && grep -q \"JOB_COMMIT='$SHA_A'\" '$DCOL/job.sh' && ! grep -q 'TREE=TWO' '$DCOL/log'"
git --git-dir "$Q/root/repo.git" update-ref -d "refs/heads/wip-run/$COL" 2>/dev/null      # (the second controller's push: the leftover of a collision, the prune deletes it after a day)

# M2: a submodule the job lists whose ref is overwritten while the run is held before its fetch ends the run as infrastructure; the refs of the runs of 7 are gone, the base refs are kept
check "submodules (L6): the runners of 7 deleted their wipsub-run refs after the checkout, and kept refs/mq-base/<key of t>-<key of libs/sub>" bash -c "[ -z \"\$(git --git-dir '$M/root/repo.git' for-each-ref refs/heads/wipsub-run)\" ] && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)-$(sub_key_of libs/sub) && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)-$(sub_key_of libs/sub/inner) && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)"
SM=20261214-120100-5ab00001; DSM="$M/root/run/$SM"; mkdir -p "$DSM"
# (the first commit of libs/sub, which holds the nested gitlink: the later ones of 7 were made with `commit -a`, which dropped it)
git -C "$M/par" update-index --cacheinfo "160000,$SUB_SHA,libs/sub" && g -C "$M/par" commit -q -m par-nested
PAR_SHA="$(git -C "$M/par" rev-parse HEAD)"
git -C "$M/par" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wip-run/$SM"; push_subs "$SM" "$SUB_SHA"
cat > "$DSM/job.sh" <<EOS
JOB_RUN_ID='$SM'
JOB_ROOT='$M/root'
JOB_WORKTREE='sm'
JOB_REF='wip-run/$SM'
JOB_COMMIT='$PAR_SHA'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_TEST_HOLD_SYNC=1
JOB_SUBS+=($(sub_key_of libs/sub)=$SUB_SHA)
JOB_SUBS+=($(sub_key_of libs/sub/inner)=$INNER_SHA)
JOB_CMD=(bash -c 'echo ran > "$M/ran-sm"')
EOS
bash "$REMOTE_DIR/runner.sh" "$DSM" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$DSM/state" '^syncing$' 300
g -C "$M/inner" commit -q --allow-empty -m other
git -C "$M/inner" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wipsub-run/$SM/$(sub_key_of libs/sub/inner)"
touch "$DSM/sync-go"
wait_for "$DSM/exit" '^[0-9]+$' 300
m2_ok() { grep -qx 3 "$DSM/exit" && grep -q 'submodule libs/sub/inner: its ref holds' "$DSM/infra" && grep -q 'the run is not given what it was sent' "$DSM/infra" && [ ! -e "$M/ran-sm" ]; }
m2_ok || { echo "M2 diag: exit=$(cat "$DSM/exit" 2>/dev/null) infra=$(cat "$DSM/infra" 2>/dev/null)"; tail -n 8 "$DSM/log" 2>/dev/null; }
check "submodules (M2): the nested submodule's ref was overwritten before the fetch: exit 3, infrastructure with the reason, the command never ran" m2_ok
check "submodules (M2): and the run's refs are gone all the same" bash -c "[ -z \"\$(git --git-dir '$M/root/repo.git' for-each-ref refs/heads/wipsub-run refs/heads/wip-run)\" ]"

# L2: a runner killed (kill -9) before its checkout leaves its ref; its watcher deletes it before it writes the exit file
KH=20261214-120200-ca110001; DKH="$(q_run $KH)"
q_push $KH "$SHA_A"; q_job $KH "$SHA_A" shared "$Q/mark-kh" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $KH
wait_for "$DKH/state" '^syncing$' 300
check "killed run (L2): a held run is pushed and not yet fetched: its ref is in repo.git" bash -c "git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KH"
kill -9 "$(cut -d' ' -f1 "$DKH/pid")" 2>/dev/null
wait_for "$DKH/exit" '^[0-9]+$' 300
check "killed run (L2): the exit file says 3 and the watcher deleted the ref (before it wrote the exit file)" bash -c "grep -qx 3 '$DKH/exit' && ! git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KH"
check "killed run (L2): the runs killed in their command (section 8) have no ref left either (only the young run ref of the prune test stays)" [ -z "$(run_refs_left | grep -v 29990101-000000-beef)" ]

# the agent's `stop` of a run whose runner is gone deletes its refs too (a runner that died with no watcher left, or was ended by pid)
KS=20261214-120300-ca110002; DKS="$(q_run $KS)"
q_push $KS "$SHA_A"; mkdir -p "$DKS"; printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$DKS/pid"; : > "$DKS/claim"
env ACTION=stop ROOT="$Q/root" RUN_ID="$KS" bash "$REMOTE_DIR/agent.sh" > "$Q/stop-ks.out" 2>&1
check "stop (L2): a run whose runner is gone is closed as infrastructure and its ref is deleted" bash -c "grep -qx 3 '$DKS/exit' && ! git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KS"

# BASES: prune deletes the negotiation refs of a worktree that has no folder left, keeps those of a worktree with a folder (a per-run folder <key>@<n> counts for <key>, a foreign one too)
B="$ROOT_TMP/bases"; mkdir -p "$B/root/wt/perrun-wt-z@1" "$B/root/wt/kept-wt-z" "$B/root/lock/perrun-wt-z@1"
git init -q --bare "$B/root/repo.git"; git -C "$N/src" push -q -f "$B/root/repo.git" "HEAD:refs/heads/seed"
for rf in "$(sub_key_of gone-wt-z)" "$(sub_key_of gone-wt-z)-$(sub_key_of libs/sub)" "$(sub_key_of perrun-wt-z)" "$(sub_key_of kept-wt-z)"; do git --git-dir "$B/root/repo.git" update-ref "refs/mq-base/$rf" refs/heads/seed; done
printf 'repo=R1\npath=/p/gone\nclone=/c\nname=perrun-wt-z@1\n' > "$B/root/wt/perrun-wt-z@1/.mq-owner"
echo "$$ $(pstart_of $$)" > "$B/root/lock/perrun-wt-z@1/pid"
prune_bases() { env ACTION=prune ROOT="$B/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" bash "$REMOTE_DIR/agent.sh" 2>&1; }
prune_bases 0 > "$B/p0.out"
check "prune bases: without APPLY the 2 orphans are counted (BASES|2|stale) and nothing is deleted" bash -c "grep -qx 'BASES|2|stale' '$B/p0.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref refs/mq-base | wc -l | tr -d ' ')\" = 4 ]"
prune_bases 1 > "$B/p1.out"
check "prune bases: APPLY deletes the 2 orphans (BASES|2|deleted), keeps those of the worktrees with a folder; the per-run folder is locked by its own @1 lock and stays" bash -c "grep -qx 'BASES|2|deleted' '$B/p1.out' && grep -qE '^WT\|perrun-wt-z@1\|[0-9]+\|[0-9]+\|locked\|0\$' '$B/p1.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref refs/mq-base | wc -l | tr -d ' ')\" = 2 ] && [ -d '$B/root/wt/perrun-wt-z@1' ]"
rm -rf "$B/root/lock/perrun-wt-z@1"
prune_bases 1 > "$B/p2.out"
check "prune bases: without the lock the per-run folder is stale and goes, and its base ref goes with it in the same prune; the foreign folder's base stays" bash -c "grep -qE '^WT\|perrun-wt-z@1\|[0-9]+\|[0-9]+\|stale\|1\$' '$B/p2.out' && grep -qx 'BASES|1|deleted' '$B/p2.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref --format='%(refname)' refs/mq-base)\" = 'refs/mq-base/$(sub_key_of kept-wt-z)' ]"

# MBF2 (should fix): one ref that cannot be locked must not keep the others. A fresh `.lock` on one of two dead run refs and on one of two orphan bases: the other two are deleted and the
# report counts the refs gone (1 each, not the 2 listed); a `.lock` older than an hour (a killed `update-ref` left it) is removed and everything is deleted.
PL="$ROOT_TMP/prune-locks"; mkdir -p "$PL/root"; git init -q --bare "$PL/root/repo.git"
PLK1="$(sub_key_of pl-gone-1)"; PLK2="$(sub_key_of pl-gone-2)"; PLG="$PL/root/repo.git"
pl_seed() {     # the two dead run refs (a commit from 2020) and the two orphan bases
  local r
  for r in "$@"; do case "$r" in wip-run/*) git -C "$Q/src" push -q -f "$PLG" "$OLD_SHA:refs/heads/$r" ;; *) git --git-dir "$PLG" update-ref "refs/mq-base/$r" "$OLD_SHA" ;; esac; done
}
pl_prune() { env ACTION=prune ROOT="$PL/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" 2>&1; }
pl_left() { git --git-dir "$PLG" for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base | sed 's|refs/heads/wip-run/||; s|refs/mq-base/||' | sort | tr '\n' ' '; }
pl_seed wip-run/20200101-000000-d1 wip-run/20200101-000000-d2 "$PLK1" "$PLK2"
: > "$PLG/refs/heads/wip-run/20200101-000000-d1.lock"; : > "$PLG/refs/mq-base/$PLK1.lock"
pl_prune > "$PL/p1.out"
check "prune locks: a fresh lock on one of two dead run refs and on one of two orphan bases: the others are deleted and the report counts them (REFS|1|deleted, BASES|1|deleted; left: $(pl_left))" bash -c "grep -qx 'REFS|1|deleted' '$PL/p1.out' && grep -qx 'BASES|1|deleted' '$PL/p1.out' && [ \"\$(echo $(pl_left) | wc -w | tr -d ' ')\" = 2 ] && echo '$(pl_left)' | grep -q 20200101-000000-d1 && echo '$(pl_left)' | grep -q $PLK1 && [ -e '$PLG/refs/heads/wip-run/20200101-000000-d1.lock' ]"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$PLG/refs/heads/wip-run/20200101-000000-d1.lock" "$PLG/refs/mq-base/$PLK1.lock"
pl_seed wip-run/20200101-000000-d2 "$PLK2"
pl_prune > "$PL/p2.out"
check "prune locks: a lock older than an hour is removed and all are deleted (REFS|2|deleted, BASES|2|deleted; left: '$(pl_left)')" bash -c "grep -qx 'REFS|2|deleted' '$PL/p2.out' && grep -qx 'BASES|2|deleted' '$PL/p2.out' && [ -z \"$(pl_left)\" ] && [ -z \"\$(find '$PLG/refs' -name '*.lock')\" ]"

# QP: APPLY also runs `git gc --auto` in repo.git (bounded; a failure is a line, not an error); without APPLY no gc runs. The proof that git ran it is a pre-auto-gc hook (git calls it only when an
# auto gc is needed: gc.auto = 1 and more than one loose object in objects/17, which 3000 blobs make certain): it writes a marker and refuses the gc, so the repository stays as it was.
GC="$ROOT_TMP/prune-gc"; mkdir -p "$GC/root" "$GC/blobs"; git init -q --bare "$GC/root/repo.git"; GCG="$GC/root/repo.git"
for gn in $(seq 1 3000); do echo "gc blob $gn" > "$GC/blobs/b$gn.txt"; done
ls -d "$GC"/blobs/*.txt | git --git-dir "$GCG" hash-object -w --stdin-paths > /dev/null
git --git-dir "$GCG" config gc.auto 1
mkdir -p "$GCG/hooks"; printf '#!/bin/sh\necho ran > "%s"\ngit config pack.threads > "%s"\nexit 1\n' "$GC/gc-ran" "$GC/gc-threads" > "$GCG/hooks/pre-auto-gc"; chmod +x "$GCG/hooks/pre-auto-gc"
gc_prune() { env ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" TEST_PRUNE_NICE_FILE="$GC/nice" bash "$REMOTE_DIR/agent.sh" 2>&1; }
gc_prune 0 > "$GC/p0.out"
check "prune gc: without APPLY no git gc runs (no GC line, the hook did not run)" bash -c "! grep -q '^GC|' '$GC/p0.out' && [ ! -e '$GC/gc-ran' ] && grep -qx 'RC-OK pruned' '$GC/p0.out'"
gc_prune 1 > "$GC/p1.out"
check "prune gc: APPLY runs git gc --auto in repo.git (the pre-auto-gc hook ran) and reports GC|ok" bash -c "[ -e '$GC/gc-ran' ] && grep -qx 'GC|ok' '$GC/p1.out' && grep -qx 'RC-OK pruned' '$GC/p1.out'"
git --git-dir "$GCG" config gc.auto notanumber
gc_prune 1 > "$GC/p2.out"
check "prune gc: a git gc that fails is a line (GC|failed|exit N) and the prune still ends RC-OK" bash -c "grep -qE '^GC\|failed\|exit [0-9]+\$' '$GC/p2.out' && grep -qx 'RC-OK pruned' '$GC/p2.out'"

# Q7t S3 (load): the unattended prune runs beside jobs: the agent is niced (+10, `taskpolicy -b` too when there) and git packs with 2 threads (the hook reads the `-c` option through git's own environment).
# `renice -n 10` adds 10 to the nice the agent started with, which is this test's own (a CI runner starts its jobs at -10): the agent must be 10 above it, at most 20 (the highest nice)
GC_WANT=$(( $(ps -o nice= -p $$ | tr -d ' ') + 10 )); [ "$GC_WANT" -le 20 ] || GC_WANT=20
check "prune load (Q7t S3): the agent shell is niced by 10 or more during the prune (nice [$(cat "$GC/nice" 2>/dev/null)], wanted at least $GC_WANT) and gc ran with pack.threads=2 (hook saw [$(cat "$GC/gc-threads" 2>/dev/null)])" bash -c "[ \"\$(cat '$GC/nice')\" -ge $GC_WANT ] && [ \"\$(cat '$GC/gc-threads')\" = 2 ]"

# Q7t S1 (disk): a gc that was ended leaves objects/pack/tmp_pack_* (git removes it only after 2 weeks). Before gc the prune deletes the ones older than an hour (tmp_pack_*, tmp_idx_*, .tmp-*-pack*, objects/tmp_obj_*),
# never a younger one (a push in flight writes its own); without APPLY nothing is deleted. A disk with less free than the objects' size + 1 GB skips the gc (`GC|skipped|low disk`; the hook TEST_GC_FREE_MB is the reading).
mkdir -p "$GCG/objects/pack"
for f in pack/tmp_pack_old pack/tmp_idx_old pack/.tmp-1-pack-old tmp_obj_old pack/tmp_pack_new tmp_obj_new; do echo x > "$GCG/objects/$f"; done
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$GCG/objects/pack/tmp_pack_old" "$GCG/objects/pack/tmp_idx_old" "$GCG/objects/pack/.tmp-1-pack-old" "$GCG/objects/tmp_obj_old"
git --git-dir "$GCG" config gc.auto 1
gc_prune 0 > "$GC/p3.out"
check "prune temp (Q7t S1): without APPLY no temporary file is deleted" bash -c "[ -e '$GCG/objects/pack/tmp_pack_old' ] && [ -e '$GCG/objects/tmp_obj_old' ]"
gc_prune 1 > "$GC/p4.out"
check "prune temp (Q7t S1): APPLY deletes the temporary packs, indexes and objects older than an hour and keeps the younger ones" bash -c "[ ! -e '$GCG/objects/pack/tmp_pack_old' ] && [ ! -e '$GCG/objects/pack/tmp_idx_old' ] && [ ! -e '$GCG/objects/pack/.tmp-1-pack-old' ] && [ ! -e '$GCG/objects/tmp_obj_old' ] && [ -e '$GCG/objects/pack/tmp_pack_new' ] && [ -e '$GCG/objects/tmp_obj_new' ]"
rm -f "$GC/gc-ran"
env TEST_GC_FREE_MB=100 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p5.out" 2>&1
check "prune low disk (Q7t S1): 100 MB free is less than the objects + 1024 MB: GC|skipped|low disk, git gc did not run, the prune ends RC-OK" bash -c "grep -q '^GC|skipped|low disk' '$GC/p5.out' && [ ! -e '$GC/gc-ran' ] && grep -qx 'RC-OK pruned' '$GC/p5.out'"
env TEST_GC_FREE_MB=1000000 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p6.out" 2>&1
check "prune low disk (Q7t S1): plenty free: gc runs again (GC|ok, the hook ran)" bash -c "grep -qx 'GC|ok' '$GC/p6.out' && [ -e '$GC/gc-ran' ]"

# Q7t N6 (gc bound). A pre-auto-gc hook that never ends: the gc is ended after what the caller's timeout leaves (MQ_CALL_SEC 20: 20 - 10 - the shell's seconds), `GC|failed|ended after N s`, and the hook's
# process is gone (the group is ended); with 5 s nothing is left: `GC|skipped|no time left in this call`.
HZG="$GC/hook-gc.pids"; rm -f "$HZG"
printf '#!/bin/sh\necho $$ >> "%s"\nexec sleep 900\n' "$HZG" > "$GCG/hooks/pre-auto-gc"
GCT0=$SECONDS
env MQ_CALL_SEC=20 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7.out" 2>&1
GCT1=$((SECONDS - GCT0))
check "prune gc bound (Q7t N6): a hook that never ends and a 20 s caller: GC|failed|ended after N s, the hook's process is gone, the prune ends RC-OK" bash -c "grep -qE '^GC\|failed\|ended after [0-9]+ s\$' '$GC/p7.out' && grep -qx 'RC-OK pruned' '$GC/p7.out' && ! hook_left '$HZG'"
# Q8t 1: the bound is wall time: the whole agent call ends within the caller's 20 s (it was a count of 0.1 s ticks: under `taskpolicy -b` 20 nominal seconds took 54)
check "prune gc bound (Q8t 1): the agent's wall time ($GCT1 s) is at most the caller's MQ_CALL_SEC (20)" [ "$GCT1" -le 20 ]
# ... and the size walk's time is not the gc's: the walk is delayed 6 s (hook) in a 25 s caller, so the gc gets 25 - 10 - the call's seconds - 6 = 9 at most (not 15)
GCW0=$SECONDS
env TEST_GC_WALK_SLEEP=6 MQ_CALL_SEC=25 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7w.out" 2>&1
GCW1=$((SECONDS - GCW0))
GCWN="$(sed -n 's/^GC|failed|ended after \([0-9]*\) s$/\1/p' "$GC/p7w.out")"
check "prune gc bound (Q8t 1): the gc's bound is computed after the size walk (a walk of 6 s in a 25 s call: ended after [$GCWN] s, 9 at most; wall $GCW1 s, at most 25)" bash -c "[ -n '$GCWN' ] && [ '$GCWN' -le 9 ] && [ '$GCW1' -le 25 ] && grep -qx 'RC-OK pruned' '$GC/p7w.out' && ! hook_left '$HZG'"
env MQ_CALL_SEC=5 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p8.out" 2>&1
check "prune gc bound (Q7t N6): a 5 s caller leaves nothing for the gc: GC|skipped|no time left in this call (no hook process)" bash -c "grep -qx 'GC|skipped|no time left in this call' '$GC/p8.out' && ! hook_left '$HZG'"
# Q9t 1: the bounds do not follow the wall clock ($SECONDS does in bash: the hook steps it by 30 s once, while the gc runs; the third case has no perl: the fallback). A 16 s caller leaves 16 - 10 - the shell's
# seconds = 5 or 6 s: the gc ends after that, not at once (forward step) and not later (backward step): its wall time stays within 16 - 10 (+2 s of the start and the ends) and is not under N - 1.
for st in -30 30 0; do
  GCS0=$SECONDS
  env TEST_SECONDS_STEP=$st TEST_NO_PERL=$([ "$st" = 0 ] && echo 1) MQ_CALL_SEC=16 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7s.out" 2>&1
  GCS1=$((SECONDS - GCS0))
  GCSN="$(sed -n 's/^GC|failed|ended after \([0-9]*\) s$/\1/p' "$GC/p7s.out")"
  check "prune gc bound (Q9t 1): a clock step of [$st] s: the gc ended after [$GCSN] s (4 to 6), the wall time $GCS1 s is within 8 and not under N-1, the hook's process is gone" bash -c "[ -n '$GCSN' ] && [ '$GCSN' -ge 4 ] && [ '$GCSN' -le 6 ] && [ '$GCS1' -le 8 ] && [ '$GCS1' -ge \$(( $GCSN - 1 )) ] && grep -qx 'RC-OK pruned' '$GC/p7s.out' && ! hook_left '$HZG'"
done
# Q9t 4: free space that cannot be read (the hook) is no licence to gc unchecked: GC|skipped|free space unreadable, the hook (a gc that never ends) did not run
env TEST_GC_FREE_MB=none MQ_CALL_SEC=20 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7n.out" 2>&1
check "prune free space unreadable (Q9t 4): GC|skipped|free space unreadable, the gc did not run (no hook process), the prune ends RC-OK" bash -c "grep -qx 'GC|skipped|free space unreadable' '$GC/p7n.out' && grep -qx 'RC-OK pruned' '$GC/p7n.out' && ! hook_left '$HZG'"

# Q8t 2: the lock files a killed gc left (gc.pid.lock, objects/info/commit-graph.lock, objects/info/commit-graphs/*.lock, objects/pack/multi-pack-index.lock) are swept when older than an hour, never a
# younger one. The hook lets the gc go on (exit 0), so a stale gc.pid.lock would make it fail with 128 (git dies on a lock file that exists). The gc packs the blobs: the last case that needs them.
rm -f "$GC/gc-ran"
printf '#!/bin/sh\necho ran > "%s"\nexit 0\n' "$GC/gc-ran" > "$GCG/hooks/pre-auto-gc"
mkdir -p "$GCG/objects/info/commit-graphs"
for f in gc.pid.lock objects/info/commit-graph.lock objects/info/commit-graphs/graph-old.lock objects/pack/multi-pack-index.lock; do echo x > "$GCG/$f"; touch -t "$(date -v-2H +%Y%m%d%H%M)" "$GCG/$f"; done
gc_prune 1 > "$GC/p9.out"
check "prune gc locks (Q8t 2): aged gc.pid.lock, commit-graph.lock, commit-graphs/*.lock and multi-pack-index.lock are swept, the hook ran and the gc is GC|ok ($(grep '^GC|' "$GC/p9.out" | tr '\n' ' '))" bash -c "[ -e '$GC/gc-ran' ] && grep -qx 'GC|ok' '$GC/p9.out' && [ ! -e '$GCG/gc.pid.lock' ] && [ ! -e '$GCG/objects/info/commit-graph.lock' ] && [ ! -e '$GCG/objects/info/commit-graphs/graph-old.lock' ] && [ ! -e '$GCG/objects/pack/multi-pack-index.lock' ]"
for gn in $(seq 1 3000); do echo "gc blob again $gn" > "$GC/blobs/c$gn.txt"; done
ls -d "$GC"/blobs/c*.txt | git --git-dir "$GCG" hash-object -w --stdin-paths > /dev/null
echo x > "$GCG/gc.pid.lock"
gc_prune 1 > "$GC/p10.out"
check "prune gc locks (Q8t 2): a young gc.pid.lock stays (git refuses the gc: GC|failed|exit N, the prune ends RC-OK) ($(grep '^GC|' "$GC/p10.out" | tr '\n' ' '))" bash -c "[ -e '$GCG/gc.pid.lock' ] && grep -qE '^GC\|failed\|exit [0-9]+\$' '$GC/p10.out' && grep -qx 'RC-OK pruned' '$GC/p10.out'"
rm -f "$GCG/gc.pid.lock" "$GCG/hooks/pre-auto-gc"; git --git-dir "$GCG" config --unset gc.auto

# Q7t N2 (base of a leased run). A run that holds a lease whose worktree folder is not made yet keeps its negotiation ref (refs/mq-base/<key>); an unleased orphan goes.
N2="$ROOT_TMP/q7t-n2"; mkdir -p "$N2/root/wt" "$N2/root/lock"; git init -q --bare "$N2/root/repo.git"; N2G="$N2/root/repo.git"
git -C "$Q/src" push -q "$N2G" HEAD:refs/heads/seed 2>/dev/null; N2SHA="$(git --git-dir "$N2G" rev-parse refs/heads/seed)"
N2K="$(sub_key_of leased-wt-q7t)"; N2O="$(sub_key_of orphan-wt-q7t)"
git --git-dir "$N2G" update-ref "refs/mq-base/$N2K" "$N2SHA"; git --git-dir "$N2G" update-ref "refs/mq-base/$N2O" "$N2SHA"
env ACTION=prune ROOT="$N2/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c LEASED=leased-wt-q7t APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$N2/p1.out" 2>&1
check "prune bases (Q7t N2): LEASED names a worktree with no folder: its base stays, the unleased orphan's goes (BASES|1|deleted)" bash -c "grep -qx 'BASES|1|deleted' '$N2/p1.out' && git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2K' > /dev/null && ! git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2O' > /dev/null"
env ACTION=prune ROOT="$N2/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c LEASED= APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$N2/p2.out" 2>&1
check "prune bases (Q7t N2): without the lease the base goes (BASES|1|deleted)" bash -c "grep -qx 'BASES|1|deleted' '$N2/p2.out' && ! git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2K' > /dev/null"

# ---- 14. Q7T: the final release audit of the transport (area 1): no stall, no crash path ----
# 14a (1). A sync call that hangs (the hook's `sleep` of 60 s is a sync call: its own `sync` file and group) with nobody polling: the heartbeat loop ends it (the run used to sit in `syncing`
# with its lock and slot held until the call ended by itself). The poll limit is 5 s; the run ends with exit 3 and the reason "no poller", far before the 60 s.
RZ1=20261215-120000-ee01; RDZ1="$W/root/run/$RZ1"; Z0=$SECONDS
start_with "$RZ1" z1 "bash -c 'echo ran > $W/z1-ran'" "$(printf 'JOB_POLL_LIMIT=5\nJOB_TEST_DELAY_IN_SYNC_MS=60000')"
wait_for "$RDZ1/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
SLZ1="$(cpid "$RDZ1/sync")"; RPZ1="$(cut -d' ' -f1 "$RDZ1/pid")"; track "$SLZ1" "$RPZ1"
wait_for "$RDZ1/exit" '^[0-9]+$' 300
Z1ELAPSED=$((SECONDS - Z0))
check "sync, no poller (Q7T 1): the run ends with exit 3 and the reason 'no poller', long before the hung call would have ended ($Z1ELAPSED s)" bash -c "[ \"\$(cat '$RDZ1/exit')\" = 3 ] && grep -q 'no poller' '$RDZ1/infra' && [ $Z1ELAPSED -lt 45 ] && [ ! -e '$W/z1-ran' ]"
check "sync, no poller (Q7T 1): the hook's sleep is gone, no sync file, the worktree lock and the slot are freed" bash -c "! kill -0 $SLZ1 2>/dev/null && [ ! -e '$RDZ1/sync' ] && [ ! -d '$W/root/lock/z1' ] && ! grep -qs '^$RPZ1 ' '$W'/root/slot/*/pid"

# 14b (9). A step of the machine's clock is not "nobody polls": the runner reads the age of the poll stamp on its own clock that only goes forward, from the moment the stamp changed.
# The run is followed by a poller made by hand until its command runs; then the stamp is set 2 hours back (what a clock that stepped 2 hours forward looks like to the file): the stamp
# CHANGED, so it counts as a poll, and the run ends only after the limit (8 s) has passed without another change (the old age, 2 h, ended it within one loop, 2 s).
RZ9=20261215-120001-ee02; RDZ9="$W/root/run/$RZ9"; GOZ9="$W/go-z9"
start_with "$RZ9" z9 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 600 ]; do sleep 0.2; i=\$((i + 1)); done' x '$GOZ9'" "$(printf 'JOB_POLL_LIMIT=8\nJOB_IDLE_SECONDS=0')"
i=0; while [ ! -f "$RDZ9/child" ] && [ $i -lt 300 ]; do date +%s > "$RDZ9/polled"; sleep 0.2; i=$((i + 1)); done
track "$(cpid "$RDZ9/child")"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$RDZ9/polled"; Z9=$SECONDS
wait_for "$RDZ9/exit" '^[0-9]+$' 300
Z9ELAPSED=$((SECONDS - Z9))
check "clock step (Q7T 9): a poll stamp that jumped 2 h back is a poll: the run is ended for no poller only after the limit, not within one loop ($Z9ELAPSED s)" bash -c "[ \"\$(cat '$RDZ9/exit')\" = 3 ] && grep -q 'no poller' '$RDZ9/infra' && [ $Z9ELAPSED -ge 5 ] && [ $Z9ELAPSED -lt 45 ]"

# 14c (2). A `packed-refs.lock` that a killed git left (an hour old or more) stopped every delete of a ref for ever, and the prune did not clear it. A fresh one stays (a live git may hold it).
PK="$ROOT_TMP/q7t-pk"; mkdir -p "$PK/root/run"; git init -q --bare "$PK/root/repo.git"; PKG="$PK/root/repo.git"
pk_seed() { local r; for r in "$@"; do git -C "$Q/src" push -q -f "$PKG" "$OLD_SHA:refs/heads/$r"; done; }
pk_prune() { env ACTION=prune ROOT="$PK/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" 2>&1; }
pk_left() { git --git-dir "$PKG" for-each-ref --format='%(refname)' refs/heads/wip-run | wc -l | tr -d ' '; }
OLD2H="$(date -v-2H +%Y%m%d%H%M)"
pk_seed wip-run/20200101-000000-e1 wip-run/20200101-000000-e2
: > "$PKG/packed-refs.lock"; touch -t "$OLD2H" "$PKG/packed-refs.lock"
pk_prune > "$PK/p1.out"
check "packed-refs.lock (Q7T 2): two refs older than 24 h and a 2 h old lock: prune deletes both (REFS|2|deleted) and the lock is gone" bash -c "grep -qx 'REFS|2|deleted' '$PK/p1.out' && [ ! -e '$PKG/packed-refs.lock' ] && [ \"\$(git --git-dir '$PKG' for-each-ref refs/heads/wip-run | wc -l | tr -d ' ')\" = 0 ]"
pk_seed wip-run/20200101-000000-e1 wip-run/20200101-000000-e2
: > "$PKG/packed-refs.lock"
pk_prune > "$PK/p2.out"
check "packed-refs.lock (Q7T 2): a fresh lock stays (a live git may hold it): nothing is deleted (REFS|0|deleted), the refs are still there" bash -c "grep -qx 'REFS|0|deleted' '$PK/p2.out' && [ -e '$PKG/packed-refs.lock' ] && [ \"\$(git --git-dir '$PKG' for-each-ref refs/heads/wip-run | wc -l | tr -d ' ')\" = 2 ]"
touch -t "$OLD2H" "$PKG/packed-refs.lock"
# the agent's `stop` of a run whose runner is gone deletes the run's ref through the same sweep
KZ=20261215-120002-ee03; DKZ="$PK/root/run/$KZ"; mkdir -p "$DKZ"; printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$DKZ/pid"; : > "$DKZ/claim"
git -C "$Q/src" push -q -f "$PKG" "$OLD_SHA:refs/heads/wip-run/$KZ"
env ACTION=stop ROOT="$PK/root" RUN_ID="$KZ" bash "$REMOTE_DIR/agent.sh" > "$PK/stop.out" 2>&1
check "packed-refs.lock (Q7T 2): stop of a dead run with a 2 h old lock: closed (exit 3), its ref deleted, the lock gone" bash -c "grep -qx 3 '$DKZ/exit' && ! git --git-dir '$PKG' rev-parse -q --verify refs/heads/wip-run/$KZ && [ ! -e '$PKG/packed-refs.lock' ]"
# the runner's own deletion of its refs sweeps it too
RZ2=20261215-120007-ee08; mkdir -p "$PK/root/run/$RZ2"; : > "$PKG/packed-refs.lock"; touch -t "$OLD2H" "$PKG/packed-refs.lock"
git -C "$Q/src" push -q -f "$PKG" "$OLD_SHA:refs/heads/wip-run/$RZ2"
write_job "$RZ2" z2 "true"; sed "s|^JOB_ROOT=.*|JOB_ROOT='$PK/root'|; s|^JOB_REF=.*|JOB_REF='wip-run/$RZ2'|; s|^JOB_COMMIT=.*|JOB_COMMIT='$OLD_SHA'|" "$W/job-$RZ2.sh" > "$PK/root/run/$RZ2/job.sh"
bash "$REMOTE_DIR/runner.sh" "$PK/root/run/$RZ2" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$PK/root/run/$RZ2/exit" '^[0-9]+$' 300
check "packed-refs.lock (Q7T 2): the runner deletes its own ref past a 2 h old lock and says it removed it (exit 0)" bash -c "grep -qx 0 '$PK/root/run/$RZ2/exit' && ! git --git-dir '$PKG' rev-parse -q --verify refs/heads/wip-run/$RZ2 && [ ! -e '$PKG/packed-refs.lock' ] && grep -q 'removed a stale .*packed-refs.lock' '$PK/root/run/$RZ2/log'"

# 14d (3). A `reference-transaction` hook that never ends for the delete of a run ref: the agent's `stop` of a dead run and the `prepare` that closes an old dead run end within the bound
# (30 s for the batch, 20 s for the first ref alone), the run's exit file is written, and no hook process is left. (Before, the call was ended by its watchdog before it closed the run.)
HB="$ROOT_TMP/q7t-hook"; mkdir -p "$HB/s/run" "$HB/p/run"; HZ="$HB/hook.pids"; rm -f "$HZ"
for hr in s p; do
  git init -q --bare "$HB/$hr/repo.git"; mkdir -p "$HB/$hr/repo.git/hooks"
  cat > "$HB/$hr/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if grep -q ' 0\{40\} refs/heads/wip-run/'; then echo \$\$ >> "$HZ"; exec sleep 900; fi
exit 0
EOS
  chmod +x "$HB/$hr/repo.git/hooks/reference-transaction"
done
HS=20261215-120003-ee04; HP=20261215-120004-ee05
git -C "$Q/src" push -q -f "$HB/s/repo.git" "$SHA_A:refs/heads/wip-run/$HS"; git -C "$Q/src" push -q -f "$HB/p/repo.git" "$SHA_A:refs/heads/wip-run/$HP"
mkdir -p "$HB/s/run/$HS" "$HB/p/run/$HP"
printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$HB/s/run/$HS/pid"; : > "$HB/s/run/$HS/claim"
printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$HB/p/run/$HP/pid"; : > "$HB/p/run/$HP/log"; echo 1 > "$HB/p/run/$HP/heartbeat"; touch -t "$(date -v-2H +%Y%m%d%H%M)" "$HB/p/run/$HP/heartbeat"
( s=$SECONDS; env ACTION=stop ROOT="$HB/s" RUN_ID="$HS" bash "$REMOTE_DIR/agent.sh" > "$HB/s.out" 2>&1; echo $((SECONDS - s)) > "$HB/s.time" ) &
track "$!"
( s=$SECONDS; env ACTION=prepare ROOT="$HB/p" bash "$REMOTE_DIR/agent.sh" > "$HB/p.out" 2>&1; echo $((SECONDS - s)) > "$HB/p.time" ) &
track "$!"
wait_for "$HB/s.time" '^[0-9]+$' 500; wait_for "$HB/p.time" '^[0-9]+$' 500
check "hung ref hook (Q7T 3): the stop of a dead run answers RC-STOPPED within the bound ($(cat "$HB/s.time" 2>/dev/null) s) and has written its exit (3)" bash -c "grep -q '^RC-STOPPED' '$HB/s.out' && grep -qx 3 '$HB/s/run/$HS/exit' && [ \"\$(cat '$HB/s.time')\" -lt 75 ]"
check "hung ref hook (Q7T 3): the prepare closes the old dead run within the bound ($(cat "$HB/p.time" 2>/dev/null) s): exit 3, RC-OK" bash -c "grep -q '^RC-OK' '$HB/p.out' && grep -qx 3 '$HB/p/run/$HP/exit' && [ \"\$(cat '$HB/p.time')\" -lt 75 ]"
check "hung ref hook (Q7T 3): the hook ran and no hook process is left" bash -c "[ -s '$HZ' ] && ! hook_left '$HZ'"

# 14e (6). A dead run's locks go only while they carry the runner's whole name, `<pid> <start>`: a lock a stranger took over with the same pid and another start is kept.
KL=20261215-120005-ee06; DKL="$W/root/run/$KL"; mkdir -p "$DKL" "$W/root/lock/zk-a" "$W/root/lock/zk-b"
printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$DKL/pid"; : > "$DKL/claim"
printf '%s Mon Jan  1 00:00:00 2001\n' "$DEADPID" > "$W/root/lock/zk-a/pid"
printf '%s Tue Feb  2 00:00:00 2002\n' "$DEADPID" > "$W/root/lock/zk-b/pid"
printf '%s\n%s\n' "$W/root/lock/zk-a" "$W/root/lock/zk-b" > "$DKL/held"
env ACTION=stop ROOT="$W/root" RUN_ID="$KL" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$KL.out" 2>&1
check "locks of a dead run (Q7T 6): the lock with the runner's pid and start is freed, the one with the same pid and another start is kept (exit 3)" bash -c "grep -qx 3 '$DKL/exit' && [ ! -d '$W/root/lock/zk-a' ] && [ -d '$W/root/lock/zk-b' ]"
rm -rf "$W/root/lock/zk-b"

# 14f (10). A `start` killed in the middle of the write of the job file leaves no torn `job.sh` (a temp file and a rename: the temp stays, the job file is not there), and the retried start,
# once the dead start's claim is older than 30 s, takes the claim and starts the run.
RT10=20261215-120006-ee07; RDT="$W/root/run/$RT10"
write_job "$RT10" t10 "true"
env ACTION=start ROOT="$W/root" RUN_ID="$RT10" RUNNER_B64="$(b64 "$REMOTE_DIR/runner.sh")" JOB_B64="$(b64 "$W/job-$RT10.sh")" TEST_DIE_BEFORE_JOB_RENAME=1 bash "$REMOTE_DIR/agent.sh" > "$W/start-torn.out" 2>&1
check "torn job file (Q7T 10): the killed start left no job.sh, only the temp file, and its claim" bash -c "[ ! -e '$RDT/job.sh' ] && [ -s '$RDT/job.sh.tmp' ] && [ -d '$RDT/claim' ]"
touch -t "$(date -v-2M +%Y%m%d%H%M.%S)" "$RDT/claim"
start_run "$RT10" "$REMOTE_DIR/runner.sh" > "$W/start-retry.out" 2>&1
track "$(sed -n 's/^RC-STARTED //p' "$W/start-retry.out")"
wait_for "$RDT/exit" '^[0-9]+$' 300
check "torn job file (Q7T 10): the retried start answers RC-STARTED, writes the whole job file (no temp left) and the run ends with exit 0" bash -c "grep -q '^RC-STARTED [0-9]' '$W/start-retry.out' && cmp -s '$W/job-$RT10.sh' '$RDT/job.sh' && [ ! -e '$RDT/job.sh.tmp' ] && grep -qx 0 '$RDT/exit'"

# 14g (12). A lock folder with no pid file whose time lies in the future (the clock stepped back) is old, not a grace that grows with the step: prune takes it over and deletes the stale folder.
LG="$ROOT_TMP/q7t-lock"; mkdir -p "$LG/root/wt/lg-stale" "$LG/root/lock/lg-stale"
printf 'repo=R1\npath=/p/gone\nclone=/c\nname=lg-stale\n' > "$LG/root/wt/lg-stale/.mq-owner"
touch -t "$(date -v+3H +%Y%m%d%H%M)" "$LG/root/lock/lg-stale"
env ACTION=prune ROOT="$LG/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$LG/p.out" 2>&1
check "clock step back (Q7T 12): a pid-less lock folder dated 3 h ahead does not hold the stale worktree: it is deleted" bash -c "grep -qE '^WT\|lg-stale\|[0-9]+\|[0-9]+\|stale\|1\$' '$LG/p.out' && [ ! -d '$LG/root/wt/lg-stale' ]"

# 14h (11). The agent's `stop` waits for a runner that answers TERM for as long as the runner may need: its `finish` deletes the run's refs, and a hook that never ends costs it 20 s on top
# of the rest. Here the run sits in `syncing` (the hook's sleep is its sync call) and the delete of its ref hangs: the stop must see the runner's own end (infra `stopped by -Stop`, no
# "did not answer" line), not kill the runner by pid after 20 s.
HB11="$ROOT_TMP/q7t-stopwait"; mkdir -p "$HB11/root/run"; HZ2="$HB11/hook.pids"; rm -f "$HZ2"
git init -q --bare "$HB11/root/repo.git"; git -C "$W/src" push -q "$HB11/root/repo.git" HEAD:refs/heads/wip/t
mkdir -p "$HB11/root/repo.git/hooks"
cat > "$HB11/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if grep -q ' 0\{40\} refs/heads/wip-run/'; then echo \$\$ >> "$HZ2"; exec sleep 900; fi
exit 0
EOS
chmod +x "$HB11/root/repo.git/hooks/reference-transaction"
RS11=20261215-120008-ee09; RDS11="$HB11/root/run/$RS11"
git -C "$W/src" push -q "$HB11/root/repo.git" "HEAD:refs/heads/wip-run/$RS11"
CUR_ROOT="$HB11/root"
start_with "$RS11" s11 "bash -c 'echo ran > $HB11/ran'" "JOB_TEST_DELAY_IN_SYNC_MS=120000"
wait_for "$RDS11/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
track "$(cpid "$RDS11/sync")" "$(cut -d' ' -f1 "$RDS11/pid")"
env ACTION=stop ROOT="$HB11/root" RUN_ID="$RS11" bash "$REMOTE_DIR/agent.sh" > "$HB11/stop.out" 2>&1
CUR_ROOT=
check "stop wait (Q7T 11): a runner whose refs deletion hangs 20 s ends the run itself before the stop gives up (RC-STOPPED, infra 'stopped by -Stop', not killed by pid)" bash -c "grep -q '^RC-STOPPED' '$HB11/stop.out' && grep -qx 3 '$RDS11/exit' && [ \"\$(cat '$RDS11/infra')\" = 'stopped by -Stop' ] && ! grep -q 'did not answer -Stop' '$RDS11/log' && [ ! -e '$HB11/ran' ]"
check "stop wait (Q7T 11): its ref was deleted or left to the prune, and no hook process is left" bash -c "! hook_left '$HZ2'"

# ---- 15. Q2T: the round-2 audit of the transport and the runners ----
# 15a (Low 1). A REAL git call hangs in the sync (a `reference-transaction` hook in the worktree that never ends) and the poller polls during the hang, then goes away: the heartbeat loop ends
# the call for nobody polling, and the run says `no poller`. The main flow's own poll age had restarted at each poll that came during the hang, so the failed fetch read "runner error: git fetch failed".
NP="$ROOT_TMP/q2t-np"; mkdir -p "$NP/root/run" "$NP/root/wt"; HZ3="$NP/hook.pids"; rm -f "$HZ3"
git init -q --bare "$NP/root/repo.git"; git -C "$W/src" push -q "$NP/root/repo.git" HEAD:refs/heads/wip/t
git init -q "$NP/root/wt/np1"; git -C "$NP/root/wt/np1" remote add origin "$NP/root/repo.git"
cat > "$NP/root/wt/np1/.git/hooks/reference-transaction" <<EOS
#!/bin/bash
echo \$\$ >> "$HZ3"
touch "$NP/hook-ran"
exec sleep 900
EOS
chmod +x "$NP/root/wt/np1/.git/hooks/reference-transaction"
RNP=20261215-130000-f101; RDNP="$NP/root/run/$RNP"
CUR_ROOT="$NP/root"
start_with "$RNP" np1 "bash -c 'echo ran > $NP/ran'" "$(printf 'JOB_POLL_LIMIT=8\nJOB_IDLE_SECONDS=0')"
CUR_ROOT=
i=0; while [ ! -f "$NP/hook-ran" ] && [ $i -lt 300 ]; do date +%s > "$RDNP/polled"; sleep 0.5; i=$((i + 1)); done
date +%s > "$RDNP/polled"; sleep 1.2; date +%s > "$RDNP/polled"; sleep 1.2; date +%s > "$RDNP/polled"
wait_for "$RDNP/exit" '^[0-9]+$' 300
check "sync, no poller, polls during the hang (Q2T 1): the fetch hung in git itself, and the run ends with exit 3 and the reason 'no poller', not 'runner error: git fetch failed'" bash -c "[ -f '$NP/hook-ran' ] && [ \"\$(cat '$RDNP/exit')\" = 3 ] && grep -q '^no poller' '$RDNP/infra' && ! grep -q 'runner error' '$RDNP/infra' '$RDNP/log' && [ ! -e '$NP/ran' ]"
check "sync, no poller, polls during the hang (Q2T 1): the hook's process is gone" bash -c "[ -s '$HZ3' ] && ! hook_left '$HZ3'"

# 15b (Low 2). One reading of the monotonic clock that fails (a `perl` that did not answer) is not the wall clock: the run is polled all the time and must not end for "no poller" (the wall
# clock's seconds against the monotonic ones made the age huge). The hook fails the first reading after the command started.
RMO=20261215-130001-f102; RDMO="$W/root/run/$RMO"; GOMO="$W/go-mo"
start_with "$RMO" mo1 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 600 ]; do sleep 0.2; i=\$((i + 1)); done' x '$GOMO'" "$(printf 'JOB_POLL_LIMIT=8\nJOB_IDLE_SECONDS=0\nJOB_TEST_MONO_FAIL_ONCE=poll')"
i=0; while [ ! -d "$RDMO/mono-failed" ] && [ $i -lt 600 ]; do date +%s > "$RDMO/polled"; sleep 0.5; i=$((i + 1)); done
track "$(cpid "$RDMO/child")"
i=0; while [ $i -lt 12 ]; do date +%s > "$RDMO/polled"; sleep 0.5; i=$((i + 1)); done      # two heartbeat loops and more after the failed reading, polled throughout
check "poll clock (Q2T 2): the reading that failed once (the hook names poll_tick, the only reader it fails) was the poll clock's, the run is polled, and it lives (no nopoller file)" bash -c "[ -d '$RDMO/mono-failed' ] && [ ! -e '$RDMO/nopoller' ] && [ ! -e '$RDMO/exit' ]"
: > "$GOMO"
wait_for "$RDMO/exit" '^[0-9]+$' 300
check "poll clock (Q2T 2): the run ends with its own exit 0" bash -c "grep -qx 0 '$RDMO/exit' && [ ! -e '$RDMO/nopoller' ]"

# 15b2 (Q10t M2). The watcher's limits are time that passed, not the wall clock: the machine's clock steps 700 s forward (a `date` stub in front of PATH adds it once the trigger file exists; the runner's own
# readings of its limits go through perl's monotonic clock) while a command that uses no CPU runs under a hang rule of 600 s: it was ended as `hung` (124, never retried) at the next tick.
mkdir -p "$W/stubdate"
cat > "$W/stubdate/date" <<EOS
#!/bin/bash
if [ "\$*" = '+%s' ] && [ -f "$W/date-step" ]; then echo \$(( \$(/bin/date +%s) + 700 )); else exec /bin/date "\$@"; fi
EOS
chmod +x "$W/stubdate/date"
RDS=20261216-040103-f1a3; RDDS="$W/root/run/$RDS"
START_PATH="$W/stubdate"; start_with "$RDS" ds1 "bash -c 'sleep 12 # clockstep-$TAG'" "$(printf 'JOB_IDLE_SECONDS=600\nJOB_LIMIT=300')"; START_PATH=
wait_for "$RDDS/usage" 'run_sec=' 300
: > "$W/date-step"
wait_for "$RDDS/exit" '^[0-9]+$' 300
check "watcher clock (Q10t M2): the wall clock stepped 700 s forward under a 600 s hang rule and a 300 s limit: the run ends with its own exit 0 (exit $(val "$RDDS/exit"); no hung ($(val "$RDDS/hung")), no limit ($(val "$RDDS/limit")))" bash -c "grep -qx 0 '$RDDS/exit' && [ ! -e '$RDDS/hung' ] && [ ! -e '$RDDS/limit' ] && [ ! -e '$RDDS/nopoller' ]"
# Q11t 4: the command's own seconds (the usage's final run_sec, 'command took') are on the same clock: 700 s of the wall clock inside a 12 s command are not part of them
DS_RUNSEC="$(ufig "$RDDS/usage" run_sec)"
check "watcher clock (Q11t 4): the same step does not reach the final run_sec ($DS_RUNSEC; a 12 s command: 11 to 14)" bash -c "[ -n '$DS_RUNSEC' ] && [ '$DS_RUNSEC' -ge 11 ] && [ '$DS_RUNSEC' -le 14 ] && grep -qE '^remote: command took (11|12|13|14) s, exit 0\$' '$RDDS/log'"
rm -f "$W/date-step"

# 15c (Low 3). The 30 s takeover of a dead start's claim must not take a LIVE start's claim: `claim/owner` holds the claiming call's `<pid> <start>`. A claim older than 30 s whose owner lives stays
# (the start answers that the claim is another's; the `stop` file ends its wait at once); the same claim with a dead owner is taken over and the run starts and ends with exit 0.
RCL=20261215-130002-f103; RDCL="$W/root/run/$RCL"; mkdir -p "$RDCL/claim"
sleep 603 & COWN=$!; track "$COWN"
printf '%s %s\n' "$COWN" "$(pstart_of "$COWN")" > "$RDCL/claim/owner"
touch -t "$(date -v-2M +%Y%m%d%H%M.%S)" "$RDCL/claim"; echo stop > "$RDCL/stop"
write_job "$RCL" cl1 "true"
start_run "$RCL" "$REMOTE_DIR/runner.sh" > "$W/start-live-claim.out" 2>&1
check "live claim owner (Q2T 3): a claim older than 30 s whose owner lives is not taken over (RC-FAIL ... claimed by an earlier start, owner file and claim stay, no job file)" bash -c "grep -q '^RC-FAIL this run id was claimed' '$W/start-live-claim.out' && ! grep -q RC-STARTED '$W/start-live-claim.out' && [ -f '$RDCL/claim/owner' ] && [ ! -e '$RDCL/job.sh' ]"
RCD=20261215-130003-f104; RDCD="$W/root/run/$RCD"; mkdir -p "$RDCD/claim"
printf '%s %s\n' "$DEADPID" "Mon Jan  1 00:00:00 2001" > "$RDCD/claim/owner"; touch -t "$(date -v-2M +%Y%m%d%H%M.%S)" "$RDCD/claim"
write_job "$RCD" cd1 "true"
start_run "$RCD" "$REMOTE_DIR/runner.sh" > "$W/start-dead-claim.out" 2>&1
track "$(sed -n 's/^RC-STARTED //p' "$W/start-dead-claim.out")"
wait_for "$RDCD/exit" '^[0-9]+$' 300
check "live claim owner (Q2T 3): the same claim with a dead owner is taken over: the start answers RC-STARTED and the run ends with exit 0" bash -c "grep -q '^RC-STARTED [0-9]' '$W/start-dead-claim.out' && grep -qx 0 '$RDCD/exit' && [ -f '$RDCD/job.sh' ]"
OWT="$ROOT_TMP/q2t-owner"; mkdir -p "$OWT/run"
env ACTION=start ROOT="$OWT" RUN_ID=20261215-130004-f105 RUNNER_B64="$(b64 "$REMOTE_DIR/runner.sh")" JOB_B64="$(b64 "$W/job-$RCD.sh")" TEST_DIE_BEFORE_JOB_RENAME=1 bash "$REMOTE_DIR/agent.sh" > "$OWT/out" 2>&1
check "live claim owner (Q2T 3): a start writes its own owner file into the claim (pid and start); the killed start's claim is dead" bash -c "grep -qE '^[0-9]+ [A-Z][a-z][a-z] ' '$OWT/run/20261215-130004-f105/claim/owner' && ! kill -0 \$(cut -d' ' -f1 '$OWT/run/20261215-130004-f105/claim/owner')"

# 15e (Q3T 5). A claim whose time lies in the future (the clock stepped back since it was made) with a dead owner is old: the start takes it over at once (a negative age would never pass 30 s).
RFT=20261215-130006-f107; RDFT="$W/root/run/$RFT"; mkdir -p "$RDFT/claim"
printf '%s %s\n' "$DEADPID" "Mon Jan  1 00:00:00 2001" > "$RDFT/claim/owner"; touch -t "$(date -v+3H +%Y%m%d%H%M.%S)" "$RDFT/claim"
write_job "$RFT" ft1 "true"
start_run "$RFT" "$REMOTE_DIR/runner.sh" > "$W/start-future-claim.out" 2>&1
track "$(sed -n 's/^RC-STARTED //p' "$W/start-future-claim.out")"
wait_for "$RDFT/exit" '^[0-9]+$' 300
check "claim age (Q3T 5): a claim dated 3 h ahead whose owner is dead is taken over: RC-STARTED, the job file is written, the run ends with exit 0" bash -c "grep -q '^RC-STARTED [0-9]' '$W/start-future-claim.out' && grep -qx 0 '$RDFT/exit' && [ -f '$RDFT/job.sh' ]"
# 15f (Q3T 6). A start that cannot read its own start time (`ps` fails) writes NO owner file (the age rule applies), not its pid alone: any process that holds the pid later would read as alive.
OWU="$ROOT_TMP/q3t-owner-unread"; mkdir -p "$OWU/run" "$OWU/psstub"; printf '#!/bin/sh\nexit 1\n' > "$OWU/psstub/ps"; chmod +x "$OWU/psstub/ps"
env PATH="$OWU/psstub:$PATH" ACTION=start ROOT="$OWU" RUN_ID=20261215-130007-f108 RUNNER_B64="$(b64 "$REMOTE_DIR/runner.sh")" JOB_B64="$(b64 "$W/job-$RCD.sh")" TEST_DIE_BEFORE_JOB_RENAME=1 bash "$REMOTE_DIR/agent.sh" > "$OWU/out" 2>&1
check "claim owner (Q3T 6): the killed start whose own start time was unreadable left a claim with no owner file" bash -c "[ -d '$OWU/run/20261215-130007-f108/claim' ] && [ ! -e '$OWU/run/20261215-130007-f108/claim/owner' ]"

# 15g (Q3T 7). A `-Stop` by hand that comes with the busy flag (`stop` = hand and `preempted` both stand when the command is ended): the run ends with 130 (never run again), not 3 (moved to another machine).
RSB=20261215-130008-f109; RDSB="$W/root/run/$RSB"
start_with "$RSB" sb1 "bash -c 'i=0; while [ \$i -lt 1500 ]; do sleep 0.2; i=\$((i + 1)); done'" "$(printf 'JOB_POLL_LIMIT=300\nJOB_IDLE_SECONDS=0')"
wait_for "$RDSB/child" '^[0-9]+ ' 300; track "$(cpid "$RDSB/child")"
echo "now" > "$RDSB/preempted"; echo hand > "$RDSB/stop"
wait_for "$RDSB/exit" '^[0-9]+$' 300
check "stop with busy (Q3T 7): stop (hand) and preempted both stand: the run ends with exit 130 'stopped by hand', not 3 'preempted'" bash -c "grep -qx 130 '$RDSB/exit' && grep -q 'stopped by hand' '$RDSB/infra'"

# 15h (Q4T L1). A stop that is NOT by hand comes while the runner is held after the command (JOB_TEST_DELAY_AFTER_RUN_MS) and the run's own `limit` stands: the run ends with 124
# 'time limit 2 s' (a job that hit its limit is never run again), not 3 (a requeue). Again with a command that ended on its own with 0: the stop does not turn that 0 into 3.
RSL=20261215-130020-f110; RDSL="$W/root/run/$RSL"
start_with "$RSL" sl1 "bash -c 'i=0; while [ \$i -lt 1500 ]; do sleep 0.2; i=\$((i + 1)); done'" "$(printf 'JOB_LIMIT=2\nJOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_AFTER_RUN_MS=30000')"
wait_for "$RDSL/child" '^[0-9]+ ' 300; track "$(cpid "$RDSL/child")"
wait_for "$RDSL/log" 'command took' 400
check "limit then stop (Q4T L1): the limit ended the command (a limit file, no stop yet) and the runner is held" bash -c "[ -f '$RDSL/limit' ] && [ ! -f '$RDSL/stop' ] && [ ! -f '$RDSL/exit' ]"
env ACTION=stop ROOT="$W/root" RUN_ID="$RSL" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RSL.out" 2>&1
wait_for "$RDSL/exit" '^[0-9]+$' 300
check "limit then stop (Q4T L1): a stop that is not by hand while limit stands: exit 124 'time limit 2 s', not 3" bash -c "grep -qx 124 '$RDSL/exit' && grep -qx 'time limit 2 s' '$RDSL/infra' && [ \"\$(cat '$RDSL/stop')\" = stop ]"
RSK=20261215-130021-f111; RDSK="$W/root/run/$RSK"
start_with "$RSK" sk1 "bash -c 'exit 0'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_AFTER_RUN_MS=30000')"
wait_for "$RDSK/log" 'command took' 400
env ACTION=stop ROOT="$W/root" RUN_ID="$RSK" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RSK.out" 2>&1
wait_for "$RDSK/exit" '^[0-9]+$' 300
check "command ended then stop (Q4T L1): a stop that is not by hand after the command ended on its own with 0: exit 0 (no infra), not 3" bash -c "grep -qx 0 '$RDSK/exit' && [ ! -s '$RDSK/infra' ]"
# 15h2 (Q9t 2). As 12f2: the command ends on its own with 0 while the first heartbeat round stalls in its tick (hook), and the round writes `limit` AFTER the exit (here by hand, while the runner is held after the
# command); a stop that is not by hand then must not read that file as the run's own end: exit 0, no infra (on_stop checks the command's own code before `hung` / `limit`, as the main flow).
RQL=20261216-090001-a9f1; RDQL="$W/root/run/$RQL"
start_with "$RQL" ql1 "bash -c 'i=0; while [ ! -d \"\$1/ulock\" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done' x '$RDQL'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_IN_TICK_MS=3000\nJOB_TEST_DELAY_AFTER_RUN_MS=30000')"
wait_for "$RDQL/log" 'command took' 600
printf 'time limit 5 s' > "$RDQL/limit"
check "limit after the exit (Q9t 2): the command ended with 0 on its own, a limit file came after, the runner is held (no exit file yet)" bash -c "grep -q 'exit 0' '$RDQL/log' && [ -f '$RDQL/limit' ] && [ ! -f '$RDQL/exit' ]"
env ACTION=stop ROOT="$W/root" RUN_ID="$RQL" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RQL.out" 2>&1
wait_for "$RDQL/exit" '^[0-9]+$' 300
check "limit after the exit (Q9t 2): a stop that is not by hand: exit 0 and no infra, not 124 'time limit' (exit [$(cat "$RDQL/exit" 2>/dev/null)] infra [$(cat "$RDQL/infra" 2>/dev/null)])" bash -c "grep -qx 0 '$RDQL/exit' && [ ! -s '$RDQL/infra' ] && grep -q 'stopped after the command ended (exit 0)' '$RDQL/log'"

# 15m (Q6T L1). A stop that is not by hand lands after the command ended on its own but before the classification (the file is written, no TERM yet): the classification records `stopped by -Stop`, then
# on_stop restores the command's 0: the run ends exit 0 with no infra and a result whose reason is empty (not a retry, not a 124 by a poller bound).
RSM=20261215-130090-f190; RDSM="$W/root/run/$RSM"
start_with "$RSM" sm1 "bash -c 'exit 0'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_AFTER_RUN_MS=3000')"
wait_for "$RDSM/log" 'command took' 400
printf stop > "$RDSM/stop"
wait_for "$RDSM/exit" '^[0-9]+$' 300
check "stop in the window (Q6T L1): a stop that is not by hand after the command's own exit 0: exit 0, no infra, result '0' with an empty reason (exit [$(cat "$RDSM/exit" 2>/dev/null)] infra [$(cat "$RDSM/infra" 2>/dev/null)] result [$(tr '\n' '|' < "$RDSM/result" 2>/dev/null)])" bash -c "grep -qx 0 '$RDSM/exit' && [ ! -s '$RDSM/infra' ] && [ \"\$(sed -n 1p '$RDSM/result')\" = 0 ] && [ -z \"\$(sed -n 2p '$RDSM/result')\" ] && ! grep -q 'stopped by -Stop' '$RDSM/log'"      # (Q7t N5: the classification does not even record the stop: the command's code stands)

# 15n (Q6T nice). A hand stop after the command ended on its own is 130, as on Windows (not the command's 0).
RSN=20261215-130091-f191; RDSN="$W/root/run/$RSN"
start_with "$RSN" sn1 "bash -c 'exit 0'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_AFTER_RUN_MS=30000')"
wait_for "$RDSN/log" 'command took' 400
env ACTION=stop WHY=hand ROOT="$W/root" RUN_ID="$RSN" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RSN.out" 2>&1
wait_for "$RDSN/exit" '^[0-9]+$' 300
check "hand stop after a natural exit (Q6T): exit 130 'stopped by hand', not the command's 0" bash -c "grep -qx 130 '$RDSN/exit' && grep -q 'stopped by hand' '$RDSN/infra'"

# 15i (Q4T N1). time_left counts the caller's clock, which starts before the ssh handshake (up to 8 s): MQ_CALL_SEC less the shell's seconds less 10, at most its own bound, never below 0.
eval "$(sed -n '/^mono_perl() {/p; /^elapsed() {/,/^}/p; /^time_left() {/,/^}/p' "$REMOTE_DIR/agent.sh")"
# (MONO0 empty = no perl reading: `elapsed` is bash's $SECONDS, which these cases set)
check "time_left (Q4T N1): no caller timeout: the step's own bound" bash -c "$(declare -f time_left elapsed mono_perl); MONO0=; unset MQ_CALL_SEC; [ \"\$(time_left 40)\" = 40 ]"
check "time_left (Q4T N1): a 60 s caller at second 0 has 50 s left (10 s margin), a bound of 40 stays 40" bash -c "$(declare -f time_left elapsed mono_perl); MONO0=; MQ_CALL_SEC=60; SECONDS=0; [ \"\$(time_left 100)\" = 50 ] && [ \"\$(time_left 40)\" = 40 ]"
check "time_left (Q4T N1): at second 45 of a 60 s caller 5 s are left; at second 55 nothing (0, never negative)" bash -c "$(declare -f time_left elapsed mono_perl); MONO0=; MQ_CALL_SEC=60; SECONDS=45; [ \"\$(time_left 40)\" = 5 ] && SECONDS=55 && [ \"\$(time_left 40)\" = 0 ]"
# Q9t 1: with perl's reading (MONO0 = the monotonic second the agent started at) a step of $SECONDS changes nothing: a 60 s caller 3 s in has 47 s left whatever $SECONDS says
check "elapsed (Q9t 1): with a perl reading the seconds come from it: a step of \$SECONDS 30 s each way does not move time_left" bash -c "$(declare -f time_left elapsed mono_perl); MONO0=\$(( \$(mono_perl) - 3 )); MQ_CALL_SEC=60; a=\$(time_left 100); SECONDS=\$((SECONDS - 30)); b=\$(time_left 100); SECONDS=\$((SECONDS + 60)); c=\$(time_left 100); [ \"\$a\" -ge 46 ] && [ \"\$a\" -le 47 ] && [ \"\$b\" -ge \$((a - 1)) ] && [ \"\$b\" -le \$((a + 1)) ] && [ \"\$c\" -ge \$((a - 1)) ] && [ \"\$c\" -le \$((a + 1)) ]"
# Q11t 7: the agent's own start lines (MONO0), run with the wall clock stepped an hour BACK before they read $SECONDS (-3600: $SECONDS is negative) and an hour forward: `elapsed` stays a few seconds, not -3600 / 3600
sed -n '/^mono_perl() {/p; /^\[ -z "[$]TEST_SECONDS_PRESET" \]/p; /^MONO0=;/p; /^elapsed() {/,/^}/p' "$REMOTE_DIR/agent.sh" > "$W/mono0.sh"
echo 'sleep 1; elapsed' >> "$W/mono0.sh"
EL_BACK="$(env TEST_SECONDS_PRESET=-3600 bash "$W/mono0.sh" 2>&1)"; EL_FWD="$(env TEST_SECONDS_PRESET=3600 bash "$W/mono0.sh" 2>&1)"
check "elapsed (Q11t 7): \$SECONDS stepped back an hour before MONO0 is read does not make the call's clock -3600 s ($EL_BACK; 0 to 5), nor does +3600 ($EL_FWD)" bash -c "[ '$EL_BACK' -ge 0 ] && [ '$EL_BACK' -le 5 ] && [ '$EL_FWD' -ge 0 ] && [ '$EL_FWD' -le 5 ]"

# 15d (N4, Q3T 2). The ref deletion of a `stop` has only the time its call has left before the CALLER gives up (MQ_CALL_SEC, SECONDS), not before its watchdog (20 s later): a hook that never ends
# cost it 30 s on top of the 40 s wait. Here the caller's timeout is 15 s and the watchdog's 35 s: the batch is given what is left (15 - 10 = 5 s at most), is ended with the hook, and the call answers within 15 s.
NB="$ROOT_TMP/q2t-budget"; mkdir -p "$NB/root/run"; HZ4="$NB/hook.pids"; rm -f "$HZ4"
git init -q --bare "$NB/root/repo.git"; mkdir -p "$NB/root/repo.git/hooks"
cat > "$NB/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if grep -q ' 0\{40\} refs/heads/wip-run/'; then echo \$\$ >> "$HZ4"; exec sleep 900; fi
exit 0
EOS
chmod +x "$NB/root/repo.git/hooks/reference-transaction"
RNB=20261215-130005-f106; mkdir -p "$NB/root/run/$RNB"
git -C "$W/src" push -q "$NB/root/repo.git" "HEAD:refs/heads/wip-run/$RNB"
printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$NB/root/run/$RNB/pid"; : > "$NB/root/run/$RNB/claim"
NB0=$SECONDS
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env ACTION=stop ROOT="$NB/root" RUN_ID="$RNB" bash -s > "$NB/stop.out" 2>&1
NBT=$((SECONDS - NB0))
check "stop budget (Q2T N4, Q3T 2): a stop whose caller waits 15 s (its watchdog 35 s) answers within the 15 s although the ref deletion hangs ($NBT s), the run is closed (exit 3), no hook process is left" bash -c "grep -q '^RC-STOPPED' '$NB/stop.out' && grep -qx 3 '$NB/root/run/$RNB/exit' && [ $NBT -le 15 ] && ! hook_left '$HZ4'"

# 15j (Q4T N2). The wait of a `stop` for a live runner's exit file (40 s) is bounded by what the call has left: a runner that ignores TERM, a caller that waits 15 s (watchdog 35 s): the wait is
# cut to 5 s (15 - 10), the runner is killed by pid, the run closed (exit 3), and the call answers within the 15 s.
RNW=20261215-130022-f112; RDNW="$W/root/run/$RNW"; mkrun "$RNW" "x" 10
bash -c 'trap "" TERM INT HUP; while :; do sleep 1; done' "$RDNW/bin/runner.sh" & NWL=$!; track "$NWL"
printf '%s %s' "$NWL" "$(pstart_of "$NWL")" > "$RDNW/pid"
NW0=$SECONDS
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env ACTION=stop ROOT="$W/root" RUN_ID="$RNW" bash -s > "$W/stop-$RNW.out" 2>&1
NWT=$((SECONDS - NW0))
check "stop wait (Q4T N2): a runner that ignores TERM and a 15 s caller: RC-STOPPED within the 15 s ($NWT s), the runner killed by pid, the run closed (exit 3)" bash -c "grep -q '^RC-STOPPED' '$W/stop-$RNW.out' && grep -qx 3 '$RDNW/exit' && grep -q 'killed by pid' '$RDNW/log' && [ $NWT -le 14 ] && ! kill -0 $NWL 2>/dev/null"

# 15j2 (Q10t L1, L2). The call's clock starts when the shell started, not when the script arrived: stdin is held back 6 s before the agent text, so a 20 s caller leaves 20 - 10 - 6 = 4 s of wait (10 on the old
# clock, which began after the read): the stop's call lasts about 6 + 4 + the 1 s after the kill and the closing (12 or so), not 18. And the wait reads `elapsed`, not $SECONDS: the same stop of a 30 s caller under a +100 s step still waits
# 30 - 10 = 20 s (on $SECONDS it would be at once).
stop_timed() {     # $1 run id, $2 the caller's seconds, $3 seconds stdin is held back, $4 TEST_SECONDS_STEP ('' = none); sets STT = the call's seconds, STP = the runner's pid
  local id="$1" rd="$W/root/run/$1" t0
  mkrun "$id" "x" 10
  bash -c 'trap "" TERM INT HUP; while :; do sleep 1; done' "$rd/bin/runner.sh" & STP=$!; track "$STP"
  printf '%s %s' "$STP" "$(pstart_of "$STP")" > "$rd/pid"
  t0=$SECONDS
  { dog 45 "$2"; sleep "$3"; cat "$REMOTE_DIR/agent.sh"; } | env TEST_SECONDS_STEP="$4" ACTION=stop ROOT="$W/root" RUN_ID="$id" bash -s > "$W/stop-$id.out" 2>&1
  STT=$((SECONDS - t0))
}
RLD=20261216-040101-f1a1; stop_timed "$RLD" 20 6 ""
check "call clock (Q10t L1): the script arrives 6 s late in a 20 s caller: the stop's wait is 4 s, the call lasts $STT s (10 to 15; 17 or more on a clock that starts after the read)" bash -c "grep -q '^RC-STOPPED' '$W/stop-$RLD.out' && grep -qx 3 '$W/root/run/$RLD/exit' && [ $STT -ge 10 ] && [ $STT -le 15 ] && ! kill -0 $STP 2>/dev/null"
RLS=20261216-040102-f1a2; stop_timed "$RLS" 30 0 100
check "wait under a step (Q10t L2): a 30 s caller and the wall clock stepped by +100 s: the stop still waits its 20 s, the call lasts $STT s (19 to 24)" bash -c "grep -q '^RC-STOPPED' '$W/stop-$RLS.out' && grep -qx 3 '$W/root/run/$RLS/exit' && [ $STT -ge 19 ] && [ $STT -le 24 ] && ! kill -0 $STP 2>/dev/null"

# 15k (Q5T L1). A closer that cannot let the runner write its own `exit` (the agent's -Stop killing a runner that ignores TERM, a stop that finds the runner gone, prepare finding it dead) decides in the
# runner's own order: a stop by hand 130; else the `result` the runner already wrote (`<code>\n<infra>`, a torn one ignored); else a standing `hung`/`limit` 124 with its text; else 3.
stop_ignoring_term() {     # $1 run id, $2 extra files' setup command (run with RD set); the runner ignores TERM, the caller waits 15 s (the wait is cut to 5 s)
  local id="$1" rd="$W/root/run/$1" pid
  mkrun "$id" "x" 10
  bash -c 'trap "" TERM INT HUP; while :; do sleep 1; done' "$rd/bin/runner.sh" & pid=$!; track "$pid"
  printf '%s %s' "$pid" "$(pstart_of "$pid")" > "$rd/pid"
  RD="$rd"; eval "$2"
  { dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env ACTION=stop ROOT="$W/root" RUN_ID="$id" bash -s > "$W/stop-$id.out" 2>&1
  LAST_PID=$pid
}
RLM=20261215-130023-f113; stop_ignoring_term "$RLM" "printf 'time limit 2 s' > \"\$RD/limit\""
check "closer (Q5T L1): a runner that ignores TERM, a non-hand stop, a standing limit: the run is closed 124 'time limit 2 s', not 3 (exit $(cat "$W/root/run/$RLM/exit" 2>/dev/null))" bash -c "grep -q '^RC-STOPPED' '$W/stop-$RLM.out' && grep -qx 124 '$W/root/run/$RLM/exit' && grep -qx 'time limit 2 s' '$W/root/run/$RLM/infra' && grep -q 'killed by pid' '$W/root/run/$RLM/log' && ! kill -0 $LAST_PID 2>/dev/null"
RLR=20261215-130024-f114; stop_ignoring_term "$RLR" "printf '0\n' > \"\$RD/result\"; printf 'time limit 2 s' > \"\$RD/limit\""
check "closer (Q5T L1): the same with a result of 0 written before the limit file: the result wins, exit 0 and no infra" bash -c "grep -qx 0 '$W/root/run/$RLR/exit' && [ ! -s '$W/root/run/$RLR/infra' ]"
RLT=20261215-130025-f115; stop_ignoring_term "$RLT" "printf '5\nsome reason' > \"\$RD/result\""
check "closer (Q5T L1): a result with a code and a reason: that code and that reason (exit 5)" bash -c "grep -qx 5 '$W/root/run/$RLT/exit' && grep -qx 'some reason' '$W/root/run/$RLT/infra'"
RLX=20261215-130026-f116; stop_ignoring_term "$RLX" "printf 'tor' > \"\$RD/result\"; printf 'time limit 2 s' > \"\$RD/limit\""
check "closer (Q5T L1): a torn result is ignored: the limit decides (124)" bash -c "grep -qx 124 '$W/root/run/$RLX/exit'"
RLY=20261215-130027-f117; stop_ignoring_term "$RLY" "printf 'tor' > \"\$RD/result\""
check "closer (Q5T L1): a torn result and nothing else: exit 3, as before" bash -c "grep -qx 3 '$W/root/run/$RLY/exit' && grep -q 'killed by pid' '$W/root/run/$RLY/infra'"
# the runner is gone: -Stop (by hand or not) and prepare
RLG=20261215-130028-f118; mkrun "$RLG" "$DEADPID 123" 10 ""; printf '0\n' > "$W/root/run/$RLG/result"; printf 'time limit 2 s' > "$W/root/run/$RLG/limit"
env ACTION=stop ROOT="$W/root" RUN_ID="$RLG" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RLG.out" 2>&1
check "closer (Q5T L1): a stop (not by hand) of a run whose runner is gone and whose result is 0: exit 0, not 3" bash -c "grep -qx 0 '$W/root/run/$RLG/exit'"
RLH=20261215-130029-f119; mkrun "$RLH" "$DEADPID 123" 10 ""; printf '0\n' > "$W/root/run/$RLH/result"
env ACTION=stop WHY=hand ROOT="$W/root" RUN_ID="$RLH" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RLH.out" 2>&1
check "closer (Q5T L1): a hand stop of a run whose runner is gone: 130, whatever the result says" bash -c "grep -qx 130 '$W/root/run/$RLH/exit' && grep -q 'stopped by hand' '$W/root/run/$RLH/infra' && [ \"\$(cat '$W/root/run/$RLH/stop')\" = hand ]"
RLN=20261215-130030-f11a; mkrun "$RLN" "$DEADPID 123" 10 ""
env ACTION=stop ROOT="$W/root" RUN_ID="$RLN" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RLN.out" 2>&1
check "closer (Q5T L1): a stop of a run whose runner is gone, no result, no limit: exit 3, as before" bash -c "grep -qx 3 '$W/root/run/$RLN/exit' && grep -q 'the runner is gone' '$W/root/run/$RLN/infra'"
RLP=20261215-130031-f11b; mkrun "$RLP" "$DEADPID 123" 2000 ""; printf '7\nit said so' > "$W/root/run/$RLP/result"
RLQ=20261215-130032-f11c; mkrun "$RLQ" "$DEADPID 123" 2000 ""; printf 'time limit 2 s' > "$W/root/run/$RLQ/hung"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare-q5t.out" 2>&1
check "closer (Q5T L1): prepare closes a dead run with a result by that result (exit 7 'it said so'), one with only a hung file 124" bash -c "grep -qx 7 '$W/root/run/$RLP/exit' && grep -qx 'it said so' '$W/root/run/$RLP/infra' && grep -qx 124 '$W/root/run/$RLQ/exit'"
# the runner itself writes `result` at its classification (before its cleanup), also when stopped: a command ending with 3 is the only one that stays at 3
RLW=20261215-130033-f11d
start_with "$RLW" rw1 "bash -c 'exit 7'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300')"
wait_for "$W/root/run/$RLW/exit" '^[0-9]+$' 400
check "runner (Q5T L1): the runner writes result at its classification: '7' alone on its first line, no infra, no temp file left, exit 7" bash -c "[ \"\$(sed -n 1p '$W/root/run/$RLW/result')\" = 7 ] && [ -z \"\$(sed -n 2p '$W/root/run/$RLW/result')\" ] && [ ! -f '$W/root/run/$RLW/result.tmp' ] && grep -qx 7 '$W/root/run/$RLW/exit'"
RLZ=20261215-130034-f11e; RDLZ="$W/root/run/$RLZ"
start_with "$RLZ" rz1 "bash -c 'exit 7'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_POLL_LIMIT=300\nJOB_TEST_DELAY_AFTER_RUN_MS=30000')"
wait_for "$RDLZ/log" 'command took' 400
env ACTION=stop ROOT="$W/root" RUN_ID="$RLZ" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RLZ.out" 2>&1
wait_for "$RDLZ/exit" '^[0-9]+$' 300
check "runner (Q5T L1): a stop while the runner is held after the command: on_stop writes result 7 and exit 7" bash -c "grep -qx 7 '$RDLZ/exit' && [ \"\$(sed -n 1p '$RDLZ/result')\" = 7 ]"

# 15l (Q13t 1). A stop whose second reading of the runner's state is `unknown` (ps did not answer under load): the runner may live, so nothing is closed, killed or freed. The runner ignores TERM; the
# agent waits (cut to 5 s by a 15 s caller), reads again (TEST_STATE_UNKNOWN_FROM=2: the second reading and every later one cannot read the start) and answers RC-FAIL.
RUK=20261217-090001-f201; RDUK="$W/root/run/$RUK"
mkrun "$RUK" "x" 10
bash -c 'trap "" TERM INT HUP; while :; do sleep 1; done' "$RDUK/bin/runner.sh" & UKP=$!; track "$UKP"
printf '%s %s' "$UKP" "$(pstart_of "$UKP")" > "$RDUK/pid"
mkdir -p "$W/root/lock/q13t-uk"; printf '%s %s' "$UKP" "$(pstart_of "$UKP")" > "$W/root/lock/q13t-uk/pid"; printf '%s\n' "$W/root/lock/q13t-uk" > "$RDUK/held"
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env TEST_STATE_UNKNOWN_FROM=2 ACTION=stop ROOT="$W/root" RUN_ID="$RUK" bash -s > "$W/stop-$RUK.out" 2>&1; UKC=$?
check "stop, state unknown after the wait (Q13t 1): RC-FAIL and exit 3, no exit file, the lock stands, the runner (pid $UKP) lives, nothing says it was killed (answer: $(head -c 200 "$W/stop-$RUK.out"))" bash -c "[ $UKC -eq 3 ] && grep -q '^RC-FAIL ' '$W/stop-$RUK.out' && ! grep -q RC-STOPPED '$W/stop-$RUK.out' && [ ! -e '$RDUK/exit' ] && [ -d '$W/root/lock/q13t-uk' ] && kill -0 $UKP 2>/dev/null && ! grep -q 'killed by pid' '$RDUK/log'"
# the same run stopped again with a readable ps is killed and closed as before
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env ACTION=stop ROOT="$W/root" RUN_ID="$RUK" bash -s > "$W/stop2-$RUK.out" 2>&1
check "stop, state unknown after the wait (Q13t 1): a second stop that can read ps kills the runner, frees the lock and closes the run (exit 3)" bash -c "grep -q '^RC-STOPPED' '$W/stop2-$RUK.out' && ! kill -0 $UKP 2>/dev/null && [ ! -e '$W/root/lock/q13t-uk' ] && grep -qx 3 '$RDUK/exit'"
# Q13t 4: a plain stop never replaces a stop file that says hand (the run ends 130); concurrent stops leave no temp
RUH=20261217-090002-f202; mkrun "$RUH" "$DEADPID 123" 10 ""; printf hand > "$W/root/run/$RUH/stop"
env ACTION=stop ROOT="$W/root" RUN_ID="$RUH" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RUH.out" 2>&1
check "stop file (Q13t 4): a plain stop of a run whose stop file says hand leaves hand and the run ends 130, stopped by hand" bash -c "[ \"\$(cat '$W/root/run/$RUH/stop')\" = hand ] && grep -qx 130 '$W/root/run/$RUH/exit' && grep -q 'stopped by hand' '$W/root/run/$RUH/infra' && ! ls '$W/root/run/$RUH' | grep -q 'stop\..*tmp'"
RUI=20261217-090003-f203; mkrun "$RUI" "$DEADPID 123" 10 ""
WP=
for k in 1 2 3 4; do
  WA=; [ $((k % 2)) -eq 1 ] && WA=WHY=hand
  env ACTION=stop ROOT="$W/root" RUN_ID="$RUI" $WA bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RUI-$k.out" 2>&1 & track "$!"; WP="$WP $!"
done; wait $WP
check "stop file (Q13t 4): four concurrent stops (two by hand) leave a whole stop file and no temp (stop: $(cat "$W/root/run/$RUI/stop"))" bash -c "grep -Eqx 'stop|hand' '$W/root/run/$RUI/stop' && ! ls '$W/root/run/$RUI' | grep -q 'stop\..*tmp' && [ -s '$W/root/run/$RUI/exit' ]"
# Q13t 3: the first `exit` stays: a closer whose link meets another closer's exit (the hook writes it between the check and the link) leaves it, and no temp is left
RUE=20261217-090004-f204; mkrun "$RUE" "$DEADPID 123" 10 ""
env ACTION=stop TEST_EXIT_FIRST=0 ROOT="$W/root" RUN_ID="$RUE" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RUE.out" 2>&1
check "exit file (Q13t 3): a closer that meets another closer's exit 0 leaves it (exit $(cat "$W/root/run/$RUE/exit" 2>/dev/null), not 3) and no temp is left" bash -c "grep -qx 0 '$W/root/run/$RUE/exit' && ! ls '$W/root/run/$RUE' | grep -q 'exit\..*tmp'"
# the runner's own exit (put_exit, cut out of runner.sh): a standing exit stays, without one the code is written, no temp is left, and a full disk (testfull) still ends in an exit
PE="$ROOT_TMP/q13t-putexit"; mkdir -p "$PE"
PE_OUT="$(RUNDIR="$PE" bash -c "
testfull() { [ -f \"\$RUNDIR/testfull\" ]; }
free_room() { : > \"\$RUNDIR/log\" 2>/dev/null; rm -f \"\$RUNDIR/testfull\"; }
eval \"\$(sed -n '/^put_exit_new() {/p;/^put_exit() {/,/^}/p' '$REMOTE_DIR/runner.sh')\"
printf 0 > \"\$RUNDIR/exit\"; put_exit 3; a=\$(cat \"\$RUNDIR/exit\"); rm \"\$RUNDIR/exit\"
put_exit 7; b=\$(cat \"\$RUNDIR/exit\"); rm \"\$RUNDIR/exit\"
touch \"\$RUNDIR/testfull\"; put_exit 9; c=\$(cat \"\$RUNDIR/exit\")
echo \"\$a \$b \$c \$(ls \"\$RUNDIR\" | grep -c tmp)\"
" 2>&1)"
check "runner exit (Q13t 3): put_exit keeps a standing exit (0), writes its own code without one (7), still writes it on a full disk (9), leaves no temp ($PE_OUT)" [ "$PE_OUT" = "0 7 9 0" ]
# Q14t 6: the in-place write of the exit file (put_exit_new, cut out of runner.sh) never overwrites an `exit` that stands, and creates it when there is none
PN="$ROOT_TMP/q14t-putnew"; mkdir -p "$PN"
PN_OUT="$(RUNDIR="$PN" bash -c "
eval \"\$(sed -n '/^put_exit_new() {/p' '$REMOTE_DIR/runner.sh')\"
printf 0 > \"\$RUNDIR/exit\"; put_exit_new 3; a=\$?; b=\$(cat \"\$RUNDIR/exit\"); rm \"\$RUNDIR/exit\"
put_exit_new 7; c=\$?; d=\$(cat \"\$RUNDIR/exit\")
echo \"\$a \$b \$c \$d\"
" 2>&1)"
check "runner exit (Q14t 6): the in-place write fails on a standing exit and leaves its 0, and writes 7 when there is none ($PN_OUT)" [ "$PN_OUT" = "1 0 0 7" ]
# Q15t 2: a write that fails after the redirection created `exit` (printf is a function that fails: a stub for a full disk) leaves no empty `exit`; a standing one with a code stays
PF="$ROOT_TMP/q15t-putfail"; mkdir -p "$PF"
PF_OUT="$(RUNDIR="$PF" bash -c "
eval \"\$(sed -n '/^put_exit_new() {/p' '$REMOTE_DIR/runner.sh')\"
printf() { return 1; }
put_exit_new 3; a=\$?; if [ -e \"\$RUNDIR/exit\" ]; then b=left; else b=gone; fi
echo 0 > \"\$RUNDIR/exit\"; put_exit_new 4; c=\$?; d=\$(cat \"\$RUNDIR/exit\")
echo \"\$a \$b \$c \$d\"
" 2>&1)"
check "runner exit (Q15t 2): a failed in-place write returns 1 and leaves no empty exit; a standing exit 0 stays ($PF_OUT)" [ "$PF_OUT" = "1 gone 1 0" ]

# Q14t 2. A runner that dies on its own during the -Stop wait (it ignores TERM and ends by itself after 2 s; the agent waits 5 s, cut by a 15 s caller, and reads again): nothing was killed, so the
# log says the runner was gone (not "killed by pid") and the answer says it was not a live runner; the run is closed as infrastructure (3).
RDY=20261217-090010-f210; RDDY="$W/root/run/$RDY"
mkrun "$RDY" "x" 10
bash -c 'trap "" TERM INT HUP; sleep 2' "$RDDY/bin/runner.sh" & DYP=$!; track "$DYP"
printf '%s %s' "$DYP" "$(pstart_of "$DYP")" > "$RDDY/pid"
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env ACTION=stop ROOT="$W/root" RUN_ID="$RDY" bash -s > "$W/stop-$RDY.out" 2>&1
check "stop, the runner dies during the wait (Q14t 2): RC-STOPPED not a live runner, the log says it was gone and nothing was killed, the run is closed with exit 3 (answer: $(head -c 120 "$W/stop-$RDY.out"))" bash -c "grep -q '^RC-STOPPED $DYP not a live runner' '$W/stop-$RDY.out' && grep -q 'found no live runner' '$RDDY/log' && ! grep -q 'killed by pid' '$RDDY/log' && grep -qx 3 '$RDDY/exit'"

# Q15t 5. The runner writes its `exit` after the wait ended and before the second reading (TEST_EXIT_BEFORE_RECHECK writes it there; the runner of the Q14t 2 test, dead by then): its code stands,
# the answer is a plain RC-STOPPED, and the log does not say the runner died without an exit.
RDZ=20261217-090011-f211; RDDZ="$W/root/run/$RDZ"
mkrun "$RDZ" "x" 10
bash -c 'trap "" TERM INT HUP; sleep 2' "$RDDZ/bin/runner.sh" & DZP=$!; track "$DZP"
printf '%s %s' "$DZP" "$(pstart_of "$DZP")" > "$RDDZ/pid"
{ dog 35 15; cat "$REMOTE_DIR/agent.sh"; } | env TEST_EXIT_BEFORE_RECHECK=0 ACTION=stop ROOT="$W/root" RUN_ID="$RDZ" bash -s > "$W/stop-$RDZ.out" 2>&1
check "stop, an exit appears before the second reading (Q15t 5): a plain RC-STOPPED, its exit 0 stands, the log does not say the runner was gone (answer: $(head -c 120 "$W/stop-$RDZ.out"))" bash -c "grep -q '^RC-STOPPED $DZP\$' '$W/stop-$RDZ.out' && grep -qx 0 '$RDDZ/exit' && ! grep -q 'found no live runner' '$RDDZ/log' && ! grep -q 'killed by pid' '$RDDZ/log'"

# ---- the end: nothing this test started outlives it ----
# every tracked process is ended (TERM, a bounded wait, KILL), then: no tracked pid lives, no process of this test's own process group is left (its descendants and orphans: a `sleep 300`
# of a stub runner is one), and no process names this test's own folder or markers.
reap_tracked
none_tracked() { ! tracked_alive; }
names_nothing() { ps -axo command= 2>/dev/null | awk -v a="$ROOT_TMP" -v pid="$$" -v tag="$TAG" '$0 !~ /^(\/usr\/bin\/)?awk / && (index($0, a) || index($0, tag) || (index($0, "mq-test-") && index($0, "-" pid "-"))) { f = 1; print } END { exit f ? 1 : 0 }'; }
# the commands the runner starts lead groups of their own (`set -m`), which `strays` (the test's own group) does not see: no live process may hold a group id that `track` recorded
# and have started at or after the test began (a process of that group that is older is a stranger's, a pid number that came round). Prints them; 0 = none.
group_left() {
  [ -s "$ROOT_TMP/pgids" ] || return 0
  local gl p g s t found=0
  gl="$(sort -u "$ROOT_TMP/pgids" | tr '\n' ' ')"
  /usr/bin/env -u TZ LC_ALL=C ps -axo pid=,pgid=,lstart= 2>/dev/null | awk -v gl="$gl" 'BEGIN { n = split(gl, a, " "); for (i = 1; i <= n; i++) g[a[i]] = 1 } $2 in g' > "$ROOT_TMP/groups.txt"
  while read -r p g s; do
    [ -n "$p" ] || continue
    t="$(/usr/bin/env -u TZ LC_ALL=C date -j -f '%a %b %e %T %Y' "$s" +%s 2>/dev/null)"
    if [ -n "$t" ] && [ "$t" -ge "$T0" ]; then echo "$p (group $g, started $s): $(ps -o command= -p "$p" 2>/dev/null)"; found=1; fi
  done < "$ROOT_TMP/groups.txt"
  [ "$found" = 0 ]
}
no_group_left() { local i=0 out; while :; do out="$(group_left)" && return 0; [ $i -ge 50 ] && { echo "$out" >&2; return 1; }; sleep 0.2; i=$((i + 1)); done; }
check "end: no tracked process is alive" none_tracked
check "end: no process of the test's own process group is left (no leftover sleep, no orphan)" no_strays
check "end: no process holds a process group that a tracked process led or joined (the commands' own groups)" no_group_left
check "end: no process names the test's folder or its mq-test markers" names_nothing
if ! no_strays 2>"$ROOT_TMP/strays.txt"; then echo "left over in the test's process group:"; cat "$ROOT_TMP/strays.txt"; fi
if ! no_group_left 2>"$ROOT_TMP/groups-left.txt"; then echo "left over in the commands' own groups:"; cat "$ROOT_TMP/groups-left.txt"; fi
names_nothing || true

echo "remote-mac: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
