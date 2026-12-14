#!/bin/bash
# Tests of the macOS side of remote/: the watchdog that goes in front of every call (watchdog.sh), agent.sh (stale-call cleanup, probe, prune, start,
# poll, stop) and runner.sh (the run's own limits). No network; every process the test starts is ended by pid at the end. Run: bash test/remote-mac.test.sh
# Exit code 0 when all pass. Written for bash 3.2 (macOS) and 5.x; it runs on a macOS machine (test/run.sh).
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_DIR="$SELF_DIR/../remote"
ROOT_TMP="$(mktemp -d)"
# Every process the test starts has its pid appended to $ROOT_TMP/pids; the EXIT trap ends them by pid, never by name (other sessions' processes
# share the names). After a run that was killed (no trap): `ps -p` each pid in that file, then end it.
track() { local p; for p in "$@"; do [ -n "$p" ] && echo "$p" >> "$ROOT_TMP/pids"; done; return 0; }
cleanup() { local p; for p in $(cat "$ROOT_TMP/pids" 2>/dev/null); do kill -9 "$p" 2>/dev/null; done; rm -rf "$ROOT_TMP"; }
trap cleanup EXIT
PASS=0; FAIL=0
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; fi; }
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
wait_gone() { local i=0; while kill -0 "$1" 2>/dev/null && [ $i -lt "${2:-250}" ]; do sleep 0.2; i=$((i + 1)); done; ! kill -0 "$1" 2>/dev/null; }
wait_for() { local i=0; while ! grep -qE -- "$2" "$1" 2>/dev/null && [ $i -lt "${3:-250}" ]; do sleep 0.2; i=$((i + 1)); done; grep -qE -- "$2" "$1" 2>/dev/null; }
has() { grep -qE -- "$2" "$1"; }
# the pid of a run's command: `child` is `<pid> <start>`
cpid() { cut -d' ' -f1 "$1" 2>/dev/null; }
lacks() { ! grep -qE -- "$2" "$1" 2>/dev/null; }
# watchdog text with its limit
dog() { sed "s/@@SEC@@/$1/" "$REMOTE_DIR/watchdog.sh"; }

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
printf '#!/bin/bash\nsleep 300\n' > "$T/bin/runner.sh"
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
wait_for "$T/sleep.pid" '^[0-9]+$' 100; wait_for "$T/runner.pid" '^[0-9]+$' 100
SLEEP="$(cat "$T/sleep.pid" 2>/dev/null)"; RUNNER="$(cat "$T/runner.pid" 2>/dev/null)"; track "$SLEEP" "$RUNNER"
gone_pid() { [ -n "$1" ] && ! kill -0 "$1" 2>/dev/null; }
live_pid() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
wait_gone "$CALL" 100
check "watchdog: the call ended at its limit (3 s + 2 s grace)" dead "$CALL"
check "watchdog: its foreground sleep is gone" gone_pid "$SLEEP"
check "watchdog: the runner it started with nohup lives" live_pid "$RUNNER"
kill "$RUNNER" 2>/dev/null; pkill -P "$RUNNER" 2>/dev/null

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
printf '#!/bin/bash\nsleep 300\n' > "$C/root/bin/runner.sh"
mkfifo "$C/in1" "$C/in2"
bash -s "$MARK" < "$C/in1" > /dev/null 2>&1 &
LEFT=$!; track "$LEFT"
# a call of another shape (decoy) that is as old as the leftover
bash -s "decoy-$MARK" < "$C/in2" > /dev/null 2>&1 &
DECOY=$!; track "$DECOY"
exec 7> "$C/in1" 8> "$C/in2"       # the scripts arrive, their stdin stays open (the client has died, sshd keeps the pipe)
printf 'sleep 301 &\necho $! > "%s/kid.pid"\nnohup bash "%s/root/bin/runner.sh" </dev/null >/dev/null 2>&1 &\necho $! > "%s/runner.pid"\nwait\n' "$C" "$C" "$C" >&7
printf 'wait\n' >&8
wait_for "$C/kid.pid" '^[0-9]+$' 100; wait_for "$C/runner.pid" '^[0-9]+$' 100
KID="$(cat "$C/kid.pid" 2>/dev/null)"; CRUNNER="$(cat "$C/runner.pid" 2>/dev/null)"; track "$KID" "$CRUNNER"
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
check "cleanup: one mq-cleanup line, naming the pid" has "$C/p2.out" "^mq-cleanup: stopped leftover agent call pid $LEFT \\(age [0-9]+ min, [0-9]+ processes\\)"
check "cleanup: the log has the line too" has "$C/root/agent-cleanup.log" "pid $LEFT "
# probe runs it as well: the decoy's shape, now listed, goes; the answer stays whole
agent probe TEST_BOOT_CMD="bash -s decoy-$MARK" TEST_STALE_LONG_SEC=1 > "$C/p3.out" 2>&1
check "cleanup: probe runs it too (the second call, now listed, is stopped)" dead "$DECOY"
check "cleanup: and the runner still lives" live_pid "$CRUNNER"
check "cleanup: probe still answers" has "$C/p3.out" '^host='
agent probe TEST_BOOT_CMD="bash -s $MARK" TEST_STALE_LONG_SEC=1 > "$C/p4.out" 2>&1
lacks_p4() { lacks "$C/p4.out" 'mq-cleanup'; }; check "cleanup: and finds nothing more to stop" lacks_p4
kill "$CRUNNER" 2>/dev/null; pkill -P "$CRUNNER" 2>/dev/null
exec 7>&- 8>&-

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
stop_stub() { pkill -KILL -P "$1" 2>/dev/null; kill -KILL "$1" 2>/dev/null; }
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
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_PREFIX='zz'
JOB_PATH_APPEND='~/mq-test-bin:/mq-test-abs'
export MQ_TEST_ENV='from-job-file'
JOB_CMD=(bash -c 'i=0; while [ ! -f "\$1/peak" ] && [ \$i -lt 150 ]; do sleep 0.2; i=\$((i + 1)); done; echo "rr=\$MQ_REMOTE_RUN"; echo "env=\$MQ_TEST_ENV"; echo "path=\$PATH"' x '$RD5')
EOS
bash "$REMOTE_DIR/runner.sh" "$RD5" </dev/null >/dev/null 2>&1 &
RUN5=$!; track "$RUN5"
wait_for "$RD5/exit" '^[0-9]+$' 300
check "peak: the run ended with exit 0" has "$RD5/exit" '^0$'
check "peak: the command saw MQ_REMOTE_RUN" has "$RD5/log" '^rr=20261213-120000-abcd$'
check "job file: an export line reaches the command" has "$RD5/log" '^env=from-job-file$'
check "job file: PathAppend is appended to PATH, a leading ~/ meaning HOME" bash -c "grep '^path=' '$RD5/log' | grep -qF ':$HOME/mq-test-bin:/mq-test-abs'"
check "job file: the prefix names the owner marker (.zz-owner, not .mq-owner)" bash -c "[ -f '$K/root/wt/t/.zz-owner' ] && [ ! -e '$K/root/wt/t/.mq-owner' ]"
peak_ok() { local v; v="$(cat "$RD5/peak" 2>/dev/null)"; case "$v" in ''|*[!0-9]*) return 1 ;; esac; [ "$v" -ge 1 ] && [ "$v" -lt 2048 ]; }
check "peak: <run>/peak is a whole number of MB, 1 or more and under 2048 for a small command" peak_ok
env ACTION=poll ROOT="$K/root" RUN_ID=20261213-120000-abcd OFFSET=0 bash "$REMOTE_DIR/agent.sh" > "$K/poll.out" 2>&1
poll_peak() { local f; f="$(grep '^RC|' "$K/poll.out" | tail -1 | awk -F'|' '{print $8}')"; [ -n "$f" ] && [ "$f" = "$(cat "$RD5/peak")" ]; }
check "peak: the poll line carries it as its 8th field" poll_peak
check "peak: no temp file is left in the run folder" lacks <(ls "$RD5") '^peak\.tmp$'

