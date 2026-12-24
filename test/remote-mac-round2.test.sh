#!/bin/bash
# The second audit of the transport and the runners on macOS: hung git, clock steps, stops that race the result.
# Run: bash test/remote-mac-round2.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-world.sh"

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


mac_finish
