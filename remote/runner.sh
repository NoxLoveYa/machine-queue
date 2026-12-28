#!/bin/bash
# runner.sh -- runs ONE job detached on a macOS worker (bash 3.2, LF). agent.sh starts it with
# `nohup caffeinate -i bash runner.sh <rundir>`. It sources <rundir>/job.sh and writes
# <rundir>/{pid,state,heartbeat,polled,log,exit,infra,result,held,peak,usage}.
# The job file (shell text the controller writes) sets JOB_* variables, the command as the array JOB_CMD, and the command's variables (the machine's
# `Env`, the project's thread variables, `mq remote -Env`) as `JOB_ENV+=(NAME=value)` lines. They reach ONLY the command (`env -- "${JOB_ENV[@]}" ...` below), never
# this script: a job's TZ, LC_ALL, JOB_LIMIT, RUNDIR or PATH cannot change what the runner reads or does. JOB_PREFIX is the project's `Prefix` (default `mq`),
# JOB_PATH_APPEND the machine's `PathAppend` (colon-separated, a leading `~/` is $HOME), appended to PATH.
# The exit file holds the command's exit code, or 3 when the runner itself ended the run (worktree locked, no slot, sync failed,
# stopped, busy flag, nobody polling, no process list): infrastructure, not a test result; then <rundir>/infra holds the reason.
RUNDIR="$1"
[ -f "$RUNDIR/job.sh" ] || exit 3
JOB_ENV=()
JOB_SUBS=()      # `key=sha` of every submodule the controller pushed for this run (M2); an older controller lists none
JOB_LFS=         # 1 = the pushed commits name Git LFS objects (they are in repo.git's store)
. "$RUNDIR/job.sh"
exec >>"$RUNDIR/log" 2>&1
# EVERY start time and process list is read through this: `ps -o lstart` follows TZ and LC_* (another zone is another text, a Japanese locale has 4 words), and a start
# that reads differently from run to run is a stranger's. The agent reads them the same way (agent.sh).
lps() { /usr/bin/env -u TZ LC_ALL=C ps "$@"; }
pstart() { lps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
# This runner is named `<pid> <start>`: -Stop, prune and the locks tell it from a stranger that was given its pid later. Its own start
# is read up to 3 times; when it stays unreadable the run ends (infrastructure) before any lock is taken (below, once finish exists).
ME_START=
for i in 1 2 3; do ME_START="$(pstart $$)"; [ -n "$ME_START" ] && break; sleep 0.3; done
[ -n "$JOB_TEST_START_UNREADABLE" ] && ME_START=      # test hook
ME="$$ $ME_START"
echo "$ME" > "$RUNDIR/pid"
date +%s > "$RUNDIR/polled"      # the poller's clock starts now
[ -n "$JOB_TEST_DISK_FULL" ] && : > "$RUNDIR/testfull"      # test hook: the run folder cannot be written (see testfull below)
eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"
[ -z "$JOB_TEST_PATH_FRONT" ] || PATH="$JOB_TEST_PATH_FRONT:$PATH"      # test hook: a folder of stubs in front of what `brew shellenv` put first (Homebrew's git)
# The machine's PathAppend goes last, so what the system provides still wins.
PFX="${JOB_PREFIX:-mq}"
IFS=: read -r -a PA <<EOF
${JOB_PATH_APPEND:-}
EOF
# $1 = a PATH: prints it with the machine's PathAppend folders at its end.
append_path() {
  local p="$1" d
  for d in "${PA[@]}"; do
    case "$d" in "~/"*) d="$HOME/${d:2}" ;; esac
    [ -n "$d" ] && p="$p:$d"
  done
  printf %s "$p"
}
PATH="$(append_path "$PATH")"
export PATH
# A `PATH=...` in the job's Env is the command's PATH alone (the runner keeps its own), and it is built the way the runner's is: brew in front of it, PathAppend at its end
# (the last PATH of the Env wins, as for `env`). The value comes last in JOB_ENV, so it also wins over a PATH the Env names after it.
for e in "${JOB_ENV[@]}"; do
  case "$e" in PATH=*) ENV_PATH="${e#PATH=}"; ENV_PATH_SET=1 ;; esac
done
if [ -n "$ENV_PATH_SET" ]; then
  [ -n "$HOMEBREW_PREFIX" ] && ENV_PATH="$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin:$ENV_PATH"
  JOB_ENV+=("PATH=$(append_path "$ENV_PATH")")
fi
export MQ_REMOTE_RUN="$JOB_RUN_ID"                         # the command knows it runs under a remote runner (the self test refuses elsewhere)
# The folder the command runs in: wt/<worktree key> (the worktree's one build folder, shared by its runs, which take its lock one at a time), or for a `per-run` checkout
# wt/<worktree key>@<n> (the lowest n whose lock is free: runs of one worktree run side by side, each in its own folder; chosen below).
WT="$JOB_ROOT/wt/$JOB_WORKTREE"
POLL_LIMIT="${JOB_POLL_LIMIT:-300}"
SLOT_LIMIT="${JOB_SLOT_LIMIT:-600}"
HELD=()
CHILD=
CHILD_START=
CMD_CODE=           # the command's own exit code once it ended on its own (nothing ended it): a later stop keeps it
USAGE_WAIT=200      # x 0.05 s: how long the final usage line waits for a sampler tick that holds the usage lock (on_stop shortens it)
INFRA_TEXT=         # the reason `infra` last recorded: the second line of `result`