# ---- 5b. the usage of a run (docs/transport.md, "Usage"), with the hang rule off (JOB_IDLE_SECONDS unset): the sampler runs all the same ----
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
check "usage: no temp or lock folder is left in the run folder" lacks <(ls "$RDA") '^(usage\.tmp|ulock|times\.[01])$'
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
write_job() {     # $1 run id, $2 worktree, $3 the command (bash words), to $W/job-$1.sh
  cat > "$W/job-$1.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$W/root'
JOB_WORKTREE='$2'
JOB_REF='wip/t'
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
start_run() { env ACTION=start ROOT="$W/root" RUN_ID="$1" RUNNER_B64="$(b64 "$2")" JOB_B64="$(b64 "$W/job-$1.sh")" bash "$REMOTE_DIR/agent.sh"; }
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
marked() { pgrep -f "$1" 2>/dev/null | grep -v "^$$\$" | head -1; }
# the processes of a command's group are gone: the runner ends the group (TERM, then KILL after 5 s) and writes the exit file when the leader has gone, so a straggler of the group
# may still be on its way out when the exit file appears (under load): wait, bounded, on the event (nothing with the marker left)
unmarked() { local i=0; while [ -n "$(marked "$1")" ] && [ $i -lt 150 ]; do sleep 0.2; i=$((i + 1)); done; [ -z "$(marked "$1")" ]; }
RH=20261213-160000-aaa1; RDH="$W/root/run/$RH"
start_with "$RH" h1 "bash -c 'while :; do echo beat; sleep 1; done # hungmark-aaa1'" "$(printf 'JOB_IDLE_SECONDS=6\nJOB_IDLE_CPU=1')"
wait_for "$RDH/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDH/child")"
wait_for "$RDH/exit" '^[0-9]+$' 300
check "hung: the run ends with exit 124 (not 3, not the command's)" has "$RDH/exit" '^124$'
check "hung: the reason is in infra: 'hung: no CPU for N s (tree: ...)' with a process of the group named" has "$RDH/infra" '^hung: no CPU for [0-9]+ s \(tree: .+ [0-9]+ [0-9.]+ s'
check "hung: a hung file, and no stop was involved" [ -f "$RDH/hung" -a ! -f "$RDH/stop" ]
check "hung: its output kept coming (the log has beats): output is not progress" has "$RDH/log" '^beat$'
check "hung: the log says why" has "$RDH/log" '^remote: stopped: hung: no CPU for '
hung_gone() { unmarked hungmark-aaa1 && [ ! -d "$W/root/lock/h1" ]; }
check "hung: the whole process group was ended (nothing with the command's word is left) and the lock is freed" hung_gone
PL="$(env ACTION=poll ROOT="$W/root" RUN_ID="$RH" OFFSET=0 bash "$REMOTE_DIR/agent.sh" | grep '^RC|' | tail -1 | awk -F'|' '{print $3 "|" $7}')"
check "hung: the poll line carries exit 124 and the reason (what the follower reads)" bash -c "case '$PL' in '124|hung: no CPU for '*) exit 0 ;; *) exit 1 ;; esac"

