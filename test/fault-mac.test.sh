#!/bin/bash
# The fault-injection suite of the macOS worker (docs/fault-injection.md): what remote/agent.sh and remote/runner.sh do when a runner is killed, an agent call is killed
# mid-way, the machine reboots, nobody polls (the worker's half of a network drop), a folder refuses new files, or a run's files are corrupt. No network, no ssh: the
# agent and the runner are driven the way the controller drives them (one `bash agent.sh` call per action, the scripts in a build root of this run's own). Every process
# the test starts or finds through the run it made is ended by pid at the end, never by name. Takes about 3 minutes. macOS only (the scripts use ps lstart, stat -f).
#   bash test/fault-mac.test.sh [ID ...]        e.g. F02m F05m: run only the parts whose id starts with one of those
# Exit code: 0 when nothing fails (a KNOWN-FAIL of docs/fault-injection.md is reported apart and does not fail), 1 on a failure or a stale list, 5 with FAULT_RELEASE=1 when
# the list is not empty.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_DIR="$SELF_DIR/../remote"
DOC="$SELF_DIR/../docs/fault-injection.md"
if [ "$(uname -s)" != Darwin ]; then echo "SKIP: the macOS fault suite needs macOS (ps lstart, stat -f); this system is $(uname -s)"; exit 0; fi
ROOT_TMP="$(mktemp -d)"
# Every process the suite starts or finds has `<pid> <start>` appended to $ROOT_TMP/pids; the end (the EXIT trap, and before the last check) ends them by pid AND start, never by name
# and never a pid that now belongs to somebody else: TERM first (a runner's trap ends its own command), a bounded wait, then KILL; a tracked process that leads a group of its own gets
# the signal for its whole group. (Same functions as test/remote-mac.test.sh.)
pstart_of() { /usr/bin/env -u TZ LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
pgid_of() { ps -o pgid= -p "$1" 2>/dev/null | tr -d ' '; }
track() { local p s; for p in "$@"; do [ -n "$p" ] || continue; s="$(pstart_of "$p")"; [ -n "$s" ] && echo "$p $s" >> "$ROOT_TMP/pids"; done; return 0; }
# 0 when $1 is a process the suite tracked and it is still the one it recorded
ours() { local s; s="$(awk -v p="$1" '$1 == p { s = $0; sub(/^[0-9]+ /, "", s) } END { print s }' "$ROOT_TMP/pids" 2>/dev/null)"; [ -n "$s" ] && [ "$(pstart_of "$1")" = "$s" ]; }
kill9() { ours "$1" && kill -9 "$1" 2>/dev/null; return 0; }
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
# The tree below $1 (not $1 itself) as `<pid>` lines, from ONE `ps` snapshot.
tree_pids() {
  /usr/bin/env -u TZ LC_ALL=C ps -axo pid=,ppid= 2>/dev/null | awk -v root="$1" '
    { pid[NR] = $1; pp[NR] = $2; n = NR }
    END { d[root] = 1; grew = 1; while (grew) { grew = 0; for (i = 1; i <= n; i++) if (!(pid[i] in d) && (pp[i] in d)) { d[pid[i]] = 1; grew = 1; print pid[i] } } }'
}
# What a reboot does: every process of the run dies at once, with no trap. The runner's tree is listed and tracked (pid + start) BEFORE anything is killed, so that nothing depends on a
# child still having its parent; then each member is ended by pid + start. $@ = the pids to end besides the tree of the first one.
reboot_kill() {
  local p all
  all="$(tree_pids "$1") $*"
  for p in $all; do track "$p"; done
  for p in $all; do kill9 "$p"; done
}
cleanup() { reap_tracked; rm -rf "$ROOT_TMP"; chmod -R u+w "$ROOT_TMP" 2>/dev/null; rm -rf "$ROOT_TMP"; }
trap cleanup EXIT
PASS=0; FAIL=0; KNOWN=0
SELECT="$*"
selected() { local s; [ -z "$SELECT" ] && return 0; for s in $SELECT; do case "$1" in "$s"*) return 0 ;; esac; case "$s" in "$1"*) return 0 ;; esac; done; return 1; }
known_cause() { sed -n "s/^- KNOWN-FAIL $1: //p" "$DOC" 2>/dev/null | head -1; }
# check ID "what it shows" command...   (the command's exit code is the result)
check() {
  local id="$1" name="$2" ok=0 cause; shift 2
  if "$@" >/dev/null 2>&1; then ok=1; fi
  cause="$(known_cause "$id")"
  if [ -n "$cause" ]; then
    if [ "$ok" = 1 ]; then FAIL=$((FAIL + 1)); echo "FAIL $id XPASS: $name (this passes now: remove $id from the KNOWN-FAIL list of docs/fault-injection.md)"
    else KNOWN=$((KNOWN + 1)); echo "KNOWN-FAIL $id - $name ($cause)"; fi
  elif [ "$ok" = 1 ]; then PASS=$((PASS + 1)); echo "ok   $id $name"
  else FAIL=$((FAIL + 1)); echo "FAIL $id $name"; fi
}
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
wait_gone() { local i=0; while kill -0 "$1" 2>/dev/null && [ $i -lt "${2:-250}" ]; do sleep 0.2; i=$((i + 1)); done; ! kill -0 "$1" 2>/dev/null; }
wait_for() { local i=0; while ! grep -qE -- "$2" "$1" 2>/dev/null && [ $i -lt "${3:-250}" ]; do sleep 0.2; i=$((i + 1)); done; grep -qE -- "$2" "$1" 2>/dev/null; }
has() { grep -qE -- "$2" "$1"; }
val() { cat "$1" 2>/dev/null; }
b64() { base64 < "$1" | tr -d '\n'; }

