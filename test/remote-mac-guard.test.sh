#!/bin/bash
# A runner that dies and the hang guard's audit findings on the macOS runner.
# Run: bash test/remote-mac-guard.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-world.sh"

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
wait_file "$RDQM/tickdone" 300      # the stalled tick (a final line that did not wait for it is overwritten by it) has finished: the hook says so
check "final line vs the last tick (M4): the run ended with exit 0 and the usage's last word is the final line (final=1), nothing left over" bash -c "[ \"\$(cat '$RDQM/exit')\" = 0 ] && grep -q '^v=1 final=1 ' '$RDQM/usage' && [ ! -e '$RDQM/ulock' ] && [ ! -e '$RDQM/usage.tmp' ]"

# 12f2. (Q8t 3) a command that ended on its own keeps its code: the first heartbeat round stalls in its tick (3 s, test hook) after it saw the child; the command ends meanwhile (exit 0) and the busy flag is
# set meanwhile, so the round that wakes writes `preempted` AFTER the wait. The run is exit 0 with no infra, not 3 (a retry on another machine of a job that had passed).
QB=20261214-180099-ddd9; RDQB="$W/root/run/$QB"
start_with "$QB" qb1 "bash -c 'i=0; while [ ! -d \"\$1/ulock\" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done' x '$RDQB'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_DELAY_IN_TICK_MS=3000')"
w=0; while [ ! -d "$RDQB/ulock" ] && [ "$w" -lt 300 ]; do sleep 0.1; w=$((w + 1)); done      # the stalled tick holds the lock: the round is asleep in it
printf 'now' > "$W/root/busy"
wait_for "$RDQB/exit" '^[0-9]+$' 600
rm -f "$W/root/busy"
wait_file "$RDQB/tickdone" 300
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


mac_finish