RL=20261213-160001-aaa2; RDL="$W/root/run/$RL"
start_with "$RL" l1 "bash -c 'while :; do echo x; sleep 1; done # limitmark-aaa2'" "$(printf 'JOB_LIMIT=5\nJOB_IDLE_SECONDS=0')"
wait_for "$RDL/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDL/child")"
wait_for "$RDL/exit" '^[0-9]+$' 300
check "limit: the runner ends the command itself at JOB_LIMIT: exit 124" [ "$(val "$RDL/exit")" = 124 ]
check "limit: the reason is 'time limit 5 s', a limit file, no stop file" [ "$(val "$RDL/infra")" = 'time limit 5 s' -a -f "$RDL/limit" -a ! -f "$RDL/stop" ]
check "limit: its process group is gone" unmarked limitmark-aaa2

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
start_with "$RS" s1 "bash -c 'sleep 120 # handmark-aaa4'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS" WHY=hand bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS.out" 2>&1
wait_for "$RDS/exit" '^[0-9]+$' 100
check "stop by hand: exit 130" [ "$(val "$RDS/exit")" = 130 ]
check "stop by hand: the reason 'stopped by hand: -Stop' and the stop file says hand" [ "$(val "$RDS/infra")" = 'stopped by hand: -Stop' -a "$(val "$RDS/stop")" = hand ]
check "stop by hand: its process group is gone" unmarked handmark-aaa4
RS2=20261213-160004-aaa5; RDS2="$W/root/run/$RS2"
start_with "$RS2" s2 "bash -c 'sleep 120 # plainmark-aaa5'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS2/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS2/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS2" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS2.out" 2>&1
wait_for "$RDS2/exit" '^[0-9]+$' 100
check "stop (any other kind): exit 3 and 'stopped by -Stop' as before (the follower's own limit stop, an internal stop)" [ "$(val "$RDS2/exit")" = 3 -a "$(val "$RDS2/infra")" = 'stopped by -Stop' ]