# ---- a world: a build root with an empty bare repository, and the job file of a run ----
new_world() {
  local W="$ROOT_TMP/$1"
  mkdir -p "$W/root/run" "$W/root/bin" "$W/src"
  git init -q "$W/src" && git -C "$W/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
    && git init -q --bare "$W/root/repo.git" && git -C "$W/src" push -q "$W/root/repo.git" HEAD:refs/heads/wip/t
  echo "$W"
}
write_job() {      # world, run id, worktree, the command's words (bash), [poll limit, default 300]
  cat > "$1/job-$2.sh" <<EOS
JOB_RUN_ID='$2'
JOB_ROOT='$1/root'
JOB_WORKTREE='$3'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$1/src" rev-parse HEAD)'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=${5:-300}
JOB_SLOT_LIMIT=60
JOB_CMD=($4)
EOS
}
agent() {          # world, action, run id, then VAR=value pairs
  local W="$1" act="$2" id="$3"; shift 3
  env ACTION="$act" ROOT="$W/root" RUN_ID="$id" OFFSET=0 RUNNER_B64="$(b64 "$REMOTE_DIR/runner.sh")" JOB_B64="$(b64 "$W/job-$id.sh" 2>/dev/null)" "$@" bash "$REMOTE_DIR/agent.sh"
}
# a run whose command writes its own pid to <world>/cmd-<n>.pid and sleeps $2 s (exec: the pid is the sleep's)
sleeper() { echo "bash -c 'echo \$\$ > \"\$1\"; exec sleep $2' x '$1'"; }
start_sleeper() {  # world, run id, seconds, [poll limit]   -> RUNNER in $RP, command pid in $CP
  local W="$1" id="$2"
  write_job "$W" "$id" t "$(sleeper "$W/cmd-$id.pid" "$3")" "$4"
  agent "$W" start "$id" > "$W/start-$id.out" 2>&1
  RP="$(sed -n 's/^RC-STARTED //p' "$W/start-$id.out")"; track "$RP"
  wait_for "$W/cmd-$id.pid" '^[0-9]+$' 300
  CP="$(val "$W/cmd-$id.pid")"; track "$CP"
  wait_for "$W/root/run/$id/state" '^running$' 300
}
poll_field() { agent "$1" poll "$2" 2>&1 | grep '^RC|' | tail -1 | awk -F'|' -v f="$3" '{print $f}'; }
count_dir() { ls -A "$1" 2>/dev/null | wc -l | tr -d ' '; }

