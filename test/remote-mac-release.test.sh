#!/bin/bash
# The release audit of the transport on macOS: no stall, no crash path.
# Run: bash test/remote-mac-release.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-world.sh"

# a source repository with two commits and a day-old one, for the refs these checks push
Q="$ROOT_TMP/perrun"; mkdir -p "$Q/root/run" "$Q/src"
git init -q "$Q/src" && git init -q --bare "$Q/root/repo.git"
echo ONE > "$Q/src/tree.txt" && g -C "$Q/src" add -A && g -C "$Q/src" commit -q -m one; SHA_A="$(git -C "$Q/src" rev-parse HEAD)"
echo TWO > "$Q/src/tree.txt" && g -C "$Q/src" commit -q -am two; SHA_B="$(git -C "$Q/src" rev-parse HEAD)"
OLD_SHA="$(GIT_COMMITTER_DATE='2020-01-01T00:00:00' g -C "$Q/src" commit-tree -m old "$(git -C "$Q/src" rev-parse 'HEAD^{tree}')")"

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


mac_finish
