#!/bin/bash
# Tests of the macOS side of remote/: the watchdog that goes in front of every call (watchdog.sh), agent.sh (stale-call cleanup, probe, prune, start,
# poll, stop) and runner.sh (the run's own limits). No network; every process the test starts is ended by pid at the end.
# Run: bash test/remote-mac.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"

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
JOB_CONTROLLER='box-1'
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
check "job file: the controller's name is in the owner marker" grep -qx 'controller=box-1' "$K/root/wt/t/.zz-owner"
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


mac_finish