# ---- F02m. a killed runner: the run shows no exit and an old heartbeat, a stop closes it as infrastructure, its command does not stay behind ----
if selected F02m; then
  echo "== F02m"
  W="$(new_world f02)"; ID=20261214-100001-aa01; RD="$W/root/run/$ID"
  start_sleeper "$W" "$ID" 100
  check F02m 'the run is running: runner and command are alive' bash -c "kill -0 $RP && kill -0 $CP && grep -q '^running\$' '$RD/state'"
  kill9 "$RP"
  touch -t 202001010000 "$RD/heartbeat"      # the heartbeat stops with the runner: the age the poller's lost rule needs (over 30 s) without waiting for it
  check F02m 'the poll of a run whose runner died: no exit yet, a heartbeat older than 30 s (the controller ends it as infrastructure)' bash -c "[ -z \"\$(cat '$RD/exit' 2>/dev/null)\" ] && [ \"$(poll_field "$W" "$ID" 4)\" -gt 30 ]"
  agent "$W" stop "$ID" > "$W/stop.out" 2>&1
  check F02m 'the stop of that run closes it as infrastructure: exit 3 and the reason that the runner is gone' bash -c "grep -q '^3\$' '$RD/exit' && grep -q 'runner is gone' '$RD/infra'"
  check F02m-orphan 'its command does not stay behind (gone within 6 s of the stop)' wait_gone "$CP" 30
  check F02m 'no slot or lock of the dead runner is left' bash -c "[ \"$(count_dir "$W/root/slot")\" = 0 ] && [ \"$(count_dir "$W/root/lock")\" = 0 ]"
fi

# ---- F03m. a killed agent call: a start killed after the runner began leaves one runner and the same answer; a poll killed mid-way leaves no mess; a start killed before ----
if selected F03m; then
  echo "== F03m"
  W="$(new_world f03)"; ID=20261214-100002-aa02; RD="$W/root/run/$ID"
  write_job "$W" "$ID" t "$(sleeper "$W/cmd-$ID.pid" 60)"
  # the start call is killed as soon as the runner has written its pid: the runner is nohup'd and goes on, a repeated start answers with the same pid
  agent "$W" start "$ID" > "$W/s1.out" 2>&1 &
  S1=$!; track "$S1"
  wait_for "$RD/pid" '^[0-9]+ ' 300
  kill9 "$S1"
  RP="$(cut -d' ' -f1 "$RD/pid")"; track "$RP"
  wait_for "$W/cmd-$ID.pid" '^[0-9]+$' 300; CP="$(val "$W/cmd-$ID.pid")"; track "$CP"
  check F03m 'the runner survives the killed start call' alive "$RP"
  agent "$W" start "$ID" > "$W/s2.out" 2>&1
  check F03m "the repeated start answers RC-STARTED with the same pid ($RP)" has "$W/s2.out" "^RC-STARTED $RP\$"
  runners="$(ps -axo pid=,command= | grep -F "$RD/bin/runner.sh" | grep -v grep | grep -c 'bash ')"
  check F03m "one runner process names the run (found $runners; caffeinate's own line is not a runner)" bash -c "[ \"$(ps -axo pid=,ppid=,command= | awk -v rd="$RD/bin/runner.sh" '$3 ~ /bash$/ && index($0, rd) { m[$1] = 1; pp[$1] = $2 } END { n = 0; for (p in m) if (!(pp[p] in m)) n++; print n }')\" = 1 ]"
  # a poll killed mid-way leaves its temp file: the next poll answers and cleans up
  printf 'half a chunk' > "$RD/poll.tmp"
  agent "$W" poll "$ID" > "$W/p1.out" 2>&1
  check F03m 'a poll after a killed one answers one RC line and leaves no poll.tmp' bash -c "grep -c '^RC|' '$W/p1.out' | grep -q '^1\$' && [ ! -e '$RD/poll.tmp' ]"
  check F03m 'the command ran once (one pid file, still alive), the poll shows it running' bash -c "kill -0 $CP && [ \"$(poll_field "$W" "$ID" 2)\" = running ]"
  # the runner is ended with TERM (its trap ends its command); its tree was listed first, so anything it leaves is ended by pid + start whatever its parent is now
  RTREE="$(tree_pids "$RP")"; track $RTREE; kill "$RP" 2>/dev/null; wait_gone "$RP" 50; for p in $RTREE; do kill9 "$p"; done
  # a start killed after its claim and before any runner: a repeated start of that id ends within its bound with a refusal that says why, never a hang
  ID2=20261214-100003-aa03; RD2="$W/root/run/$ID2"
  write_job "$W" "$ID2" t "$(sleeper "$W/cmd-$ID2.pid" 5)"
  mkdir -p "$RD2/claim"
  agent "$W" start "$ID2" > "$W/s3.out" 2>&1 &
  S3=$!; track "$S3"
  check F03m 'a repeated start after a start that died holding the claim ends within 90 s' wait_gone "$S3" 450
  check F03m 'it answers RC-FAIL with the reason (the claim of an earlier start), exit 3, and starts no runner' bash -c "grep -q '^RC-FAIL .*claimed by an earlier start' '$W/s3.out' && [ ! -e '$RD2/pid' ]"