log() { echo "remote: $*"; }
# Writes of the run's own files never end the runner when they fail (the disk is full): the exit file must still appear. `testfull` is the test hook (job file
# JOB_TEST_DISK_FULL): while that file exists in the run folder every write below fails, until free_room has run.
testfull() { [ -f "$RUNDIR/testfull" ]; }
# The log is the one big file of this run: when nothing else can be written its text goes, so that the reason and the exit file fit (fd 1 is in append mode: it goes on at the new end).
free_room() { : > "$RUNDIR/log" 2>/dev/null; rm -f "$RUNDIR/testfull"; }
# $1 = file, $2 = text: whole through a rename; in place when there is no room for the temp file; as the last resort after free_room. 0 = written.
put_file() {
  if ! testfull; then
    printf %s "$2" > "$1.tmp" 2>/dev/null && mv -f "$1.tmp" "$1" 2>/dev/null && return 0
    printf %s "$2" > "$1" 2>/dev/null && return 0
  fi
  free_room
  printf %s "$2" > "$1.tmp" 2>/dev/null && mv -f "$1.tmp" "$1" 2>/dev/null && return 0
  printf %s "$2" > "$1" 2>/dev/null
}
state() { testfull && return 1; printf %s "$1" > "$RUNDIR/state" 2>/dev/null; }
# The run's own `exit`, as put_file writes it, but the FIRST `exit` stays: a closer that found this runner dead (the agent's -Stop, prepare) may have written one, and a rename that replaced it
# would change a code a poller may have relayed already. The temp is linked in (ln fails when `exit` stands). $1 = the code.
# The in-place write: the file is created new (noclobber: it fails when `exit` stands, so an `exit` that appeared since the check stays).
# When the write fails after the file was created, the empty file goes (it would block the later fallbacks); an `exit` that stands with a code stays.
put_exit_new() { ( set -C; printf %s "$1" > "$RUNDIR/exit" ) 2>/dev/null || { [ -s "$RUNDIR/exit" ] || rm -f "$RUNDIR/exit"; return 1; }; }
put_exit() {
  local t="$RUNDIR/exit.run.tmp" pass
  for pass in 1 2; do
    [ -f "$RUNDIR/exit" ] && return 0
    if ! testfull; then
      if printf %s "$1" > "$t" 2>/dev/null; then ln "$t" "$RUNDIR/exit" 2>/dev/null || [ -f "$RUNDIR/exit" ] || mv -f "$t" "$RUNDIR/exit" 2>/dev/null; rm -f "$t"; fi
      [ -f "$RUNDIR/exit" ] && return 0
      put_exit_new "$1" && return 0
    fi
    [ "$pass" = 1 ] && free_room
  done
  [ -f "$RUNDIR/exit" ]
}
# What the run ends with, as soon as it is classified and before the work that comes after the command (cleanup, refs): `result` = `<code>\n<infra>`, whole through a rename. When the runner
# cannot write its own `exit` (killed, or ended by the agent's -Stop) the agent's and the watcher's closers use it instead of a fixed 3 (docs/transport/runner.md). Never fails the run.
write_result() {
  testfull && return 0
  printf '%s\n%s' "$1" "$INFRA_TEXT" > "$RUNDIR/result.tmp" 2>/dev/null && mv -f "$RUNDIR/result.tmp" "$RUNDIR/result" 2>/dev/null
  return 0
}
# The reason of an end the runner chose. When it cannot be written the log is cleared for room and the reason says `disk full on <root>`.
infra() {
  local t
  t="$(printf %s "$1" | tr '|\r\n' '   ')"
  INFRA_TEXT="$t"
  if ! testfull && printf %s "$t" > "$RUNDIR/infra" 2>/dev/null; then return 0; fi
  free_room
  printf 'disk full on %s: %s' "$JOB_ROOT" "$t" > "$RUNDIR/infra" 2>/dev/null
}
# The tree below the process $1 as `<pid>|<start>` lines, children first, from ONE `ps` snapshot (a pid that died and was given to another process cannot make a stranger's
# children look like ours: the start is part of the name). $2 = the start $1 must have (a stranger that holds the pid now has another one: no output); empty = any.
# A leader that is gone leaves nothing here: its children went to launchd (the process group still names them).
tree_procs() {
  lps -axo pid=,ppid=,lstart= 2>/dev/null | awk -v root="$1" -v rs="$2" '
    { pid[NR] = $1; ppid[NR] = $2; st[NR] = $3 " " $4 " " $5 " " $6 " " $7; n = NR }
    END {
      for (i = 1; i <= n; i++) if (pid[i] == root && (rs == "" || st[i] == rs)) r = i
      if (!r) exit
      q[1] = r; m = 1; seen[r] = 1
      for (h = 1; h <= m; h++) for (i = 1; i <= n; i++) if (!(i in seen) && ppid[i] == pid[q[h]]) { seen[i] = 1; q[++m] = i }
      for (h = m; h >= 1; h--) print pid[q[h]] "|" st[q[h]]
    }'
}
# A signal goes only to a process that still has the start its line (`<pid>|<start>`) names: $1 = the signal, $2 = the lines.
signal_procs() {
  local l
  while IFS= read -r l; do
    [ -n "$l" ] && [ "$(pstart "${l%%|*}")" = "${l#*|}" ] && kill "-$1" "${l%%|*}" 2>/dev/null
  done <<EOF
$2
EOF
}
# 0 when one of the lines is still its process (a start that cannot be read counts as alive: no proof of death).
procs_alive() {
  local l s
  while IFS= read -r l; do
    [ -n "$l" ] && kill -0 "${l%%|*}" 2>/dev/null || continue
    s="$(pstart "${l%%|*}")"; [ -z "$s" ] || [ "$s" = "${l#*|}" ] && return 0
  done <<EOF
$1
EOF
  return 1
}
# TERM to the command's whole process group (it runs in its own, `set -m` below: also a child forked while we kill) and to every process of its tree (a child that left
# the group); whatever still lives after 5 s gets KILL. $2 = the start of $1 (`child` is `<pid> <start>`): when another process holds the pid $1 now, nothing is ours (the
# group id of a group that still has a member is never given away, so a pid that is a stranger's means the group is empty) and nothing is signalled.
killtree() {
  local procs i ls
  ls="$(pstart "$1")"
  [ -n "$2" ] && [ -n "$ls" ] && [ "$ls" != "$2" ] && return 0
  procs="$(tree_procs "$1" "$2")"
  kill -TERM -- "-$1" 2>/dev/null
  signal_procs TERM "$procs"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    procs_alive "$procs" || kill -0 -- "-$1" 2>/dev/null || return 0
    sleep 0.5
  done
  kill -KILL -- "-$1" 2>/dev/null
  signal_procs KILL "$procs"
}
# A process that registers itself before it runs its program: `bash -c "$SPAWN_REG" name <file> <program> [args]` writes `<pid> <start>` of ITSELF to <file> (through a rename), then
# `exec`s the program, which keeps that pid. The pid is on record from the first instruction of the program, so a runner killed at any moment leaves nothing it cannot find
# (a record written by the parent after the fork would leave a gap).
# The record is written only with a start that could be read (a record with an empty start proves nothing, and `child` with one made a dead runner's command look like a stranger's);
# the runner writes it itself right after the fork when the process did not.
SPAWN_REG='f=$1; shift; s=$(/usr/bin/env -u TZ LC_ALL=C ps -o lstart= -p $$ 2>/dev/null | sed -E "s/^ +//; s/ +$//; s/ +/ /g"); [ -n "$s" ] && { echo "$$ $s" > "$f.tmp" && mv -f "$f.tmp" "$f"; } 2>/dev/null; exec "$@"'
CAPPED_REG="$SPAWN_REG"      # `capped` registers without the test hook's stall below
# test hook: the registration stalls (the window between the fork and the record)
[ -n "$JOB_TEST_DELAY_IN_SPAWN_MS" ] && SPAWN_REG="sleep $(awk -v ms="$JOB_TEST_DELAY_IN_SPAWN_MS" 'BEGIN { print ms / 1000 }'); $SPAWN_REG"
# One git call of the sync, as the leader of a process group of its own (`set -m`) with its `<pid> <start>` in <rundir>/sync while it runs: a runner that dies or is stopped meanwhile
# ends it (kill_sync) instead of leaving a `git fetch` writing into a worktree whose lock is freed. Returns the call's exit code.
# TERM/INT/HUP are held off from the fork until `sync` is on record (a stop in between would end the runner with the call unknown: the call would run on, into a freed worktree);
# the call itself gets them back. A stop that came meanwhile (the agent writes `stop` before it sends TERM) runs on_stop now.
run_sync() {
  local pid rc s
  trap '' TERM INT HUP
  set -m
  ( trap - TERM INT HUP; exec bash -c "$SPAWN_REG" mq-sync "$RUNDIR/sync" "$@" ) </dev/null &
  pid=$!
  set +m
  if [ ! -f "$RUNDIR/sync" ]; then
    s="$(pstart "$pid")"
    [ -n "$s" ] && { echo "$pid $s" > "$RUNDIR/sync.tmp" && mv -f "$RUNDIR/sync.tmp" "$RUNDIR/sync"; } 2>/dev/null
  fi
  trap on_stop TERM INT HUP
  [ -f "$RUNDIR/stop" ] && on_stop
  wait "$pid"; rc=$?
  rm -f "$RUNDIR/sync"
  return $rc
}
# Ends the process (and its group and tree) that <rundir>/$1 (`sync`, `capped`) names, when it is still the one it recorded (a reused pid is a stranger). 0 = it ended one. The file goes
# AFTER the kill: while the call is being ended (up to 5 s) anyone else who looks (the agent's -Stop, prepare) still finds it and waits for the same end, before it frees the worktree's lock.
kill_recorded() {
  local sf sp ss rc=1
  sf="$(cat "$RUNDIR/$1" 2>/dev/null)"; sp="${sf%% *}"; ss="${sf#* }"
  if [ -n "$sf" ] && [ "$sf" != "$sp" ] && [ -n "$sp" ] && [ "$(pstart "$sp")" = "$ss" ]; then killtree "$sp" "$ss"; rc=0; fi
  rm -f "$RUNDIR/$1"
  return $rc
}
kill_sync() { kill_recorded sync; }
kill_capped() { kill_recorded capped; }
# The run's own refs in repo.git (the worktree's commit and each submodule's) are deleted once the checkout has read them, in `finish`, and by the watcher of a runner that was killed
# (below): what a run that never got that far leaves, the agent's prune deletes. One `git update-ref --stdin` in a subshell that is ended after 20 s: a git that hangs on it must not hold
# up `finish` (which frees the locks) or the watcher. Never fails the run. (The subshell and its gits are this process's children: only ours are ended.)
remove_run_refs() {
  local gd="$JOB_ROOT/repo.git" r
  [ -f "$gd/HEAD" ] || return 0
  # a lock file an hour old or more (a killed `update-ref` or `pack-refs` left it: no live git holds one that long) stops every delete for ever: the repository's `packed-refs.lock` and the ones under the run refs go first (as the agent's delete_refs does)
  [ -f "$gd/packed-refs.lock" ] && [ -n "$(find "$gd/packed-refs.lock" -maxdepth 0 -mmin +60 2>/dev/null)" ] && rm -f "$gd/packed-refs.lock" && log "removed a stale packed-refs.lock (older than 1 h)"
  for r in refs/heads/wip-run refs/heads/wipsub-run; do [ -d "$gd/$r" ] && find "$gd/$r" -type f -name '*.lock' -mmin +60 -delete 2>/dev/null; done
  capped 20 bash -c 'git --git-dir "$1" for-each-ref --format="delete %(refname)" "refs/heads/wip-run/$2" "refs/heads/wipsub-run/$2" | git --git-dir "$1" update-ref --stdin' _ "$gd" "$JOB_RUN_ID"
  [ $? -eq 124 ] && log "deleting the run's refs did not end in 20 s: ended (the agent's prune deletes them)"
  return 0
}
# Runs the command `$2...` in a process group of its own (so that what a hung git started - a hook - is ended with it), stdin and output closed, and ends it after $1 seconds.
# Returns its exit code, 124 when it was ended. (The group and its gits are this process's children: only ours are ended.)
# Its `<pid> <start>` is in <rundir>/capped while it runs (as `sync`, registered by the process itself): a runner that is stopped (on_stop) or killed meanwhile has the group ended (kill_capped),
# not left to a hook that never ends. Like run_sync, TERM/INT/HUP are held off from the fork until the record stands; the watcher (IN_WATCHER) has no trap of its own to set.
capped() {
  local secs=$1 p s i=0 max timed=0 rc; shift
  max=$((secs * 5))
  [ -z "$IN_WATCHER" ] && trap '' TERM INT HUP
  set -m
  ( trap - TERM INT HUP; exec bash -c "$CAPPED_REG" mq-capped "$RUNDIR/capped" "$@" ) </dev/null >/dev/null 2>&1 &
  p=$!
  set +m
  if [ ! -f "$RUNDIR/capped" ]; then
    s="$(pstart "$p")"
    [ -n "$s" ] && { echo "$p $s" > "$RUNDIR/capped.tmp" && mv -f "$RUNDIR/capped.tmp" "$RUNDIR/capped"; } 2>/dev/null
  fi
  if [ -z "$IN_WATCHER" ]; then
    trap on_stop TERM INT HUP
    [ -z "$STOPPING" ] && [ -f "$RUNDIR/stop" ] && on_stop      # (on_stop itself ends in finish, which comes here: no second on_stop)
  fi
  while :; do
    case "$(ps -o stat= -p "$p" 2>/dev/null)" in ''|Z*) break ;; esac      # gone, or a zombie not reaped yet
    [ "$i" -ge "$max" ] && { timed=1; break; }
    sleep 0.2; i=$((i + 1))
  done
  if [ "$timed" = 1 ]; then kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; rm -f "$RUNDIR/capped"; return 124; fi
  wait "$p"; rc=$?
  rm -f "$RUNDIR/capped"
  return $rc
}
finish() {
  local code=$1 d
  remove_run_refs
  for d in "${HELD[@]}"; do [ "$(cat "$d/pid" 2>/dev/null)" = "$ME" ] && rm -rf "$d"; done
  state done
  put_exit "$code"
  exit "$code"
}
on_stop() {
  local code=3 why
  STOPPING=1
  # `stop` says `hand` when a person ran `mq remote -Stop`: exit 130, not infrastructure (the queue does not retry it); any other stop is exit 3,
  # except after the run's own end: a command that ended on its own keeps its exit code (CMD_CODE, set after the wait) when the stop comes in the post-command phase
  # (as Windows' KilledWhileRunning), and otherwise a `limit`/`hung` the watchdog wrote stays a failed job (124, never run again)
  if [ "$(cat "$RUNDIR/stop" 2>/dev/null)" = hand ]; then log "stopped by hand"; infra "stopped by hand: -Stop"; code=130
  elif [ -n "$CMD_CODE" ]; then
    # the command ended on its own (CMD_CODE is set only when no file said otherwise at that moment): a `hung`/`limit` a heartbeat wrote after the wait ended nothing, as in the main flow.
    # The main classification may have recorded `stopped by -Stop` already: the command passed on its own, no reason stays
    log "stopped after the command ended (exit $CMD_CODE)"; code=$CMD_CODE; INFRA_TEXT=; rm -f "$RUNDIR/infra" 2>/dev/null
  elif [ -f "$RUNDIR/hung" ] || [ -f "$RUNDIR/limit" ]; then
    why="$(cat "$RUNDIR/hung" "$RUNDIR/limit" 2>/dev/null | head -1)"
    log "stopped: $why"; infra "$why"; code=124
  else log "stopped"; infra "stopped by -Stop"
  fi
  write_result "$code"
  # the command is ended and reaped first (its CPU is then in `times`), and only then the usage's final line is written: a stopped run reports what it used
  # (the usage lock is waited for 2 s, not 10: the agent's -Stop waits 20 s for the exit file, and the command's tree (5 s) and the git sync's (5 s) take their share around it)
  if [ -n "$CHILD" ]; then USAGE_WAIT=40; killtree "$CHILD" "$CHILD_START"; wait "$CHILD" 2>/dev/null; CHILD=; end_command; fi
  kill_sync
  kill_capped      # a git call of the refs' deletion or the tracking refs (a hook that never ends) that this stop came in the middle of
  finish "$code"
}
trap on_stop TERM INT HUP
if [ -z "$ME_START" ]; then log "runner error: cannot read this runner's own start time"; infra "runner error: cannot read this runner's own start time (ps)"; finish 3; fi
case "$PFX" in *[!A-Za-z0-9_-]*) log "runner error: bad prefix"; infra "runner error: bad prefix"; finish 3 ;; esac

