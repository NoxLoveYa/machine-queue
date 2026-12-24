# The build root the runner suites share the shape of (sourced after mac-fixture.sh): $W with a repo.git, a job file and a start as the controller makes them.
W="$ROOT_TMP/swap"; mkdir -p "$W/root/run" "$W/root/bin" "$W/src"      # (bin: the agent's `prepare` makes it, the start under test does not)
git init -q "$W/src" && git -C "$W/src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x \
  && git init -q --bare "$W/root/repo.git" && git -C "$W/src" push -q "$W/root/repo.git" HEAD:refs/heads/wip/t
b64() { base64 < "$1" | tr -d '\n'; }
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
# START_PATH (a folder of stubs, set around one start): the runner and everything it starts inherit it in front of PATH (the job's `Env` reaches the command only, never the runner)
start_run() { ( [ -z "$START_PATH" ] || export PATH="$START_PATH:$PATH"; env ACTION=start ROOT="${CUR_ROOT:-$W/root}" RUN_ID="$1" RUNNER_B64="$(b64 "$2")" JOB_B64="$(b64 "$W/job-$1.sh")" bash "$REMOTE_DIR/agent.sh" ); }
# one run with the job file's limits shortened, started the way the controller starts it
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
# a run whose runner is gone, made by hand
DEADPID=61000; while kill -0 "$DEADPID" 2>/dev/null; do DEADPID=$((DEADPID + 1)); done
mkrun() {     # $1 run id, $2 pid file text, $3 heartbeat age in seconds, $4 child file text ('' = none); makes the folder $W/root/run/$1 with a job file
  local d="$W/root/run/$1"; mkdir -p "$d"
  write_job "$1" "m6-$1" true; cp "$W/job-$1.sh" "$d/job.sh"
  printf %s "$2" > "$d/pid"; : > "$d/log"; echo 1 > "$d/heartbeat"
  touch -t "$(date -v-"$3"S +%Y%m%d%H%M.%S)" "$d/heartbeat"
  [ -n "$4" ] && printf %s "$4" > "$d/child"
  return 0
}