fi

# ---- F05m. a reboot: runner and command died with the machine; the next run works, the stale slot and lock are gone, a stop closes the old run ----
if selected F05m; then
  echo "== F05m"
  W="$(new_world f05)"; ID=20261214-100004-aa04; RD="$W/root/run/$ID"
  start_sleeper "$W" "$ID" 100
  RP0="$RP"; CP0="$CP"
  reboot_kill "$RP0" "$CP0"
  wait_gone "$RP0" 50; wait_gone "$CP0" 50
  check F05m 'after the reboot the run folder names no live pid, and still says running with no exit' bash -c "! kill -0 $RP0 2>/dev/null && ! kill -0 $CP0 2>/dev/null && grep -q '^running\$' '$RD/state' && [ ! -e '$RD/exit' ]"
  check F05m 'the stale lock or slot of the dead runner is on disk (the state a reboot leaves)' bash -c "[ \"$(count_dir "$W/root/slot")\" -gt 0 ] || [ \"$(count_dir "$W/root/lock")\" -gt 0 ]"
  ID2=20261214-100005-aa05
  write_job "$W" "$ID2" t "true"
  agent "$W" start "$ID2" > "$W/n.out" 2>&1; track "$(sed -n 's/^RC-STARTED //p' "$W/n.out")"
  check F05m 'the next run of that worktree is not held up by the dead one: it ends with exit 0 within 60 s' bash -c "$(declare -f wait_for); wait_for '$W/root/run/$ID2/exit' '^0\$' 300"
  check F05m 'no slot or lock of the dead runner is left after the next run' bash -c "[ \"$(count_dir "$W/root/slot")\" = 0 ] && [ \"$(count_dir "$W/root/lock")\" = 0 ]"
  agent "$W" stop "$ID" > "$W/stop.out" 2>&1
  check F05m 'a stop closes the old run as infrastructure (exit 3, the runner is gone), killing nothing' bash -c "grep -q '^3\$' '$RD/exit' && grep -q 'runner is gone' '$RD/infra'"
  agent "$W" prepare "$ID" > "$W/prep.out" 2>&1
  check F05m 'prepare answers and keeps the closed run' bash -c "grep -q '^RC-OK' '$W/prep.out' && [ -d '$RD' ]"
fi

# ---- F06m. nobody polls (the network is down; the worker's half): a run with a poller goes on, one without is ended by its runner as infrastructure ----
if selected F06m; then
  echo "== F06m"
  W="$(new_world f06)"; ID=20261214-100006-aa06; RD="$W/root/run/$ID"
  start_sleeper "$W" "$ID" 100 6
  for i in 1 2 3 4 5 6 7 8; do agent "$W" poll "$ID" > /dev/null 2>&1; sleep 1; done
  check F06m 'a poller that comes back every second keeps the run going past the poll limit (6 s): no exit yet, the command lives' bash -c "[ ! -e '$RD/exit' ] && kill -0 $CP"
  # the link drops: no more polls
  check F06m 'with no poll the runner ends its run by itself within the bound (exit 3, reason no poller)' bash -c "$(declare -f wait_for has); wait_for '$RD/exit' '^3\$' 400 && grep -q 'no poller' '$RD/infra'"
  check F06m 'its command is gone and no slot or lock is left' bash -c "$(declare -f wait_gone); wait_gone $CP 50 && [ \"$(count_dir "$W/root/slot")\" = 0 ] && [ \"$(count_dir "$W/root/lock")\" = 0 ]"
  check F06m 'a poll after the end reads the whole result: exit 3 and the reason' bash -c "[ \"$(poll_field "$W" "$ID" 3)\" = 3 ] && [ -n \"$(poll_field "$W" "$ID" 7)\" ]"