# busy_now: the flag file `<root>/busy` starts with `now` and its optional `until=<yyyy-MM-ddTHH:mm[:ss][Z]>` has not passed.
busy_now() {
  local b u s
  [ -f "$JOB_ROOT/busy" ] || return 1
  b="$(tr -d '\r\n' < "$JOB_ROOT/busy")"
  case "$b" in now|now\ *) ;; *) return 1 ;; esac
  u="$(printf %s "$b" | sed -n 's/.*until=\([^ ]*\).*/\1/p')"
  [ -z "$u" ] && return 0
  case "$u" in *Z) u="${u%Z}"; s="$(TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%S' "$([ ${#u} = 16 ] && echo "$u:00" || echo "$u")" +%s 2>/dev/null)" ;;
    *) s="$(date -j -f '%Y-%m-%dT%H:%M:%S' "$([ ${#u} = 16 ] && echo "$u:00" || echo "$u")" +%s 2>/dev/null)" ;; esac
  [ -z "$s" ] && return 0
  [ "$(date +%s)" -lt "$s" ]
}
# Seconds on a clock that only goes forward (perl's CLOCK_MONOTONIC). The clock is chosen ONCE, here at the start (MONO_PERL): perl answers now, or it never does and the wall clock is
# used throughout (a step of the machine's clock is then not told from time that passed). A reading that fails later prints nothing (the caller skips that tick): it never falls back to
# the wall clock, whose seconds are not comparable with the ones POLL_AT holds (the difference would read as "nobody polls" for a run that is polled).
mono_perl() { /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d", clock_gettime(CLOCK_MONOTONIC)' 2>/dev/null; }
MONO_PERL=; [ -n "$JOB_TEST_NO_PERL" ] || [ -z "$(mono_perl)" ] || MONO_PERL=1
mono_s() {
  local t
  [ -n "$MONO_PERL" ] || { date +%s; return 0; }
  # test hook: the first reading after the command started fails (one `perl` that did not answer), in the reader the hook names ($1 of the call: `poll` = poll_tick; the others pass none)
  if [ -n "$JOB_TEST_MONO_FAIL_ONCE" ] && [ "$JOB_TEST_MONO_FAIL_ONCE" = "$1" ] && [ -f "$RUNDIR/child" ] && mkdir "$RUNDIR/mono-failed" 2>/dev/null; then return 1; fi
  t="$(mono_perl)"; [ -n "$t" ] && echo "$t"
}
# Sets POLL_AGE: seconds since somebody polled this run. The agent's `poll` rewrites <rundir>/polled; what counts is that its stamp CHANGED, and the time since it did is read on
# this runner's own clock that only goes forward: a step of the machine's clock (an hour forward by a time sync, say) leaves the stamp's age unchanged and made every live run read
# "nobody polls". Each process that asks (the main flow, the heartbeat loop) keeps its own POLL_STAMP / POLL_AT; not in a `$( )`, which would lose them.
# A tick whose clock reading failed changes nothing (POLL_AGE stays as it was).
POLL_STAMP=; POLL_AT="$(mono_s)"; POLL_AGE=0
poll_tick() {
  local s m
  m="$(mono_s poll)"; [ -n "$m" ] || return 0
  s="$(stat -f %m "$RUNDIR/polled" 2>/dev/null)"
  if [ -z "$POLL_AT" ] || [ -z "$s" ] || [ "$s" != "$POLL_STAMP" ]; then POLL_STAMP="$s"; POLL_AT="$m"; fi
  POLL_AGE=$((m - POLL_AT)); [ "$POLL_AGE" -ge 0 ] || POLL_AGE=0
}
# The waits for the worktree, a slot and a per-run folder: wait_start takes the start (mono_s), wait_over N is true once more than N s passed since. A reading that failed is no verdict
# (a start that failed is taken at the first good reading).
WAIT_T0=
wait_start() { WAIT_T0="$(mono_s)"; }
wait_over() { local m; m="$(mono_s)"; [ -n "$m" ] || return 1; [ -n "$WAIT_T0" ] || { WAIT_T0="$m"; return 1; }; [ $((m - WAIT_T0)) -gt "$1" ]; }
poll_tick      # the first reading is the runner's start (the stamp it wrote itself): the age counts from here, not from the first time somebody asks
# Heartbeat: its own loop, so a silent compile still beats; the poller reads the file's age (the machine's own clock).
# The same loop is the watchdog: while the command runs it stops the command's whole process tree within 2 s when the flag says `now`
# (leaves `preempted`) or when nobody has polled for POLL_LIMIT s (leaves `nopoller`); the runner then writes exit 3 and the reason
# (infrastructure: the whole job moves to another machine).
# Two more reasons end the command and are NOT infrastructure (exit 124, the reason in `infra`, which the queue reads as a failed job, never retried):
#  - the time limit: the command has run for JOB_LIMIT s (`mq remote -Limit`; 0 = none), reason `time limit N s`, file `limit`;
#  - the hang rule: the command's process group and every descendant of its leader used under JOB_IDLE_CPU CPU-seconds in JOB_IDLE_SECONDS s in a row (0 = off),
#    file `hung`, reason `hung: no CPU for N s (tree: ...)`. CPU is read from `ps` (centiseconds, per pid and start: a process that came later counts all its CPU so far,
#    one that left counts what it had when last seen, a pid given to another process is a new one); output is not progress. The sums are kept in bash 3.2 arrays (macOS).
# One more reason ends the command as infrastructure (exit 3, file `blind`, reason `watchdog: the process list cannot be read for N s`): the samples failed one after the other for
# max(5 x JOB_IDLE_SECONDS, 60) s. A failed sample gives no verdict (it is not "no CPU used"), so without this bound a `ps` that never answers would leave the command with no limit but its own.
IDLE_CS="$(awk -v c="${JOB_IDLE_CPU:-2}" 'BEGIN { printf "%d", c * 100 }')"
BLIND_MAX=$(( ${JOB_IDLE_SECONDS:-0} * 5 )); [ "$BLIND_MAX" -ge 60 ] || BLIND_MAX=60
# the sample's one `ps` call (the hook makes it fail: the process list that cannot be read)
sample_ps() { [ -n "$JOB_TEST_SAMPLE_PS_FAIL" ] && return 1; lps -axo pid=,ppid=,pgid=,rss=,time=,lstart=,comm= 2>/dev/null; }
( IN_WATCHER=1; peak=0
  t0=; cum=0; n=0; head=0; ST=(); SC=(); blind0=
  UT=(); UC=(); UM=(); upk=0; upc=0
  # the runner is alive while its pid lives AND still has the start time it had at the beginning (a start that cannot be read this time is no proof of death)
  runner_alive() { local s; kill -0 $$ 2>/dev/null || return 1; s="$(pstart $$)"; [ -z "$s" ] || [ "$s" = "$ME_START" ]; }
  while runner_alive; do
    date +%s > "$RUNDIR/heartbeat"
    if [ -f "$RUNDIR/child" ]; then
      why=
      cf="$(cat "$RUNDIR/child" 2>/dev/null)"; pg="${cf%% *}"; cs=; [ "$cf" != "$pg" ] && cs="${cf#* }"      # `child` is `<pid> <start>`: the group is the pid
      # every limit below is time that passed, not the wall clock (a step of 10 minutes forward would read as `hung`, one of JOB_LIMIT as `time limit`): the runner's own mono_s; a tick whose reading
      # failed is skipped. t0, blind0, UT[], ST[] and the usage's run_sec are all on this clock.
      now="$(mono_s)"; if [ -z "$now" ]; then sleep 2; continue; fi
      [ -z "$t0" ] && t0=$now
      # ONE sample of the command's tree per loop (2 s) serves the usage file and the hang rule, whether the rule is on or not: the union of the process group
      # (what `ps -g` lists) and every descendant of its leader (a child that left the group), from one `ps` call; one row per process:
      # pid ppid pgid rss(KB) time lstart(5 words) comm
      # The group's members are always ours (a group id is not given away while it has a member); the leader's pid alone only with the start `child` names (a pid that was given to
      # another process is not the leader, and its children are not the command's).
      snap="$(sample_ps | awk -v pg="$pg" -v cs="$cs" '
        { pid[NR] = $1; ppid[NR] = $2; pgid[NR] = $3; row[NR] = $0; st[NR] = $6 " " $7 " " $8 " " $9 " " $10; n = NR }
        END {
          for (i = 1; i <= n; i++) if (pgid[i] == pg || (pid[i] == pg && (cs == "" || st[i] == cs))) mem[pid[i]] = 1
          grew = 1
          while (grew) { grew = 0; for (i = 1; i <= n; i++) if (!(pid[i] in mem) && (ppid[i] in mem)) { mem[pid[i]] = 1; grew = 1 } }
          for (i = 1; i <= n; i++) if (pid[i] in mem) print row[i]
        }')"
      # A sample with no row for the command's group (`ps` failed or returned nothing: no process list) gives no figure, so no verdict and no usage: it would read "nothing used
      # any CPU", and the CPU of the next good sample would count twice (the per-pid table below is not kept). The next tick tries again; the other reasons below do not need it.
      have=
      if printf '%s\n' "$snap" | awk -v pg="$pg" '$1 == pg || $3 == pg { f = 1 } END { exit !f }'; then
        have=1
        # CPU is keyed by pid AND start (lstart): a pid that was given to another process is a new process, not the old one with less CPU
        act="$(printf '%s\n' "$snap" | awk -v prev="$RUNDIR/cpu.prev" -v out="$RUNDIR/cpu.cur" '
          function cs(t,   k, a, v, i) { k = split(t, a, ":"); v = 0; for (i = 1; i <= k; i++) v = v * 60 + a[i]; return v * 100 }
          BEGIN { while ((getline line < prev) > 0) { split(line, q, " "); old[q[1]] = q[2] } close(prev) }
          NF >= 11 { k = $1 "_" $6 "_" $7 "_" $8 "_" $9 "_" $10; c = cs($5); if (k in old) { if (c > old[k]) d += c - old[k] } else d += c; print k, c > out }
          END { printf "%d", d + 0 }')"
        mv -f "$RUNDIR/cpu.cur" "$RUNDIR/cpu.prev" 2>/dev/null || : > "$RUNDIR/cpu.prev"
        cum=$((cum + ${act:-0}))
        # The usage (docs/transport/limits-and-usage.md, "Usage"): the resident size of that tree (the macOS figure), its CPU (a process that lived less than one loop is missed here:
        # the final cpu_sec comes from `times`), the last 30 samples (60 s) for mem_max60_mb, cores30 and peak_cores (the largest 10 s average so far, from a full 10 s window
        # only: a shorter one is a burst, not an average). One line of key=value tokens in <rundir>/usage, rewritten whole through a rename, and not once `child` is gone: the main
        # flow writes the final line after that, and <rundir>/ulock (a folder) makes a tick that began before it finish first. <rundir>/peak (the journal's figure) is the same
        # tree's largest resident size over the ticks, in MB (rounded up: a sampled command is 1 or more); a command that ends before the first tick that sees it leaves no peak file.
        kb="$(printf '%s\n' "$snap" | awk '{ s += $4 } END { print s + 0 }')"
        mb=$(( (${kb:-0} + 1023) / 1024 ))
        UT=("${UT[@]}" "$now"); UC=("${UC[@]}" "$cum"); UM=("${UM[@]}" "$mb")
        if [ "${#UT[@]}" -gt 30 ]; then UT=("${UT[@]:1}"); UC=("${UC[@]:1}"); UM=("${UM[@]:1}"); fi
        umx=0; for v in "${UM[@]}"; do [ "$v" -gt "$umx" ] && umx=$v; done
        [ "$mb" -gt "$upk" ] && upk=$mb
        uc="$(i=0; while [ "$i" -lt "${#UT[@]}" ]; do echo "${UT[$i]} ${UC[$i]}"; i=$((i + 1)); done | awk -v now="$now" -v cum="$cum" -v pk="$upc" '
          { t[NR] = $1; c[NR] = $2; n = NR }
          END {
            b = 1; for (i = n; i >= 1; i--) if (now - t[i] >= 30) { b = i; break }
            dt = now - t[b]; c30 = (dt >= 1) ? (cum - c[b]) / 100 / dt : 0
            w = 0; for (i = n; i >= 1; i--) if (now - t[i] >= 10) { w = i; break }
            if (w) { dw = now - t[w]; p10 = (cum - c[w]) / 100 / dw; if (p10 > pk) pk = p10 }
            printf "%.2f %.2f", c30, pk
          }')"
        c30="${uc% *}"; upc="${uc#* }"
        if mkdir "$RUNDIR/ulock" 2>/dev/null; then
          if [ -f "$RUNDIR/child" ]; then
            # test hook: this tick stalls, holding the lock, once (the command ends meanwhile: the final line must wait for this tick and come last)
            if [ -n "$JOB_TEST_DELAY_IN_TICK_MS" ] && [ -z "$tickdelayed" ]; then tickdelayed=1; sleep "$(awk -v ms="$JOB_TEST_DELAY_IN_TICK_MS" 'BEGIN { print ms / 1000 }')"; fi
            echo "v=1 run_sec=$((now - t0)) mem_mb=$mb mem_max60_mb=$umx peak_mb=$upk cores30=$c30 peak_cores=$upc cpu_sec=$(awk -v c="$cum" 'BEGIN { printf "%.2f", c / 100 }')" > "$RUNDIR/usage.tick.tmp"
            # looked at again right before the rename: a command that ended while this tick stalled (and a final line that did not wait for it) is never overwritten.
            # The tick's temp file is its own (usage.tick.tmp): a final line that gave up waiting for the lock writes usage.tmp, and the two never share a file.
            if [ -f "$RUNDIR/child" ]; then mv -f "$RUNDIR/usage.tick.tmp" "$RUNDIR/usage"; else rm -f "$RUNDIR/usage.tick.tmp"; fi
            if [ "$upk" -gt "$peak" ] && [ -f "$RUNDIR/child" ]; then
              peak=$upk; echo "$peak" > "$RUNDIR/peak.tmp" && mv -f "$RUNDIR/peak.tmp" "$RUNDIR/peak"
            fi
          fi
          [ "$tickdelayed" = 1 ] && { tickdelayed=2; : > "$RUNDIR/tickdone"; }      # test hook: the stalled tick has finished
          rmdir "$RUNDIR/ulock" 2>/dev/null
        fi
      fi
      # since when the samples fail without a break (a good one clears it)
      if [ -n "$have" ]; then blind0=; elif [ -z "$blind0" ]; then blind0=$now; fi
      # once a reason stands (preempted, nopoller, hung, limit, blind, a `stop` file) it keeps firing every loop: a child forked while the first kill ran is ended too
      if [ -f "$RUNDIR/preempted" ] || [ -f "$RUNDIR/nopoller" ] || [ -f "$RUNDIR/stop" ] || [ -f "$RUNDIR/hung" ] || [ -f "$RUNDIR/limit" ] || [ -f "$RUNDIR/blind" ]; then why=again
      elif busy_now; then tr -d '\r\n' < "$JOB_ROOT/busy" > "$RUNDIR/preempted"; why=busy
      elif poll_tick; [ "$POLL_AGE" -gt "$POLL_LIMIT" ]; then echo "$POLL_AGE" > "$RUNDIR/nopoller"; why=nopoller
      elif [ "${JOB_LIMIT:-0}" -gt 0 ] && [ $((now - t0)) -ge "${JOB_LIMIT:-0}" ]; then printf 'time limit %s s' "$JOB_LIMIT" > "$RUNDIR/limit"; why=limit
      elif [ -n "$blind0" ] && [ $((now - blind0)) -ge "$BLIND_MAX" ]; then printf 'watchdog: the process list cannot be read for %s s' "$((now - blind0))" > "$RUNDIR/blind"; why=blind
      elif [ -n "$have" ] && [ "${JOB_IDLE_SECONDS:-0}" -gt 0 ]; then
        ST[n]=$now; SC[n]=$cum; n=$((n + 1))
        while [ $((head + 1)) -lt "$n" ] && [ $((now - ST[head + 1])) -ge "$JOB_IDLE_SECONDS" ]; do head=$((head + 1)); done
        if [ $((now - ST[head])) -ge "$JOB_IDLE_SECONDS" ] && [ $((cum - SC[head])) -lt "$IDLE_CS" ]; then
          top="$(printf '%s\n' "$snap" | awk '
            function cs(t,   k, a, v, i) { k = split(t, a, ":"); v = 0; for (i = 1; i <= k; i++) v = v * 60 + a[i]; return v }
            NF >= 11 { n = $11; sub(/.*\//, "", n); printf "%.2f %s %s\n", cs($5), $1, n }' | sort -rn | head -5 | awk '{ printf "%s%s %s %.1f s", (NR > 1 ? ", " : ""), $3, $2, $1 }')"
          printf 'hung: no CPU for %s s (tree: %s)' "$((now - ST[head]))" "${top:-no process left}" > "$RUNDIR/hung"; why=hung
        fi
      fi
      [ -n "$why" ] && killtree "$pg" "$cs"
    elif [ -f "$RUNDIR/sync" ]; then
      # A sync's git call is running (a fetch or checkout that hangs, a hook that never ends): a stop, the busy flag or nobody polling ends it, as the command is ended above, so the
      # run does not hold its lock and slot for a call nobody waits for (the main flow reads the reason in check_poller / sync_fail after the call ends). Same guard as kill_sync.
      why=
      if [ -f "$RUNDIR/stop" ]; then why=stop
      elif busy_now; then tr -d '\r\n' < "$JOB_ROOT/busy" > "$RUNDIR/preempted"; why=busy
      elif poll_tick; [ "$POLL_AGE" -gt "$POLL_LIMIT" ]; then echo "$POLL_AGE" > "$RUNDIR/nopoller"; why=nopoller; fi
      [ -n "$why" ] && kill_sync
    fi
    sleep 2
  done
  # The loop ends because the runner is gone. With an `exit` file it ended the run itself. Without one it was killed or crashed (kill -9, the OOM killer): its command must not
  # outlive it (nothing else would end it: no limit, no watchdog, no exit file), and the run must end as infrastructure so that the poller and the queue move on. The command is
  # ended only when it is still the process `child` names (`<pid> <start>`: a reused pid is a stranger); the locks the runner held are freed.
  if [ ! -f "$RUNDIR/exit" ]; then
    cf="$(cat "$RUNDIR/child" 2>/dev/null)"; cp="${cf%% *}"; cs="${cf#* }"
    ended=
    if [ -n "$cf" ] && [ "$cf" != "$cp" ] && [ -n "$cp" ] && [ "$(pstart "$cp")" = "$cs" ]; then
      killtree "$cp" "$cs"
      echo "remote: the runner died; its command (pid $cp) was ended" >> "$RUNDIR/log"
      ended="; its command was ended"
    else
      echo "remote: the runner died" >> "$RUNDIR/log"
    fi
    # a sync's git call (fetch, checkout) the runner was in the middle of: ended BEFORE the worktree lock below is freed, or it would go on writing into a worktree another run takes
    if kill_sync; then echo "remote: the runner died; its git sync was ended" >> "$RUNDIR/log"; ended="$ended; its git sync was ended"; fi
    # a refs deletion (`capped`: a git whose hook never ends) the runner was in the middle of: ended too, it would outlive the run
    if kill_capped; then echo "remote: the runner died; its git call on the refs was ended" >> "$RUNDIR/log"; fi
    while read -r d; do [ -n "$d" ] && [ "$(cat "$d/pid" 2>/dev/null)" = "$ME" ] && rm -rf "$d"; done < "$RUNDIR/held" 2>/dev/null
    rm -f "$RUNDIR/child"
    remove_run_refs      # the refs this run pushed (a runner killed before its checkout, or in `finish`, never deleted them); before `exit`: whoever sees the exit finds them gone
    # a `stop` file says who killed it: -Stop (agent `stop` kills a runner that does not answer) ends as that stop does; otherwise the runner died on its own
    # (the same order as the agent's close_run: a hand stop, else the `result` the runner had already classified, else a standing `hung`/`limit` = 124, else 3)
    ec=3; why="runner died (killed or crashed)$ended"; rc1="$(sed -n 1p "$RUNDIR/result" 2>/dev/null | tr -d '\r')"
    if [ "$(cat "$RUNDIR/stop" 2>/dev/null)" = hand ]; then ec=130; why='stopped by hand: -Stop (the runner was killed by pid)'
    elif [[ $rc1 =~ ^-?[0-9]{1,9}$ ]]; then ec="$rc1"; why="$(sed -n 2p "$RUNDIR/result" 2>/dev/null | tr -d '\r')"
    elif [ -f "$RUNDIR/hung" ] || [ -f "$RUNDIR/limit" ]; then ec=124; why="$(cat "$RUNDIR/hung" "$RUNDIR/limit" 2>/dev/null | head -1)"
    elif [ -f "$RUNDIR/stop" ]; then why='stopped by -Stop (the runner was killed by pid)'; fi
    if [ ! -f "$RUNDIR/exit" ]; then
      printf %s "$why" > "$RUNDIR/infra" 2>/dev/null
      printf %s done > "$RUNDIR/state" 2>/dev/null
      # (linked in, not renamed over: a closer of the agent may write its `exit` between the test above and here, and the first one stays)
      if printf %s "$ec" > "$RUNDIR/exit.dead" 2>/dev/null; then ln "$RUNDIR/exit.dead" "$RUNDIR/exit" 2>/dev/null || [ -f "$RUNDIR/exit" ] || mv -f "$RUNDIR/exit.dead" "$RUNDIR/exit" 2>/dev/null; rm -f "$RUNDIR/exit.dead"; fi
      [ -f "$RUNDIR/exit" ] || put_exit_new "$ec"
    fi
  fi ) </dev/null >/dev/null 2>&1 &

# A lock is a folder made atomically (mkdir) with its owner `<pid> <start>` inside. Its owner is "gone" when the pid is dead or now has
# another start time (a reused pid is a stranger). A stale lock is taken over by renaming it away (atomic: only one contender wins),
# never by deleting in place. Every lock this run holds is listed in <rundir>/held, so -Stop can free them.
owner_alive() {
  local p="${1%% *}" rec="${1#* }" now
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  [ "$1" = "$p" ] && return 0      # no start recorded
  now="$(pstart "$p")"
  [ -z "$now" ] || [ "$now" = "$rec" ]
}
lock_dir() {
  local dir=$1 text try tomb seen age
  for try in 1 2 3; do
    if mkdir "$dir" 2>/dev/null; then echo "$ME" > "$dir/pid"; echo "$dir" >> "$RUNDIR/held"; HELD+=("$dir"); return 0; fi
    text="$(cat "$dir/pid" 2>/dev/null)"
    if [ -z "$text" ]; then
      # the owner made the folder and has not written its pid yet
      # (a negative age, the clock stepped back, is old: a grace that grew with the step would hold the folder for ever)
      age=$(( $(date +%s) - $(stat -f %m "$dir" 2>/dev/null || echo 0) ))
      [ "$age" -ge 0 ] && [ "$age" -lt 10 ] && return 1
    elif owner_alive "$text"; then
      return 1
    fi
    tomb="$dir.stale.$$.$RANDOM"
    mv "$dir" "$tomb" 2>/dev/null || return 1          # another contender won the takeover
    seen="$(cat "$tomb/pid" 2>/dev/null)"
    if [ "$seen" != "$text" ]; then mv "$tomb" "$dir" 2>/dev/null; return 1; fi    # it was replaced by a live lock meanwhile
    rm -rf "$tomb"
  done
  return 1
}
stop_leftovers() {
  # Processes whose image lies under this worktree (test binaries of an earlier run), never this runner.
  local pid cmd
  ps -axo pid=,comm= | while read -r pid cmd; do
    case "$cmd" in "$WT"/*) [ "$pid" != "$$" ] && { log "stopping leftover pid $pid $cmd"; kill -KILL "$pid" 2>/dev/null; } ;; esac
  done
}
fail() { log "runner error: $*"; infra "runner error: $*"; finish 3; }
# Milliseconds on perl's CLOCK_MONOTONIC (the clock mono_s chose: a step of the machine's clock is not part of the command's seconds), else the wall clock to the second. The command's
# seconds are two readings of this around the command itself (bash's $SECONDS counts from a whole second, and from where it was set: it counted the test hook's delay, and a sub-second
# command as 0 or 1). A perl reading that fails prints nothing (the two clocks are not comparable): the caller takes the command's seconds as 0.
now_ms() {
  [ -n "$MONO_PERL" ] || { echo $(( $(date +%s) * 1000 )); return 0; }
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d", clock_gettime(CLOCK_MONOTONIC) * 1000' 2>/dev/null
}
# The usage file's final line (docs/transport/limits-and-usage.md, "Usage"), written once the command has ended and `child` is gone, before the exit file. $1 = the command's
# milliseconds. cpu_sec is exact: bash `times` (line 2 = the user + sys time of the children this shell has reaped, grandchildren that ended inside the tree
# included) after the wait minus before the fork. The sampler's last figures come from the line it wrote last, if any tick saw the command.
times_sec() { awk 'NR == 2 { for (i = 1; i <= 2; i++) { split($i, a, /[ms]/); s += a[1] * 60 + a[2] } } END { printf "%.3f", s + 0 }' "$1" 2>/dev/null; }
usage_val() { printf %s "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1; }
final_usage() {
  local ms=$1 i=0 prev cpu avg mem mx pk c30 pkc
  cpu="$(awk -v a="$(times_sec "$RUNDIR/times.1")" -v b="$(times_sec "$RUNDIR/times.0")" 'BEGIN { d = a - b; if (d < 0) d = 0; printf "%.2f", d }')"
  rm -f "$RUNDIR/times.0" "$RUNDIR/times.1"
  # a sampler tick that began before `child` went finishes first; it writes nothing after it
  while ! mkdir "$RUNDIR/ulock" 2>/dev/null && [ "$i" -lt "$USAGE_WAIT" ]; do sleep 0.05; i=$((i + 1)); done
  prev="$(cat "$RUNDIR/usage" 2>/dev/null)"
  mem="$(usage_val "$prev" mem_mb)"; mx="$(usage_val "$prev" mem_max60_mb)"; pk="$(usage_val "$prev" peak_mb)"; c30="$(usage_val "$prev" cores30)"; pkc="$(usage_val "$prev" peak_cores)"
  avg="$(awk -v c="$cpu" -v m="$ms" 'BEGIN { printf "%.2f", (m > 0) ? c / (m / 1000) : 0 }')"
  pkc="$(awk -v p="${pkc:-0}" -v a="$avg" 'BEGIN { printf "%.2f", (a > p) ? a : p }')"
  echo "v=1 final=1 run_sec=$(( (ms + 500) / 1000 )) mem_mb=${mem:-0} mem_max60_mb=${mx:-0} peak_mb=${pk:-0} cores30=${c30:-0.00} peak_cores=$pkc cpu_sec=$cpu avg_cores=$avg" > "$RUNDIR/usage.tmp" && mv -f "$RUNDIR/usage.tmp" "$RUNDIR/usage"
  rmdir "$RUNDIR/ulock" 2>/dev/null
}
# The command has ended and been reaped (the main flow after its `wait`, a stop after it killed the command): its CPU is read, `child` goes, the final usage line is written.
end_command() {
  times > "$RUNDIR/times.1" 2>/dev/null
  rm -f "$RUNDIR/child"
  local t1; t1="$(now_ms)"
  if [ -n "$t1" ] && [ -n "$T_RUN0" ]; then RUN_MS=$(( t1 - T_RUN0 )); else RUN_MS=0; fi
  [ "$RUN_MS" -ge 0 ] || RUN_MS=0
  final_usage "$RUN_MS"
}
check_poller() {
  local b
  # a `stop` (the agent writes it before it sends TERM): the run ends as a stop does, wherever it waits or has just had its sync call ended
  [ -f "$RUNDIR/stop" ] && on_stop
  poll_tick
  [ "$POLL_AGE" -gt "$POLL_LIMIT" ] && fail "no poller for $POLL_AGE s (nobody follows this run)"
  # the busy flag says `now` while this run waits or syncs: nothing has started, the job moves on at once
  if busy_now; then
    b="$(tr -d '\r\n' < "$JOB_ROOT/busy")"
    log "stopped: the busy flag says '$b'; the job moves to another machine"; infra "preempted: the busy flag says '$b'"; finish 3
  fi
}
# A sync call that failed: when it was ended because nobody polls, the busy flag says now or a stop came (the heartbeat loop ends a call that hangs), the run says so, not "git fetch failed". $* = the text otherwise.
# The reason the heartbeat loop left (`preempted`, `nopoller`) is read BEFORE check_poller: the main flow's own poll age restarts at every poll that came during the hang, so it may
# say "somebody polls" about a run whose call was ended for nobody polling. A stop comes first (as in check_poller).
sync_fail() {
  local b n
  [ -f "$RUNDIR/stop" ] && on_stop
  if [ -f "$RUNDIR/preempted" ]; then
    b="$(tr -d '\r\n' < "$RUNDIR/preempted")"
    log "stopped: the busy flag says '$b'; the job moves to another machine"; infra "preempted: the busy flag says '$b'"; finish 3
  fi
  if [ -f "$RUNDIR/nopoller" ]; then
    n="$(tr -d '\r\n' < "$RUNDIR/nopoller")"
    log "stopped: no poller for $n s (nobody follows this run)"; infra "no poller for $n s (nobody follows this run)"; finish 3
  fi
  check_poller; fail "$*"
}
# Submodules (docs/transport/sync.md, "Submodules"): the controller pushed each initialised submodule's sync commit to repo.git as
# refs/heads/wipsub-run/<run id>/<key of the submodule's path> (refs of this run alone), and the checked-out tree names that commit as the gitlink. Nothing here reads the
# submodule's URL or the network: each one is a repository of its own in its folder whose origin is repo.git. A gitlink whose commit was not pushed
# (a submodule the controller had not initialised) stays an empty folder; a pushed one that cannot be fetched or checked out fails the run (infrastructure).
# The key is the first 8 bytes (16 hex) of the SHA-1 of the path from the worktree's top, with forward slashes (the controller computes the same).
sub_key() { printf %s "$1" | shasum | cut -c1-16; }
# The job file's JOB_SUBS (`key=sha`): the submodules the controller pushed for this run. $1 = a key: prints its sha, nothing when it is not listed.
listed_sub() { local e; for e in "${JOB_SUBS[@]}"; do [ "${e%%=*}" = "$1" ] && { printf %s "${e#*=}"; return 0; }; done; return 1; }
# The negotiation refs (docs/transport/sync.md, "The negotiation refs"): in repo.git `refs/mq-base/<key of the worktree>` (and `<key>-<key of the submodule>`), in each folder
# `refs/mq/base`: the commit of the last verified checkout, never checked out by name. What the next push and fetch say they already have: a run sends the new objects, not the whole
# history. A hint (the HEAD check is the guard); a failure never fails the run. $1 = the folder, $2 = the commit, $3 = the name under refs/mq-base/.
# A lock file an hour old or more (a killed `update-ref` left it: no live git holds a ref lock that long) is removed first, or the ref stays where it is for ever. Both calls trigger the
# repository's `reference-transaction` hook, so each is ended after 20 s (as remove_run_refs); the first one that is ended stops the rest of this run's updates (BASE_REFS_HUNG).
set_base_refs() {
  local gd="$JOB_ROOT/repo.git" l
  [ -n "$BASE_REFS_HUNG" ] && return 0
  for l in "$1/.git/refs/mq/base.lock" "$gd/refs/mq-base/$3.lock"; do
    [ -f "$l" ] && [ -n "$(find "$l" -maxdepth 0 -mmin +60 2>/dev/null)" ] && rm -f "$l" && log "removed a stale $l (older than 1 h)"
  done
  capped 20 git -C "$1" update-ref refs/mq/base "$2"
  if [ $? -eq 124 ]; then BASE_REFS_HUNG=1; log "updating the base refs did not end in 20 s: ended, the refs stay as they were (the next run sends more)"; return 0; fi
  capped 20 git --git-dir "$gd" update-ref "refs/mq-base/$3" "$2"
  [ $? -eq 124 ] && { BASE_REFS_HUNG=1; log "updating the base refs did not end in 20 s: ended, the refs stay as they were (the next run sends more)"; }
  return 0
}
# A per-run folder is reused by the next run that takes its number: what the last run left untracked (or ignored) is not in the commit this run was given. The owner marker stays.
clear_leftovers() { git -C "$1" clean -q -ffdx -e ".$PFX-owner" 2>/dev/null; }
# An `index.lock` a killed git left behind (the folder's lock is ours: no other run is in it) fails every later checkout there. It goes only when no git that may hold it lives: one that
# started after the lock's last write did not create it (2 s margin: etime and the clocks are whole seconds); of the others, as in the Windows runner, one holds it when it names this
# folder, has no -C or a relative one, and git's daemons never do. A time or a process list that cannot be read keeps it.
# shortcut: wall clock times. A clock set back is seen only when the lock is dated in the future (it then stays), not when it was set back between a git's start and the lock's write.
git_args_hold() {      # $1 = the folder, $2 = a git's command line (ps args=: no quotes are left in it)
  local daemon='(^|/)git( +(-C +[^ ]+|-c +[^ ]+|--[^ ]+))* +(fsmonitor--daemon|credential-cache--daemon)( |$)' d a words i other=
  [[ $2 =~ $daemon ]] && return 1
  d="$(printf %s "$1" | tr '[:upper:]' '[:lower:]')"; a="$(printf %s "$2" | tr '[:upper:]' '[:lower:]')"      # (the Mac's file system ignores case)
  case "$a " in *"$d"[/\ \"\']*) return 0 ;; esac
  read -ra words <<< "$2"
  for ((i = 1; i < ${#words[@]}; i++)); do
    [ "${words[i-1]}" = -C ] || continue
    case "${words[i]}" in /*) other=1 ;; *) return 0 ;; esac
  done
  [ -z "$other" ]
}
# $1 = the folder, $2 = the lock's age in seconds, $3 = the process list (pid, etime, comm). True when a live git may hold the lock.
git_holds() {
  local pid args
  for pid in $(printf '%s\n' "$3" | awk -v age="$2" '$0 ~ /[ \/]git$/ { n = split($2, t, /[-:]/); if (t[n] + 60 * t[n-1] + 3600 * t[n-2] + 86400 * t[n-3] >= age - 2) print $1 }'); do
    args="$(lps -ww -o args= -p "$pid" 2>/dev/null)"      # (nothing: it ended since the list)
    [ -n "$args" ] && git_args_hold "$1" "$args" && return 0
  done
  return 1
}
drop_index_lock() {
  local l="$1/.git/index.lock" w m now procs
  [ -f "$l" ] || return 0
  w="$(stat -f %Fm "$l" 2>/dev/null)"; m="$(stat -f %m "$l" 2>/dev/null)"
  now="$(date +%s)"; procs="$(lps -axww -o pid=,etime=,comm= 2>/dev/null)"      # (the time before the list: an age is never too large; -ww: no column limit, whatever the ps)
  if [ -n "$m" ] && [ -n "$procs" ] && [ $((m - now)) -le 2 ] && ! git_holds "$1" $((now - m)) "$procs" && [ "$(stat -f %Fm "$l" 2>/dev/null)" = "$w" ]; then
    rm -f "$l" && log "removed a stale $l (no git that could hold it is alive)"
  else log "$l stays: a live git may hold it"; fi
}
# A run with Git LFS files (JOB_LFS): the controller put their objects into repo.git's store. The folder's git is told to smudge (also on a worker where
# `git lfs install` never ran: no pointer file is left in silence) and to take the objects from repo.git, whatever a committed .lfsconfig names.
set_lfs_folder() {
  [ -n "$JOB_LFS" ] || return 0
  git -C "$1" lfs install --local --skip-repo || fail 'git lfs install failed'
  git -C "$1" config lfs.url "file://$(printf %s "$JOB_ROOT/repo.git" | sed 's/%/%25/g; s/ /%20/g')"
}
sync_subs() {
  local dir="$1" pre="$2" listed line want path full ref have sd key sent sub_head
  listed="$(git -c core.quotepath=false -C "$dir" ls-files -s 2>/dev/null | grep '^160000 ')"
  [ -n "$listed" ] || return 0
  while IFS= read -r line <&3; do
    want="${line:7:40}"; path="${line#*$'\t'}"
    full="$pre$path"; key="$(sub_key "$full")"; ref="wipsub-run/$JOB_RUN_ID/$key"
    have="$(git --git-dir "$JOB_ROOT/repo.git" rev-parse --verify -q "refs/heads/$ref" 2>/dev/null)"
    # a submodule the job lists (M2) must be there and be the commit it was sent: a ref is only a name, and it may have been overwritten
    if sent="$(listed_sub "$key")"; then
      [ "$have" = "$want" ] && [ "$sent" = "$want" ] || fail "submodule $full: its ref holds '$have', the job was given '$sent', the tree names '$want'; the run is not given what it was sent"
    elif [ "$have" != "$want" ]; then log "submodule $full not synced (the controller sent no commit for it); its folder stays empty"; continue; fi
    sd="$dir/$path"
    if [ ! -d "$sd/.git" ]; then mkdir -p "$sd"; git init -q "$sd" && git -C "$sd" remote add origin "$JOB_ROOT/repo.git" || fail "git init of submodule $full failed"; fi
    drop_index_lock "$sd"
    git -C "$sd" config core.autocrlf "$JOB_AUTOCRLF"
    set_lfs_folder "$sd"
    check_poller
    run_sync git -C "$sd" fetch -q --no-recurse-submodules origin "+refs/heads/$ref:refs/remotes/origin/$ref" || sync_fail "git fetch of submodule $full failed"
    run_sync git -C "$sd" checkout -q -f --detach "refs/remotes/origin/$ref" || sync_fail "git checkout of submodule $full failed"
    sub_head="$(git -C "$sd" rev-parse HEAD 2>/dev/null)"
    [ "$sub_head" = "$want" ] || fail "submodule $full: the checkout is at '$sub_head', not at the commit the tree names ('$want')"
    [ "$JOB_CHECKOUT" = per-run ] && clear_leftovers "$sd"
    set_base_refs "$sd" "$want" "$(sub_key "$JOB_WORKTREE")-$key"
    capped 20 git -C "$sd" update-ref -d "refs/remotes/origin/$ref"      # (the reference-transaction hook runs: bounded)
    log "submodule $full at ${want:0:10}"
    sync_subs "$sd" "$full/"
  done 3<<EOF
$listed
EOF
}
log "run $JOB_RUN_ID on $(hostname -s), worktree $JOB_WORKTREE"
mkdir -p "$JOB_ROOT/lock" "$JOB_ROOT/slot"
if [ "$JOB_CHECKOUT" != per-run ]; then
  # One run per worktree at a time: the runs of a worktree share its one folder (its build output, kept between runs).
  state waiting-worktree
  wait_start
  until lock_dir "$JOB_ROOT/lock/$JOB_WORKTREE"; do
    check_poller
    wait_over 600 && fail "the worktree is busy with another run for 10 minutes"
    sleep 2
  done
fi
state waiting-slot
slot=0; told=0; wait_start
while [ "$slot" = 0 ]; do
  i=1
  while [ "$i" -le "$JOB_SLOTS" ] && [ "$slot" = 0 ]; do lock_dir "$JOB_ROOT/slot/$i" && slot=$i; i=$((i + 1)); done
  if [ "$slot" = 0 ]; then
    check_poller
    wait_over "$SLOT_LIMIT" && fail "no free slot for $SLOT_LIMIT s (of $JOB_SLOTS); the machine is busy with other runs"
    [ "$told" = 0 ] && { log "waiting for a free slot (of $JOB_SLOTS)"; told=1; }
    sleep 2
  fi
done
if [ "$JOB_CHECKOUT" = per-run ]; then
  # A folder of this run's own: the lowest n whose lock is free (a run that ended frees its n, so the number of folders stays at the most runs that were ever side by side).
  # Every run holds a slot, so at most JOB_SLOTS run at once: the few more tried leave room for the agent's prune, which takes a folder's lock for an instant.
  wait_start; folder=
  while [ -z "$folder" ]; do
    n=1
    while [ "$n" -le $((JOB_SLOTS + 8)) ] && [ -z "$folder" ]; do lock_dir "$JOB_ROOT/lock/$JOB_WORKTREE@$n" && folder="$JOB_WORKTREE@$n"; n=$((n + 1)); done
    if [ -z "$folder" ]; then
      check_poller
      wait_over 600 && fail "no per-run folder of this worktree was free for 10 minutes"
      sleep 2
    fi
  done
  WT="$JOB_ROOT/wt/$folder"
  log "per-run folder $folder"
fi
state syncing
# test hook: a sync that hangs (a `git fetch` or `checkout` that never answers), as a sync call: it has its `sync` file and its group, and a stop or a dead runner ends it
[ -n "$JOB_TEST_DELAY_IN_SYNC_MS" ] && run_sync sleep "$(awk -v ms="$JOB_TEST_DELAY_IN_SYNC_MS" 'BEGIN { print ms / 1000 }')"
# test hook: the run is pushed and started but fetches nothing until `sync-go` exists in its run folder (60 s at most): what the controller or another run does to the refs meanwhile
if [ -n "$JOB_TEST_HOLD_SYNC" ]; then i=0; while [ ! -f "$RUNDIR/sync-go" ] && [ "$i" -lt 600 ]; do check_poller; sleep 0.1; i=$((i + 1)); done; fi
check_poller
stop_leftovers
if [ ! -d "$WT/.git" ]; then mkdir -p "$WT"; git init -q "$WT" && git -C "$WT" remote add origin "$JOB_ROOT/repo.git" || fail "git init failed"; fi
# The owner marker: prune deletes a folder only when it carries this repository's marker and the controller's worktree is gone. Written before the fetch (a sync that fails leaves a
# folder prune knows) and again after the checkout (a tracked copy of a marker must not stay over it).
write_owner() { printf 'repo=%s\npath=%s\nclone=%s\nname=%s\ncontroller=%s\n' "$JOB_REPO_ID" "$JOB_OWNER_PATH" "$JOB_CLONE_PATH" "$(basename "$WT")" "${JOB_CONTROLLER:-}" > "$WT/.$PFX-owner"; }
write_owner
drop_index_lock "$WT"
git -C "$WT" config core.autocrlf "$JOB_AUTOCRLF"
set_lfs_folder "$WT"
check_poller
run_sync git -C "$WT" fetch -q --no-recurse-submodules origin "+refs/heads/$JOB_REF:refs/remotes/origin/$JOB_REF" || sync_fail "git fetch failed"
run_sync git -C "$WT" checkout -q -f --detach "refs/remotes/origin/$JOB_REF" || sync_fail "git checkout failed"
write_owner
# The run tests exactly the commit it was given: what the ref held at the fetch must be it (a ref is only a name; the controller's push may have been overwritten or the
# ref is not this run's). Infrastructure, with the two shas: the job moves on.
head_sha="$(git -C "$WT" rev-parse HEAD 2>/dev/null)"
[ -n "$JOB_COMMIT" ] && [ "$head_sha" = "$JOB_COMMIT" ] || fail "the checkout is at '$head_sha', not at the commit this run was given ('$JOB_COMMIT'; ref $JOB_REF)"
[ "$JOB_CHECKOUT" = per-run ] && clear_leftovers "$WT"
# the checkout is verified: the commit becomes the negotiation base of the next push and fetch (kept in repo.git and in the folder), the run's own tracking ref goes
set_base_refs "$WT" "$head_sha" "$(sub_key "$JOB_WORKTREE")"
capped 20 git -C "$WT" update-ref -d "refs/remotes/origin/$JOB_REF"      # (the reference-transaction hook runs: bounded)
sync_subs "$WT" ""
remove_run_refs
check_poller
state running
cd "$WT" || fail "no worktree folder"
# a command that starts a tool `mq tool` installed renews it (its record's write time is its last use: docs/clean.md)
[ -d "$JOB_ROOT/tools" ] && grep -lxF -- "bin=${JOB_CMD[0]##*/}" "$JOB_ROOT/tools"/* 2>/dev/null | while IFS= read -r f; do touch "$f"; done
[ -n "$JOB_TEST_DELAY_BEFORE_RUN_MS" ] && sleep "$(awk -v ms="$JOB_TEST_DELAY_BEFORE_RUN_MS" 'BEGIN { print ms / 1000 }')"    # test hook
# `set -m`: the command is the leader of its own process group, so a kill of -$CHILD reaches every process it forked, also late ones.
# TERM/INT/HUP are held off from the fork until CHILD is known (the trap would find no child to kill); the command itself gets them back
# (an ignored signal is inherited through exec). A stop that came meanwhile (agent writes `stop` before it sends TERM) runs on_stop now.
trap '' TERM INT HUP
times > "$RUNDIR/times.0" 2>/dev/null     # the CPU of the children reaped so far (git, ...): the command's share is what `times` adds after the wait
T_RUN0="$(now_ms)"
set -m
# The command writes its own `<pid> <start>` to `child` before it runs (SPAWN_REG): whoever ends a command whose runner died knows it is still this process, with no gap between the fork
# and the record. The runner's own write below is the fallback (the command's could not be written): the start is read up to 3 times and `child` is never written without one.
# The command's variables (the machine's `Env`, the thread grant, `-Env`) are applied by `env` here, to the command alone; `env` replaces itself by the command (the pid stays).
# `--` ends env's options, so that a command whose first word starts with `-` is the command (macOS's /usr/bin/env takes `--`, checked). A first word with `=` is still read as a
# variable, `--` or not: the controller refuses it (New-JobFile).
( trap - TERM INT HUP; exec bash -c "$SPAWN_REG" mq-run "$RUNDIR/child" /usr/bin/env -- "${JOB_ENV[@]}" "${JOB_CMD[@]}" ) </dev/null &
CHILD=$!
set +m
CHILD_START=
if [ ! -f "$RUNDIR/child" ]; then
  for i in 1 2 3; do
    CHILD_START="$(pstart "$CHILD")"; [ -n "$CHILD_START" ] && break
    [ -f "$RUNDIR/child" ] && break
    sleep 0.2
  done
  [ -f "$RUNDIR/child" ] || { [ -n "$CHILD_START" ] && { echo "$CHILD $CHILD_START" > "$RUNDIR/child.tmp" && mv -f "$RUNDIR/child.tmp" "$RUNDIR/child"; } 2>/dev/null; }
fi
CHILD_START="$(cut -s -d' ' -f2- "$RUNDIR/child" 2>/dev/null)"
trap on_stop TERM INT HUP
[ -f "$RUNDIR/stop" ] && on_stop
wait "$CHILD"
code=$?
CHILD=
# the command's own end: when no file says something ended it, a stop that comes later (on_stop, in the post-command phase) does not turn this code into 3
if [ ! -f "$RUNDIR/stop" ] && [ ! -f "$RUNDIR/preempted" ] && [ ! -f "$RUNDIR/hung" ] && [ ! -f "$RUNDIR/limit" ] && [ ! -f "$RUNDIR/nopoller" ] && [ ! -f "$RUNDIR/blind" ]; then CMD_CODE=$code; fi
end_command
log "command took $(( (RUN_MS + 500) / 1000 )) s, exit $code"
# test hook: the runner is held after the command (in steps of 0.2 s, so that a TERM is answered at once)
if [ -n "$JOB_TEST_DELAY_AFTER_RUN_MS" ]; then i=0; while [ "$i" -lt $(( JOB_TEST_DELAY_AFTER_RUN_MS / 200 )) ]; do sleep 0.2; i=$((i + 1)); done; fi
# a hand stop comes first (as in check_poller and sync_fail): a `-Stop` that came with the busy flag is a hand stop (130, never run again), not a preemption (3, retried);
# then the watchdog's own end (124: a job that hit its limit never runs again, whatever stop landed after the watchdog wrote its file), then a stop that is not by hand
if [ -f "$RUNDIR/stop" ] && [ "$(cat "$RUNDIR/stop" 2>/dev/null)" = hand ]; then log "stopped by hand (-Stop)"; infra "stopped by hand: -Stop"; code=130
elif [ -n "$CMD_CODE" ]; then :      # the command ended on its own (no file said otherwise when it did): a heartbeat round that saw its child before end_command may write preempted / limit / nopoller / blind after the wait, and none of them ended anything
elif [ -f "$RUNDIR/hung" ] || [ -f "$RUNDIR/limit" ]; then
  # the run's own watchdog ended it: a failed job (exit 124, never retried), not infrastructure
  why="$(cat "$RUNDIR/hung" "$RUNDIR/limit" 2>/dev/null | head -1)"
  log "stopped: $why"; infra "$why"; code=124
elif [ -f "$RUNDIR/stop" ]; then log "stopped by -Stop"; infra "stopped by -Stop"; code=3      # (a command that ended on its own keeps its code: the CMD_CODE branch above, as the Windows runner's KilledWhileRunning)
elif [ -f "$RUNDIR/preempted" ]; then
  why="the busy flag says '$(cat "$RUNDIR/preempted")'"
  log "stopped: $why; the job moves to another machine"; infra "preempted: $why"; code=3
elif [ -f "$RUNDIR/nopoller" ]; then
  why="no poller for $(cat "$RUNDIR/nopoller") s (nobody follows this run)"
  log "stopped: $why"; infra "$why"; code=3
elif [ -f "$RUNDIR/blind" ]; then
  # the watchdog could not read the process list for too long: no limit but the command's own was watching it (infrastructure: the job moves to another machine)
  why="$(cat "$RUNDIR/blind")"
  log "stopped: $why"; infra "$why"; code=3
fi
write_result "$code"
stop_leftovers
finish "$code"