# ---- 11. Q7 round 0: a runner that dies takes its command with it (H3), a run whose runner is gone is closed (M6), a full disk still ends the run (M5) ----
pstart_of() { ps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
# H3: kill -9 of the runner (no trap runs): its command, in a process group of its own, must not go on with no limit and no watchdog
RK=20261214-170000-aaa1; RDK="$W/root/run/$RK"
start_with "$RK" k1 "bash -c 'sleep 120 # killmark-aaa1'" "JOB_IDLE_SECONDS=0"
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
start_with "$RK2" k2 "bash -c 'sleep 120 # killmark-aaa3'" "JOB_IDLE_SECONDS=0"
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
bash -c 'sleep 300; : "$0"' "$W/root/run/$RM3/bin/runner.sh" & LIVER=$!; track "$LIVER"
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
# list it cannot read). A stub `ps` first in the runner's PATH fails only the watchdog's sample (the call that asks for pgid); the command is idle, so the old code would
# have ended it as hung after the 4 s window.
mkdir -p "$W/stubps"
cat > "$W/stubps/ps" <<'EOS'
#!/bin/bash
case "$*" in *pgid=*) exit 1 ;; esac
exec /bin/ps "$@"
EOS
chmod +x "$W/stubps/ps"
QA=20261214-180000-ddd1; RDQA="$W/root/run/$QA"
start_with "$QA" qa1 "bash -c 'sleep 14; echo done-failps # failpsmark-ddd1'" "$(printf 'JOB_IDLE_SECONDS=4\nJOB_IDLE_CPU=1\nexport PATH="%s:$PATH"' "$W/stubps")"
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
start_with "$QP" qp1 "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$GOP'" "$(printf 'JOB_IDLE_SECONDS=0\nexport PATH="%s:$PATH"' "$W/stubps3")"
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
eval "$(sed -n '/^pstart() /p;/^tree_pids() /p;/^tree_procs()/,/^}/p;/^signal_procs()/,/^}/p;/^procs_alive()/,/^}/p;/^killtree()/,/^}/p' "$REMOTE_DIR/runner.sh")"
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

# ---- 7. submodules: the runner builds each one from repo.git (refs wipsub/<worktree>/<key of its path>), nested ones too, never from the URL ----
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
git -C "$M/inner" push -q "$M/root/repo.git" "HEAD:refs/heads/wipsub/t/$(sub_key_of libs/sub/inner)"
git -C "$M/sub" push -q "$M/root/repo.git" "HEAD:refs/heads/wipsub/t/$(sub_key_of libs/sub)"
git -C "$M/par" push -q "$M/root/repo.git" HEAD:refs/heads/wip/t
sub_job() {     # $1 run id, $2 the command words
  cat > "$M/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$M/root'
JOB_WORKTREE='t'
JOB_REF='wip/t'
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
git -C "$M/sub" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wipsub/t/$(sub_key_of libs/sub)"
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
RM3="$M/root/run/20261214-100002-cccc"
sub_job 20261214-100002-cccc "true"
bash "$REMOTE_DIR/runner.sh" "$RM3" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RM3/exit" '^[0-9]+$' 300
check "submodules: a gitlink whose commit was never pushed is not synced and the run goes on (the command runs)" bash -c "grep -q '^0\$' '$RM3/exit' && grep -q 'submodule libs/sub not synced' '$RM3/log'"

echo "remote-mac: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