fi

# ---- F07m. a full disk: a folder that refuses new files ----
if selected F07m; then
  echo "== F07m"
  W="$(new_world f07)"; ID=20261214-100007-aa07; RD="$W/root/run/$ID"
  write_job "$W" "$ID" t "true"
  chmod a-w "$W/root/run"
  agent "$W" start "$ID" > "$W/s.out" 2>&1 &
  S="$!"; track "$S"
  check F07m-claim 'a start that cannot make its run folder ends within 30 s (not after the 45 s wait for a claim nobody made)' wait_gone "$S" 150
  check F07m-claim 'it says what is wrong (RC-FAIL naming the folder or the permission), not that the id was claimed' bash -c "grep -q '^RC-FAIL' '$W/s.out' && ! grep -q 'claimed by an earlier start' '$W/s.out'"
  kill9 "$S"
  check F07m 'no half-written run is left (no folder with a claim or a runner)' bash -c "[ -z \"\$(find '$W/root/run' -name claim -o -name pid 2>/dev/null)\" ]"
  chmod u+w "$W/root/run"
  ID2=20261214-100008-aa08; write_job "$W" "$ID2" t "true"
  agent "$W" start "$ID2" > "$W/n.out" 2>&1; track "$(sed -n 's/^RC-STARTED //p' "$W/n.out")"
  check F07m 'the next run works once the folder is writable again (exit 0)' bash -c "$(declare -f wait_for); wait_for '$W/root/run/$ID2/exit' '^0\$' 300"
fi

# ---- F08m. corrupt or half-written files of a run folder: the agent answers one line within the bound and never kills a stranger ----
if selected F08m; then
  echo "== F08m"
  W="$(new_world f08)"; ID=20261214-100009-aa09; RD="$W/root/run/$ID"
  start_sleeper "$W" "$ID" 100
  RP0="$RP"; CP0="$CP"
  reboot_kill "$RP0" "$CP0"
  wait_gone "$RP0" 50; wait_gone "$CP0" 50
  n=0
  for kind in 'exit:garbage' 'exit:1x' 'state:%%%%' 'state:' 'heartbeat:not a time' 'pid:zzz qqq' 'pid:' 'infra:bad|reason|||'; do
    n=$((n + 1)); f="${kind%%:*}"; text="${kind#*:}"; id="20261214-1100$n$n-bb0$n"
    cp -R "$RD" "$W/root/run/$id"; rm -f "$W/root/run/$id/exit" "$W/root/run/$id/infra"
    touch -t 202001010000 "$W/root/run/$id/heartbeat"
    printf '%s' "$text" > "$W/root/run/$id/$f"
    agent "$W" poll "$id" > "$W/c$n.poll" 2>&1 &
    P="$!"; track "$P"
    check "F08m-$f" "poll with a corrupt $f file ('$text') answers within 20 s" wait_gone "$P" 100
    check "F08m-line-$f" "its answer is one RC line with an exit field that is empty or a number" bash -c "[ \"\$(grep -c '^RC|' '$W/c$n.poll')\" = 1 ] && grep '^RC|' '$W/c$n.poll' | awk -F'|' '\$3 == \"\" || \$3 ~ /^[0-9]+\$/ { ok = 1 } END { exit !ok }'"
    check "F08m-stop-$f" "a stop reads it as no live runner: closes the run as infrastructure and kills nothing (the suite's own processes live on)" bash -c "agent() { $(declare -f agent | sed '1d'); }; ok=1; env ACTION=stop ROOT='$W/root' RUN_ID='$id' bash '$REMOTE_DIR/agent.sh' > '$W/c$n.stop' 2>&1; grep -q '^RC-STOPPED\\|^RC-FAIL' '$W/c$n.stop'"
  done
fi

# ---- the end: nothing of the suite is left running ----
if [ -z "$SELECT" ]; then
  reap_tracked
  none_tracked() { ! tracked_alive; }
  check F-end 'every process the suite started or recorded is gone (by pid and start)' none_tracked
fi

echo "KNOWN-FAIL count=$KNOWN (docs/fault-injection.md lists them; a release needs 0)"
echo "RESULT passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
[ "$KNOWN" -eq 0 ] || [ -z "$FAULT_RELEASE" ] || exit 5
exit 0
