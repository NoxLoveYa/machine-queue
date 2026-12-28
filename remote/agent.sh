# agent.sh -- the part of the controller (`mq remote`) that runs ON a macOS worker (bash 3.2, LF). The controller sends a prelude
# (ACTION='...'; ROOT="$HOME"'/mq'; ...) plus this text over `ssh host bash -s`. Actions: prepare, start, poll, stop, probe, prune.
# Every answer is one `RC...` line (probe: key=value lines).
#
# The prelude's variables (an upper-case name per key of the controller's call; each is optional unless said):
#   ACTION, ROOT                    always. ROOT is the worker's folder (`~/` is already expanded to "$HOME").
#   MQ_PREFIX                       the project's `Prefix` (default `mq`): names the owner marker `.<prefix>-owner` and the `<prefix>-cleanup:` line.
#   PATH_APPEND                     colon-separated folders appended to PATH (the machine's `PathAppend`; a leading `~/` means $HOME).
#   CHANNEL                         the toolchain to report: `rustc +CHANNEL -Vv` gives the probe's `rustc=` line; empty = no line, nothing compared.
#   PROBE_XWIN                      non-empty = the probe also reports `xwin=` (the cargo preset's cross-build tool).
#   HEAVY_MATCH, HEAVY_IGNORE       the machine's `Heavy` section: extended regular expressions (case-insensitive) on a process's command line.
#   HEAVY_STATE_GLOB, HEAVY_NAME    a process that matches HEAVY_MATCH and not HEAVY_IGNORE is a heavy job; the probe says `heavy=<HEAVY_NAME, default yes>`.
#   RUN_ID, OFFSET, WHY, RUNNER_B64, JOB_B64, KEEP_B64, REPO, CLONE, LEASED, BUDGET_GB, APPLY, BOOT_CMD, STALE_LONG_SEC: the action's own arguments.
#   TEST_*                          test hooks, never set in production.
# The agent's clock (`elapsed`): seconds since this shell started, read on perl's CLOCK_MONOTONIC when perl answers (taken ONCE here, as the runner's MONO_PERL), else bash's $SECONDS. $SECONDS follows the
# wall clock in bash: a step backward would lengthen every wait of this call (the answer lost to the watchdog), a step forward shorten it (a repeated `start` answering "no pid within 45 s" at once).
# Both are seconds since the start, so a reading that falls back to $SECONDS is still comparable with one taken from perl.
mono_perl() { /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d", clock_gettime(CLOCK_MONOTONIC)' 2>/dev/null; }
# The call's clock starts when this shell started, not when the script arrived (the watchdog, the prelude and the bash read of stdin came before): MONO0 is perl's now less the seconds
# bash has run ($SECONDS counts from the shell's start; a step of the wall clock in the few seconds before this line is not seen).
# A $SECONDS outside 0..120 (the wall clock stepped in the shell's first moments) is not a count of seconds since the start: taken as 0 (a bootstrap lasts a few seconds).
[ -z "$TEST_SECONDS_PRESET" ] || SECONDS=$((SECONDS + TEST_SECONDS_PRESET))      # test hook: the wall clock steps in the shell's first moments, before MONO0 is read
MONO0=; [ -n "$TEST_NO_PERL" ] || { MONO0="$(mono_perl)"; [ -z "$MONO0" ] || { s=$SECONDS; [ "$s" -ge 0 ] && [ "$s" -le 120 ] || s=0; MONO0=$((MONO0 - s)); }; }
[ -z "$TEST_SECONDS_STEP" ] || SECONDS=$((SECONDS + TEST_SECONDS_STEP))      # test hook: the wall clock steps here too (run_bounded steps it again, while its command runs): `elapsed` must not notice
elapsed() {
  local t
  if [ -n "$MONO0" ] && t="$(mono_perl)" && [ -n "$t" ]; then echo $((t - MONO0)); else echo "$SECONDS"; fi
}
eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"
[ -z "$JOB_TEST_PATH_FRONT" ] || PATH="$JOB_TEST_PATH_FRONT:$PATH"      # test hook: a folder of stubs in front of what `brew shellenv` put first (Homebrew's git)
PFX="${MQ_PREFIX:-mq}"
case "$PFX" in *[!A-Za-z0-9_-]*) echo 'RC-FAIL bad prefix'; exit 3 ;; esac
# $1 = colon-separated folders (a leading `~/` is $HOME), appended to PATH.
path_append() {
  local d IFS=:
  for d in $1; do
    case "$d" in "~/"*) d="$HOME/${d:2}" ;; esac
    [ -n "$d" ] && PATH="$PATH:$d"
  done
  export PATH
}
path_append "${PATH_APPEND:-}"
# A run id becomes a folder name: only the generated shape (yyyymmdd-hhmmss-xxxxxxxx, x = hex; 4 hex digits of the older controllers are accepted too) is accepted.
case "$ACTION" in
start|poll|stop)
  case "$RUN_ID" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *) echo 'RC-FAIL bad run id'; exit 3 ;;
  esac ;;
esac
RD="$ROOT/run/$RUN_ID"
small() { [ -f "$1" ] && tr -d '\r\n' < "$1" || true; }
busy_text() { if [ -f "$ROOT/busy" ]; then b="$(small "$ROOT/busy")"; echo "${b:-drain}"; else echo none; fi; }
# A process is named by `<pid> <start>` (ps lstart): a pid alone is reused. EVERY start time is read through `lps` (the same function is in runner.sh): `ps -o lstart` follows TZ and
# LC_*, and a start that reads differently in the runner and here would make a live run look like a stranger's.
lps() { /usr/bin/env -u TZ LC_ALL=C ps "$@"; }
pstart() { lps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
# This call is on record while it runs: `$ROOT/calls/<pid>` holds `<pid> <start>` of this `bash -s`, removed when the call ends (the EXIT trap; the watchdog's own kill of the call
# is in the same trap). The cleanup of older calls (stop_stale_agent_calls) ends only a call that is on record with the start it still has: a user's own `ssh host bash -s` is never ours.
CALLREG=
if [ -n "$ROOT" ] && mkdir -p "$ROOT/calls" 2>/dev/null; then
  CALL_START="$(pstart $$)"
  [ -n "$CALL_START" ] && echo "$$ $CALL_START" > "$ROOT/calls/$$" 2>/dev/null && CALLREG="$ROOT/calls/$$"
  [ -n "$CALLREG" ] && trap 'rm -f "$CALLREG"; kill "$MQ_DOG" 2>/dev/null' EXIT
fi
# $1 = a pid file's text. A lock owner: the pid lives and (when a start is recorded) has that start.
owner_alive() {
  local p="${1%% *}" rec="${1#* }" now
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  [ "$1" = "$p" ] && return 0
  now="$(pstart "$p")"
  [ -z "$now" ] || [ "$now" = "$rec" ]
}
# The runner of a run: same pid AND start, and its command line names the run folder. $1 = pid file text, $2 = run folder.
# Returns 0 = it is the runner, 1 = it is not (the pid is dead, or belongs to a stranger with another start, or no start was
# recorded), 2 = cannot tell (ps does not answer for a pid that lives): nothing may be concluded, killed or closed then.
runner_state() {
  local p="${1%% *}" rec="${1#* }" now
  [ -n "$p" ] || return 1
  kill -0 "$p" 2>/dev/null || return 1
  [ "$1" != "$p" ] || return 1
  now="$(pstart "$p")"
  [ -n "$TEST_CIM_UNREADABLE" ] && now=      # test hook: the process list cannot be read
  if [ -n "$TEST_STATE_UNKNOWN_FROM" ]; then STATE_READS=$((STATE_READS + 1)); [ "$STATE_READS" -ge "$TEST_STATE_UNKNOWN_FROM" ] && now=; fi      # test hook: from the N-th reading on (the pid lives) ps does not answer
  [ -n "$now" ] || return 2
  [ "$now" = "$rec" ] || return 1
  ps -o command= -p "$p" 2>/dev/null | grep -qF -- "$2"
}
is_runner() { runner_state "$@"; [ $? -eq 0 ]; }
# The tree below the process $1 as `<pid>|<start>` lines, children first, from ONE `ps` snapshot (the same function is in runner.sh: a pid that died and was given to another
# process cannot make a stranger's children look like ours). $2 = the start $1 must have (another start: a stranger holds the pid: no output); empty = any.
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
# TERM to the process group of $1 (the leader of a group of its own) and to every process of its tree; whatever still lives after 5 s gets KILL ($3 = hard: KILL at once). $2 = the
# start of $1: when another process holds the pid now, nothing is ours (the group id of a group that still has a member is never given away) and nothing is signalled.
kill_tree() {
  local procs i ls
  ls="$(pstart "$1")"
  [ -n "$2" ] && [ -n "$ls" ] && [ "$ls" != "$2" ] && return 0
  procs="$(tree_procs "$1" "$2")"
  if [ "$3" != hard ]; then
    kill -TERM -- "-$1" 2>/dev/null
    signal_procs TERM "$procs"
    for i in 1 2 3 4 5 6 7 8 9 10; do
      procs_alive "$procs" || kill -0 -- "-$1" 2>/dev/null || return 0
      sleep 0.5
    done
  fi
  kill -KILL -- "-$1" 2>/dev/null
  signal_procs KILL "$procs"
}
# `exit` appears whole (rename) and only once; `infra` (why the infrastructure, not the command, ended the run) comes first.
write_exit() {
  local t="$RD/exit.$$.tmp"
  [ -f "$RD/exit" ] && return 0
  [ -n "$1" ] && printf %s "$1" > "$RD/infra"
  # a temp of its own, linked in (ln fails when `exit` stands: the first closer's code stays; a plain mv would replace it), the temp removed either way
  echo "${2:-3}" > "$t" || return 1
  [ -n "$TEST_EXIT_FIRST" ] && echo "$TEST_EXIT_FIRST" > "$RD/exit"      # test hook: another closer's `exit` appears between the check above and the link
  ln "$t" "$RD/exit" 2>/dev/null || [ -f "$RD/exit" ] || mv "$t" "$RD/exit"      # (no hard links on this file system: the rename, as before)
  rm -f "$t"
  [ -f "$RD/exit" ]
}
# Closes the run $RD whose runner cannot write its own `exit` (killed by pid, gone, found dead by prepare). One order, the runner's own (and the watcher's in runner.sh): a stop
# by hand (the `stop` file says `hand`) is 130; else the result the runner already classified (`result` = `<code>\n<infra>`; a file that does not parse is ignored); else a
# standing `hung`/`limit` is 124 with that file's text; else 3, infrastructure, with $2. $1 = the reason a hand stop gives. (`result` before `limit`: a natural exit may be followed by one.)
close_run() {
  local c
  if [ "$(small "$RD/stop")" = hand ]; then write_exit "$1" 130; return 0; fi
  c="$(sed -n 1p "$RD/result" 2>/dev/null | tr -d '\r')"
  if [[ $c =~ ^-?[0-9]{1,9}$ ]]; then write_exit "$(sed -n 2p "$RD/result" 2>/dev/null | tr -d '\r')" "$c"; return 0; fi
  if [ -f "$RD/hung" ] || [ -f "$RD/limit" ]; then write_exit "$(cat "$RD/hung" "$RD/limit" 2>/dev/null | head -1)" 124; return 0; fi
  write_exit "$2" 3
}
# The command of a run whose runner is gone. `child` holds `<pid> <start>` (the runner writes both): only a process that still has that start is ours (a reused pid is
# a stranger; a start that was not recorded proves nothing). Its process group and its tree get TERM, and KILL after 5 s. $1 = the run folder.
kill_child() {
  local cf cp cs
  cf="$(small "$1/child")"; [ -n "$cf" ] || return 0
  cp="${cf%% *}"; cs="${cf#* }"
  [ "$cf" != "$cp" ] && [ -n "$cp" ] && [ "$(pstart "$cp")" = "$cs" ] || return 0
  kill_tree "$cp" "$cs"
  echo "remote: the runner is gone: its command (pid $cp) was ended" >> "$1/log"
  rm -f "$1/child"
}
# The git call of the sync (fetch, checkout) of a run whose runner is gone: `sync` holds `<pid> <start>` while the call runs (the runner writes it, as `child`), and the call is the
# leader of a process group of its own. Ended only while it is still that process (a reused pid is a stranger), before the run's locks are freed (it writes into the worktree).
# The file goes AFTER the kill (up to 5 s): a second caller that looks meanwhile (the runner's own watchdog, another -Stop) finds it and waits for the same end instead of freeing the lock early.
# $1 = the run folder. `capped` is the same for the runner's bounded git calls on the run's refs (a hook that never ends): $1/capped, ended the same way.
kill_recorded_of() {
  local sf sp ss
  sf="$(small "$1/$2")"; [ -n "$sf" ] || return 0
  sp="${sf%% *}"; ss="${sf#* }"
  if [ "$sf" != "$sp" ] && [ -n "$sp" ] && [ "$(pstart "$sp")" = "$ss" ]; then
    kill_tree "$sp" "$ss"
    echo "remote: the runner is gone: its $3 (pid $sp) was ended" >> "$1/log"
  fi
  rm -f "$1/$2"
}
kill_sync_of() { kill_recorded_of "$1" sync 'git sync'; }
kill_capped_of() { kill_recorded_of "$1" capped 'git call on the refs'; }
# Locks a dead or killed runner left (its `held` file): removed only while they still carry that runner's whole name, `<pid> <start>` as its `pid` file holds it ($1; a lock a stranger
# took over with the same pid but another start is the stranger's). A `pid` file with no start names the pid alone.
remove_run_locks() {
  local d own="$1" ownp="${1%% *}"
  [ -n "$ownp" ] && [ -f "$RD/held" ] || return 0
  while read -r d; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    if [ "$own" = "$ownp" ]; then [ "$(small "$d/pid" | cut -d' ' -f1)" = "$ownp" ] && rm -rf "$d"
    else [ "$(small "$d/pid")" = "$own" ] && rm -rf "$d"; fi
  done < "$RD/held"
}
# The first 8 bytes (16 hex) of the SHA-1 of $1: the key of a worktree (a submodule's path), as the controller and the runner compute it.
sub_key() { printf %s "$1" | shasum | cut -c1-16; }
# The refs a run pushed to repo.git (wip-run/<run id>, wipsub-run/<run id>/<key>) when its runner was ended without its own cleanup (killed by pid, or gone): one git call, bounded by this
# call's own watchdog. $1 = the run id. Never fails.
remove_run_refs_of() {
  local gd="$ROOT/repo.git" f
  [ -f "$gd/HEAD" ] || return 0
  f="$(mktemp)" || return 0
  git --git-dir "$gd" for-each-ref --format='delete %(refname)' "refs/heads/wip-run/$1" "refs/heads/wipsub-run/$1" > "$f" 2>/dev/null
  [ -s "$f" ] && delete_refs "$f" refs/heads/wip-run refs/heads/wipsub-run > /dev/null
  rm -f "$f"
  return 0
}

# Runs the command `$3...` with stdin from the file $2 (/dev/null for none) in a process group of its own, and ends it with what it started when it is still there after $1 seconds.
# Returns its exit code, 124 when it was ended.
run_bounded() {
  local secs=$1 in=$2 p t timed=0; shift 2
  # the bound is a `sleep` of its own, not a reading of a clock: the machine's clock may step (and $SECONDS with it), a count of 0.1 s ticks runs long when the process is throttled
  # (taskpolicy -b) and each `ps` / `sleep` takes more than it should; a sleep runs for its time whatever else is slow. A bound of 0 ends at once.
  sleep "$secs" >/dev/null 2>&1 & t=$!
  set -m
  ( "$@" ) <"$in" >/dev/null 2>&1 &
  p=$!
  set +m
  [ -z "$TEST_SECONDS_STEP" ] || { SECONDS=$((SECONDS + TEST_SECONDS_STEP)); TEST_SECONDS_STEP=; }      # test hook: the wall clock steps once while the command runs (the bound must not notice)
  while :; do
    case "$(ps -o stat= -p "$p" 2>/dev/null)" in ''|Z*) break ;; esac      # gone, or a zombie not reaped yet
    kill -0 "$t" 2>/dev/null || { timed=1; break; }
    sleep 0.1
  done
  kill "$t" 2>/dev/null; wait "$t" 2>/dev/null
  if [ "$timed" = 1 ]; then kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; return 124; fi
  wait "$p"
}
# Deletes the refs named in the file $1 (one `delete <ref>` line each) from repo.git, and prints how many are gone. $2... = the ref prefixes they are under.
# One `update-ref --stdin` is all or nothing: one ref that cannot be locked keeps every other one. So (1) a `.lock` file older than an hour under those prefixes (and refs/mq-base), and
# the repository's `packed-refs.lock`, go first (no live git holds a ref lock that long: the one a killed `update-ref` left, which would stop every later delete), (2) when the batch
# fails each ref is deleted alone, (3) the count is what a new listing no longer shows. Each call is ended after 30 s / 20 s (a hook that never ends); the first one that is ended
# stops the rest, also of later calls in this run of the agent (REFS_HUNG: `prepare` closing several dead runs waits for one hook, not for each).
# The seconds a bounded step may take: $1 (its own bound), or what is left of this call before the CALLER gives up on it (MQ_CALL_SEC, set by watchdog.sh: the caller's timeout, not the
# watchdog's, which fires 20 s later; `elapsed` counts from the start of this shell) less 10 s, when that is less; 0 = nothing is left. The 10 s: the caller's clock starts before the ssh handshake
# (up to the 8 s ConnectTimeout), this shell's after it (agent.ps1: Get-CallLeftMs does the same). The wait and the ref deletions of a `stop` must not be the thing
# that runs the call past its caller's timeout (the answer would be lost, the stop reported as failed though the run closed).
time_left() {
  local l
  [ -n "$MQ_CALL_SEC" ] || { echo "$1"; return 0; }
  l=$(( MQ_CALL_SEC - $(elapsed) - 10 )); [ "$l" -gt 0 ] || l=0
  [ "$l" -lt "$1" ] && echo "$l" || echo "$1"
}
delete_refs() {
  local gd="$ROOT/repo.git" f="$1" r listed still b; shift
  [ -n "$REFS_HUNG" ] && { echo 0; return 0; }      # a deletion of this call was ended already (a hook that never ends): the next ones would wait as long again, and the prune deletes later
  # (`packed-refs.lock` is in the repository's top folder: every delete of a packed ref needs it, and a killed `update-ref` leaves it)
  [ -f "$gd/packed-refs.lock" ] && [ -n "$(find "$gd/packed-refs.lock" -maxdepth 0 -mmin +60 2>/dev/null)" ] && rm -f "$gd/packed-refs.lock"
  for r in "$@" refs/mq-base; do [ -d "$gd/$r" ] && find "$gd/$r" -type f -name '*.lock' -mmin +60 -delete 2>/dev/null; done
  listed="$(wc -l < "$f" | tr -d ' ')"
  b="$(time_left 30)"
  if [ "$b" -lt 1 ]; then echo 0; return 0; fi      # no time left in this call: the refs stay, the prune deletes them
  if ! run_bounded "$b" "$f" git --git-dir "$gd" update-ref --stdin; then
    while read -r _ r; do
      b="$(time_left 20)"; [ "$b" -ge 1 ] || { REFS_HUNG=1; break; }
      run_bounded "$b" /dev/null git --git-dir "$gd" update-ref -d "$r"
      [ $? -eq 124 ] && { REFS_HUNG=1; break; }
    done < "$f"
  fi
  still="$(git --git-dir "$gd" for-each-ref --format='delete %(refname)' "$@" refs/mq-base 2>/dev/null | grep -cxFf "$f")"
  echo $((listed - still))
}

# A lock is a folder made atomically (mkdir) with its owner `<pid> <start>` inside (the same as the runner's). $1 = the folder, $PME = this
# process's name. A stale lock (its owner is gone) is taken over by renaming it away. 0 = taken, 1 = held by a live owner.
take_lock() {
  local dir=$1 text try tomb seen age
  for try in 1 2 3; do
    if mkdir "$dir" 2>/dev/null; then echo "$PME" > "$dir/pid"; return 0; fi
    text="$(cat "$dir/pid" 2>/dev/null)"
    if [ -z "$text" ]; then
      # (a negative age, the clock stepped back, is old: a grace that grew with the step would hold the folder for ever)
      age=$(( $(date +%s) - $(stat -f %m "$dir" 2>/dev/null || echo 0) ))
      [ "$age" -ge 0 ] && [ "$age" -lt 10 ] && return 1
    elif owner_alive "$text"; then
      return 1
    fi
    tomb="$dir.stale.$$.$RANDOM"
    mv "$dir" "$tomb" 2>/dev/null || return 1
    seen="$(cat "$tomb/pid" 2>/dev/null)"
    if [ "$seen" != "$text" ]; then mv "$tomb" "$dir" 2>/dev/null; return 1; fi
    rm -rf "$tomb"
  done
  return 1
}
# Deletes the worktree folder $1 under the worktree's lock: 0 = deleted, 3 = a run holds the lock, 1 = could not (renamed nothing), 2 = this
# process cannot be named (its own start is unreadable: no lock can be taken).
delete_worktree() {
  local n=$1 lock="$ROOT/lock/$1" trash="$ROOT/wt/.trash-$$-$RANDOM" rc=1
  [ -n "$PME_START" ] || return 2
  take_lock "$lock" || return 3
  mv "$ROOT/wt/$n" "$trash" 2>/dev/null && rc=0
  [ "$(cat "$lock/pid" 2>/dev/null)" = "$PME" ] && rm -rf "$lock"
  [ "$rc" -eq 0 ] && rm -rf "$trash"     # the worktree is gone once renamed; trash that survives is cleared by the next -Apply
  return $rc
}

# Seconds in a `ps -o etime` value: [[dd-]hh:]mm:ss.
etime_sec() {
  local e=$1 d=0 h=0 m=0 s=0 a b c
  case "$e" in *-*) d=${e%%-*}; e=${e#*-} ;; esac
  IFS=: read -r a b c <<EOF
$e
EOF
  if [ -n "$c" ]; then h=$a; m=$b; s=$c; else m=$a; s=$b; fi
  echo $(( 10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#${s:-0} ))
}
# The descendants of $1 that are not a runner (a runner's command line names bin/runner.sh: it is left alone with all it started), deepest first.
call_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do ps -o command= -p "$c" 2>/dev/null | grep -q 'bin/runner\.sh' || { call_tree "$c"; echo "$c"; }; done; }
# Leftovers of older agent calls (a call whose client died while the script blocks).
# Ours only: a call that is ON RECORD (`$ROOT/calls/<pid>` = `<pid> <start>`, written by every call at its start) with the start it still has, whose command line is EXACTLY
# `$BOOT_CMD` (bash -s) and that is older than $STALE_LONG_SEC (every call here is judged by the long limit: a call is `bash -s` whatever its timeout), with its descendants. A
# `bash -s` nobody here registered (a user's own `ssh host bash -s`) is never touched, but a call of ours that never got on record is: see below. Never this call or an ancestor of it, never a runner, never sshd. The
# age is wall-clock (etime): a step of the clock forward by more than the limit could make a live call look stale (the call cannot outlive its limit
# otherwise; remote-lib.ps1 refuses a timeout that does). At most 100 per run. One `<prefix>-cleanup:` line per call, also in $ROOT/agent-cleanup.log.
UNREG_CMD='bash -s mq-call'      # the exact command line of every call of ours (remote-lib.ps1 Get-RemoteCommand); a user's own `bash -s` differs
stop_stale_agent_calls() {
  local limit="${TEST_STALE_LONG_SEC:-$STALE_LONG_SEC}" cmd="${TEST_BOOT_CMD:-$BOOT_CMD}" safe=" " x f rec pid st et cl age ids calls=0 ucmd ulimit
  [ -n "$limit" ] && [ -n "$cmd" ] || return 0
  x=$$
  while [ -n "$x" ] && [ "$x" -gt 1 ]; do safe="$safe$x "; x="$(ps -o ppid= -p "$x" 2>/dev/null | tr -d ' ')"; done
  for f in "$ROOT"/calls/*; do
    [ -f "$f" ] || continue
    [ "$calls" -lt 100 ] || break
    rec="$(small "$f")"; pid="${rec%% *}"; st="${rec#* }"
    # an entry whose process is gone, or is another process now (a reused pid), is a dead call's: dropped, nothing signalled
    if [ -z "$pid" ] || [ "$rec" = "$pid" ] || ! kill -0 "$pid" 2>/dev/null || [ "$(pstart "$pid")" != "$st" ]; then rm -f "$f"; continue; fi
    case "$safe" in *" $pid "*) continue ;; esac
    cl="$(ps -o command= -p "$pid" 2>/dev/null | sed -E 's/^ +//; s/ +$//')"
    # (a call of an older controller is a plain `bash -s`: on record, so still ours)
    [ "$cl" = "$cmd" ] || { [ -z "$TEST_BOOT_CMD" ] && [ "$cl" = 'bash -s' ]; } || continue
    et="$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"; [ -n "$et" ] || continue
    age="$(etime_sec "$et")"
    [ "$age" -gt "$limit" ] || continue
    end_stale_call "$pid" "$age" "$f"
    calls=$((calls + 1))
  done
  # A call that never got on record: it is stuck before its script arrived (the script is what writes the record), so only its command line tells it: every call of ours is exactly
  # `bash -s mq-call` ($UNREG_CMD), which a user's own `ssh host bash -s` never is. Ended by the same rule (older than the long limit, never this call or an ancestor, never a runner).
  # (Test hooks: TEST_UNREG_CMD and TEST_STALE_UNREG_SEC, a command line and a limit of the test's own, so that a test never ends another session's call.)
  ucmd="${TEST_UNREG_CMD:-$UNREG_CMD}"; ulimit="${TEST_STALE_UNREG_SEC:-$STALE_LONG_SEC}"
  if [ -n "$ulimit" ] && [ "$calls" -lt 100 ]; then
    ids="$(ps -axo pid=,etime=,command= 2>/dev/null | awk -v c="$ucmd" '{ p = $1; e = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); if ($0 == c) print p " " e }')"
    while read -r pid et; do
      [ -n "$pid" ] && [ -n "$et" ] || continue
      case "$safe" in *" $pid "*) continue ;; esac
      [ -f "$ROOT/calls/$pid" ] && continue
      age="$(etime_sec "$et")"
      [ "$age" -gt "$ulimit" ] || continue
      [ "$(ps -o command= -p "$pid" 2>/dev/null | sed -E 's/^ +//; s/ +$//')" = "$ucmd" ] || continue
      end_stale_call "$pid" "$age" ""
      calls=$((calls + 1)); [ "$calls" -lt 100 ] || break
    done <<EOF
$ids
EOF
  fi
  return 0
}
# Ends the leftover call $1 (age $2 s) with its descendants, drops its record $3 (may be empty) and reports it.
end_stale_call() {
  local pid=$1 age=$2 f=$3 ids n line
  ids="$(call_tree "$pid" | tr '\n' ' ')"
  kill -TERM $ids "$pid" 2>/dev/null
  sleep 1
  kill -KILL $ids "$pid" 2>/dev/null
  [ -z "$f" ] || rm -f "$f"
  n=$(echo "$ids" | wc -w | tr -d ' '); n=$((n + 1))
  line="$PFX-cleanup: stopped leftover agent call pid $pid (age $((age / 60)) min, $n processes)"
  echo "$line"
  echo "$(date '+%Y-%m-%dT%H:%M:%S') $line" >> "$ROOT/agent-cleanup.log" 2>/dev/null
}

case "$ACTION" in
prepare)
  mkdir -p "$ROOT/wt" "$ROOT/run" "$ROOT/bin" "$ROOT/slot" "$ROOT/lock"
  stop_stale_agent_calls
  [ -f "$ROOT/repo.git/HEAD" ] || git init --bare -q "$ROOT/repo.git"
  # A push never runs its own `gc --auto` (unbounded, normal priority, inside the controller's push): the prune's gc is the one, bounded and at low priority (idempotent).
  # (set only when it is not yet: a rewrite of `config` on every prepare is load for nothing)
  [ "$(git --git-dir "$ROOT/repo.git" config --get receive.autogc 2>/dev/null)" = false ] || git --git-dir "$ROOT/repo.git" config receive.autogc false 2>/dev/null
  # A run folder with no `exit` whose runner is gone (the machine restarted, the runner was killed) and whose heartbeat is older than twice its poll limit is closed here: its
  # command is ended if it still lives (kill_child), its locks are freed and the run ends as infrastructure (exit 3). Otherwise it stays for ever, every probe counts it and
  # it is never pruned. A runner that lives, or that ps cannot tell apart (runner_state 2), is left alone.
  for rd0 in "$ROOT"/run/*; do
    [ -d "$rd0" ] && [ ! -f "$rd0/exit" ] || continue
    # A folder no start ever got going (a start refused by a full disk or a missing permission leaves it): no claim, no pid, no job, and not touched for 2 minutes (a start
    # makes its claim within a second of the folder). Nothing can follow it: dropped.
    if [ ! -e "$rd0/claim" ] && [ ! -e "$rd0/pid" ] && [ ! -e "$rd0/job.sh" ]; then
      m0="$(stat -f %m "$rd0" 2>/dev/null)"
      if [ -n "$m0" ] && [ $(( $(date +%s) - m0 )) -gt 120 ]; then rm -rf "$rd0"; continue; fi
    fi
    pl="$(sed -n "s/^JOB_POLL_LIMIT=['\"]*\([0-9][0-9]*\).*/\1/p" "$rd0/job.sh" 2>/dev/null | head -1)"; : "${pl:=300}"
    if [ -f "$rd0/heartbeat" ]; then hb0="$(stat -f %m "$rd0/heartbeat" 2>/dev/null)"; else hb0="$(stat -f %m "$rd0" 2>/dev/null)"; fi
    [ -n "$hb0" ] && [ $(( $(date +%s) - hb0 )) -gt $(( 2 * pl )) ] || continue
    pt0="$(small "$rd0/pid")"
    runner_state "$pt0" "$rd0"; [ $? -eq 1 ] || continue
    RD="$rd0"
    kill_child "$rd0"
    kill_sync_of "$rd0"
    kill_capped_of "$rd0"
    remove_run_locks "$pt0"
    echo 'remote: the runner is gone (machine restarted or runner killed); prepare closed the run' >> "$rd0/log"
    close_run 'stopped by hand: -Stop (the runner is gone)' 'runner gone (machine restarted or runner killed)'
    remove_run_refs_of "$(basename "$rd0")"      # after the exit: the run is closed whatever the repository's hooks do (one that never ends is waited for once, REFS_HUNG)
  done
  RD="$ROOT/run/$RUN_ID"
  # Old finished runs go; a run without an exit file may still be running.
  for d in $(ls -t "$ROOT/run" | tail -n +31); do [ -f "$ROOT/run/$d/exit" ] && rm -rf "$ROOT/run/$d"; done
  # Temp copies of the runner that a start left behind (it died between the write and the rename): the shared one older agents write, and the per-run ones.
  find "$ROOT/bin" "$ROOT/run" \( -name 'runner.sh.*' -o -name 'job.sh.tmp' \) -type f -mmin +10 -delete 2>/dev/null
  echo "RC-OK busy=$(busy_text)"
  ;;
start)
  mkdir -p "$RD"
  # The runner's pid (the first word of its `pid` file) once it has written the line `<pid> <start>`; '' when it did not within $1 x 0.3 s, or a
  # stop or an exit came first.
  wait_runner_pid() {
    local end=$(( $(elapsed) + $1 )) w re='^([0-9]+) '      # $1 = seconds (time that passed: `elapsed` does not follow the wall clock)
    while [ "$(elapsed)" -lt "$end" ]; do
      w="$(small "$RD/pid")"
      if [[ $w =~ $re ]]; then echo "${BASH_REMATCH[1]}"; return 0; fi
      [ -f "$RD/stop" ] || [ -f "$RD/exit" ] && return 1
      sleep 0.3
    done
    return 1
  }
  # 0 when the job file in this run folder is the job this call carries (the retry of a start whose answer was lost sends the very same text), 1 when it is another job's.
  job_is_ours() {
    local t rc=1
    t="$(mktemp)" || return 0
    printf %s "$JOB_B64" | base64 -D > "$t" 2>/dev/null && cmp -s "$t" "$RD/job.sh" && rc=0
    rm -f "$t"
    return $rc
  }
  # A claim an earlier start left and died after (killed, the machine went down before its job file was whole): no job file, no pid, no exit, its owner gone, and the claim older than 30 s
  # (a live start writes the job within a moment of its claim). The owner is the claiming call: `claim/owner` holds its `<pid> <start>`; a claim whose owner still lives (a start slowed down
  # by a stalled disk, say) is never taken over, however old; a claim with no owner file (the call died between its mkdir and its first write, or an older agent made it) goes by age alone.
  # It goes with the half-written temp files, and this start takes the claim.
  if [ -d "$RD/claim" ] && [ ! -e "$RD/job.sh" ] && [ ! -e "$RD/pid" ] && [ ! -e "$RD/exit" ]; then
    cm="$(stat -f %m "$RD/claim" 2>/dev/null)"
    # (a negative age, the clock stepped back since the claim was made, is old: the age would never pass 30 s until the clock caught up; as take_lock)
    age=; [ -n "$cm" ] && age=$(( $(date +%s) - cm ))
    if [ -n "$age" ] && { [ "$age" -gt 30 ] || [ "$age" -lt 0 ]; } && ! owner_alive "$(small "$RD/claim/owner")"; then
      rm -f "$RD/job.sh.tmp" "$RD"/bin/runner.sh.* "$RD/claim/owner" 2>/dev/null; rmdir "$RD/claim" 2>/dev/null
    fi
  fi
  # The claim: only the call whose mkdir succeeds starts a runner. `mq remote` repeats `start` with the same run id when ssh ends with 255 (the
  # answer of the first call was lost while it still ran): that call finds the claim, waits for the runner's pid and answers with it.
  if ! mkdir "$RD/claim" 2>/dev/null; then
    # mkdir fails because the claim EXISTS (an earlier start made it), or for another reason (the run folder refuses new files: no room, no permission): the other reason
    # ends at once, there is nobody to wait for. An empty folder this call made is removed.
    if [ ! -d "$RD/claim" ]; then rmdir "$RD" 2>/dev/null; echo "RC-FAIL cannot write the run folder $RD (no room or no permission)"; exit 3; fi
    # M1: the claim is another JOB's when its job file is not this one (two controllers drew one run id): this start must never answer that run's pid. The first start writes the
    # job file within a moment of its claim: waited for up to 10 s; the job file is compared whole (the retry of a lost answer sends the very same one).
    jend=$(( $(elapsed) + 10 )); while [ ! -s "$RD/job.sh" ] && [ "$(elapsed)" -lt "$jend" ] && [ ! -f "$RD/exit" ]; do sleep 0.3; done
    if [ -s "$RD/job.sh" ] && ! job_is_ours; then echo 'RC-FAIL run id taken by another job'; exit 3; fi
    if w="$(wait_runner_pid 45)"; then echo "RC-STARTED $w"; exit 0; fi
    echo 'RC-FAIL this run id was claimed by an earlier start that got no runner going (stopped, or no pid within 45 s)'; exit 3
  fi
  # One runner copy per run, written to a temp file and renamed in: bash reads a script by byte offset from the open file, so a runner that
  # waits in a file somebody rewrites in place would run fragments of the new text. A shared bin/runner.sh is exactly that for every checkout
  # whose agent still rewrites it, so this run keeps its own copy in its own folder (the path still names bin/runner.sh and the run folder).
  # A runner text that does not decode, is empty or does not parse starts nothing.
  # (the claim goes too: a repeated start may try again; nothing of this run's remains but what another start made)
  fail_start() { rm -f "$RT" "$RD/bin/runner.sh" "$RD/job.sh" "$RD/claim/owner"; rmdir "$RD/claim" "$RD/bin" "$RD" 2>/dev/null; echo "RC-FAIL $1"; exit 3; }
  # this call is the claim's owner (`<pid> <start>`): another start takes the claim over only when this call is gone (see above). A start that cannot be read writes no owner (age alone).
  cs0="${CALL_START:-$(pstart $$)}"
  [ -z "$cs0" ] || echo "$$ $cs0" > "$RD/claim/owner" 2>/dev/null
  RT="$RD/bin/runner.sh.$$"
  mkdir -p "$RD/bin"
  { printf %s "$RUNNER_B64" | base64 -D > "$RT"; } 2>/dev/null && [ -s "$RT" ] && bash -n "$RT" 2>/dev/null || fail_start 'cannot write the runner'
  mv -f "$RT" "$RD/bin/runner.sh" || fail_start 'cannot write the runner'
  # the job file appears whole (a temp file, then a rename): a start killed in the middle of the write leaves no torn `job.sh` that the retried start would compare with and the runner read
  { printf %s "$JOB_B64" | base64 -D > "$RD/job.sh.tmp"; } 2>/dev/null && [ -s "$RD/job.sh.tmp" ] && { [ -z "$TEST_DIE_BEFORE_JOB_RENAME" ] || kill -KILL $$; } && mv -f "$RD/job.sh.tmp" "$RD/job.sh" 2>/dev/null || { rm -f "$RD/job.sh.tmp"; fail_start 'cannot write the job'; }
  # nohup + caffeinate -i: survives the SSH session, and the machine does not idle-sleep while the run goes.
  nohup caffeinate -i bash "$RD/bin/runner.sh" "$RD" </dev/null >"$RD/runner.out" 2>&1 &
  started=$!
  # Answer with the pid the runner records (the same one a repeated start answers with); the process just started when it writes none in time.
  if w="$(wait_runner_pid 45)"; then echo "RC-STARTED $w"; else echo "RC-STARTED $started"; fi
  ;;
poll)
  if [ ! -d "$RD" ]; then echo 'RC|missing||0|0||'; exit 0; fi
  date +%s > "$RD/polled"          # somebody still follows this run: the runner stops a run nobody has polled for 5 minutes
  age=-1
  # -1 = no heartbeat file. A clock that stepped back makes the age negative (the poller reads that as "no heartbeat", a live run would look dead): clamped to 0.
  if [ -f "$RD/heartbeat" ]; then age=$(( $(date +%s) - $(stat -f %m "$RD/heartbeat") )); [ "$age" -ge 0 ] || age=0; fi
  state="$(small "$RD/state")"
  ex="$(small "$RD/exit")"          # read before the log: the runner writes `exit` after the last log byte
  infra=
  [ -n "$ex" ] && infra="$(small "$RD/infra" | tr '|' ' ')"
  # only a whole integer is relayed as the exit code: a damaged `exit` file (garbage, cut off) is an infrastructure end, exit 3, with its own reason
  if [ -n "$ex" ] && ! [[ $ex =~ ^-?[0-9]{1,9}$ ]]; then ex=3; infra='runner exit file unreadable'; fi
  peak=
  [ -n "$ex" ] && peak="$(small "$RD/peak" | tr -dc '0-9')"      # the command's peak memory in MB (the runner writes it before `exit`)
  # the usage's final tokens (the runner writes the line before `exit`), joined by `,`: what the command's tree really used (docs/transport/limits-and-usage.md, "Usage")
  usage=
  if [ -n "$ex" ]; then u="$(small "$RD/usage")"; case "$u" in *final=1*) usage="$(printf %s "$u" | tr -cd 'A-Za-z0-9_.= ' | tr -s ' ' ',')" ;; esac; fi
  chunk=''; new=$OFFSET
  if [ -f "$RD/log" ]; then
    tmp="$RD/poll.tmp"
    tail -c +$((OFFSET + 1)) "$RD/log" | head -c 1048576 > "$tmp"
    n=$(wc -c < "$tmp" | tr -d ' ')
    if [ "$n" -gt 0 ]; then chunk="$(base64 < "$tmp" | tr -d '\n')"; new=$((OFFSET + n)); fi
    rm -f "$tmp"
  fi
  echo "RC|$state|$ex|$age|$new|$chunk|$infra|$peak|$usage"
  ;;
stop)
  if [ ! -d "$RD" ]; then echo 'RC-STOPPED no such run'; exit 0; fi
  if [ -f "$RD/exit" ]; then echo 'RC-STOPPED already finished'; exit 0; fi
  pt="$(small "$RD/pid")"; p="${pt%% *}"
  # first, whatever the runner turns out to be: a live runner reads it, and nothing below can undo it. WHY=hand: a person ran `mq remote -Stop`; the
  # run then ends with exit 130, not 3 (not infrastructure: the queue does not retry it). The follower's own limit stop and every internal stop send no WHY.
  HAND=; [ "${WHY:-}" = hand ] && HAND=1
  # written whole (a temp of this call's own, then a rename): a runner reading in between must not see `stop` empty (a hand stop read as a plain one), and two stops never move each other's
  # temp. A plain stop never replaces a standing one (ln fails when `stop` exists: a `hand` stays `hand`); a hand stop replaces.
  stmp="$RD/stop.$$.tmp"
  if [ -n "$HAND" ]; then printf hand > "$stmp" && mv -f "$stmp" "$RD/stop"
  else printf stop > "$stmp" && { ln "$stmp" "$RD/stop" 2>/dev/null || [ -f "$RD/stop" ] || mv -f "$stmp" "$RD/stop"; }; rm -f "$stmp"; fi
  runner_state "$pt" "$RD"; rs=$?
  if [ "$rs" -eq 2 ]; then
    # the runner may live and ps cannot prove it: close nothing, kill nothing, take no lock away
    echo "RC-FAIL cannot read the start time of pid $p (ps): -Stop proves nothing; the run is left alone, \`stop\` is written"; exit 3
  fi
  if [ "$rs" -eq 0 ]; then
    # A live runner (same pid and start, its command line names this run): TERM, its trap ends the command's tree (TERM, KILL after
    # 5 s) and writes exit 3 itself. Only when it does not answer is it killed by pid.
    # The runner's own worst case after TERM: the command's tree 5 s (TERM, then KILL) + the usage lock 2 s + the git sync's tree 5 s + the run's refs 20 s (remove_run_refs, a hook
    # that never ends) + the exit file = 32 s; 40 s covers it with room (the call's own timeout is 60 s).
    kill -TERM "$p" 2>/dev/null
    wend=$(( $(elapsed) + $(time_left 40) ))      # (40 s, or what the caller's timeout leaves; time that passed, not a count of sleeps)
    while [ "$(elapsed)" -lt "$wend" ] && [ ! -f "$RD/exit" ]; do sleep 0.5; done
    if [ ! -f "$RD/exit" ]; then
      # ONE more reading, and only a proof lets the run be closed: 2 (ps did not answer under load) may be a runner that lives, and closing then frees its locks for the next run while it
      # still writes into the same folder. 1 = it ended meanwhile: closed below as a dead runner's run.
      [ -n "$TEST_EXIT_BEFORE_RECHECK" ] && echo "$TEST_EXIT_BEFORE_RECHECK" > "$RD/exit"      # test hook: the runner writes `exit` after the wait ended, before the second reading
      runner_state "$pt" "$RD"; rs2=$?
      if [ "$rs2" -eq 2 ]; then
        echo "RC-FAIL cannot read the start time of pid $p (ps) after the wait: -Stop proves nothing; the run is left alone, \`stop\` is written"; exit 3
      fi
      killed=; notlive=
      if [ "$rs2" -eq 0 ]; then
        cf="$(small "$RD/child")"; c="${cf%% *}"; cs=; [ "$cf" != "$c" ] && cs="${cf#* }"      # `child` is `<pid> <start>`
        [ -n "$c" ] && kill_tree "$c" "$cs" hard
        kill -KILL "$p" 2>/dev/null
        killed=1
        # the pid must be gone (or another process's) before anything is freed: a runner that survived the kill still owns its locks
        gone=; for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do runner_state "$pt" "$RD"; [ $? -eq 1 ] && { gone=1; break; }; sleep 0.25; done
        if [ -z "$gone" ]; then echo "RC-FAIL the runner (pid $p) is still there after the kill: the run is left alone, \`stop\` is written"; exit 3; fi
        sleep 1
      else
        kill_child "$RD"      # it died on its own during the wait: its command, if it still lives, is ended (as for a runner that was gone at the first reading)
      fi
      kill_sync_of "$RD"
      kill_capped_of "$RD"
      remove_run_locks "$pt"
      if [ -n "$killed" ]; then
        echo 'remote: the runner did not answer -Stop; killed by pid' >> "$RD/log"
        close_run 'stopped by hand: -Stop (the runner was killed by pid)' 'stopped by -Stop (the runner was killed by pid)'
      elif [ -f "$RD/exit" ]; then
        :      # the runner ended on its own and wrote its `exit` between the wait and the reading: its code stands, nothing is closed and nothing says it died without one
      else
        echo 'remote: -Stop found no live runner for this run (it died); only its command, if it still lived, was ended' >> "$RD/log"
        close_run 'stopped by hand: -Stop (the runner is gone)' 'the runner is gone (died without writing an exit)'
        notlive=' not a live runner'
      fi
      remove_run_refs_of "$RUN_ID"      # after the exit: a hook that never ends (up to 50 s) holds up nothing the run's end waits for
    fi
    echo "RC-STOPPED $p$notlive"
  else
    # No such runner any more (it died, or its pid now belongs to a stranger): the runner itself is not touched (it is not ours), but its command is, when it still lives
    # (kill_child: the same pid and start `child` names), and the run is closed as infrastructure.
    kill_child "$RD"
    kill_sync_of "$RD"
    kill_capped_of "$RD"
    remove_run_locks "$pt"
    echo 'remote: -Stop found no live runner for this run (it died); only its command, if it still lived, was ended' >> "$RD/log"
    close_run 'stopped by hand: -Stop (the runner is gone)' 'the runner is gone (died without writing an exit)'
    remove_run_refs_of "$RUN_ID"      # after the exit (see above)
    echo "RC-STOPPED $p not a live runner"
  fi
  ;;
prune)
  # Vars: KEEP_B64 (base64 of the controller's worktree paths, one per line, normalised), REPO (the repository's first commit),
  # LEASED (folder names a controller lease holds), BUDGET_GB, APPLY (0/1). One line per worktree folder:
  # CONTROLLER (<computer>/<user>; none sent = no name is judged), KEEP_SEC, CTL_NOW (the controller's clock): as `mq clean` (docs/clean.md), a
  # folder whose marker names another controller is `foreign`; one that names none may be another PC's and goes by age only (`old`: not used
  # for KEEP_SEC), is never `stale` or `lru` and does not count towards the budget.
  # WT|name|MB|last-use unix time|status|deleted. A folder is ours only with a `.<prefix>-owner` marker of this repository AND this clone
  # (CLONE = the controller's common git dir) AND its own folder name (the runner writes all at checkout; a hand copy keeps another name,
  # a second clone another common dir); anything else is `foreign` and never touched nor counted. stale = ours, its controller worktree
  # is gone; lru = over the disk budget, least recently used first; locked (a live runner holds its lock, or leased) is never touched.
  # A delete takes the worktree's lock first (a run that starts after the scan keeps its folder), renames the folder to wt/.trash-*
  # (it fails when anything inside is open: the folder is skipped whole) and deletes the trash; every -Apply clears leftover trash.
  # A per-run folder `<name>@<n>` has its own lock (`lock/<name>@<n>`) and is leased with its worktree `<name>`. `REFS|<n>|deleted` counts the refs that -APPLY deleted: those of dead
  # runs (wip-run/<run id>, wipsub-run/<run id>/<key>: the runner deletes them after its checkout) and of the older layout (wip/<worktree key>, wipsub/<worktree key>/<key>: one per
  # worktree, overwritten by every run), when the commit (made by the controller just before the push) is older than 24 h: a run waits at most 10 minutes (worktree) + its slot limit (600 s, capped at 12 h) + 10 minutes (per-run folder) between push and fetch.
  # `BASES|<n>|deleted` counts the negotiation refs (refs/mq-base/<key of the worktree>[-<key of a submodule>], docs/transport/sync.md) of worktrees that have no folder left, deleted
  # after the folders were (a worktree the pruned run just removed loses its base at once). All deletions of a kind are one `git update-ref --stdin` (delete_refs: old `.lock` files go first, a failed batch falls back to one call per ref, the count is the refs gone).
  # The prune runs unattended beside jobs (the controller starts it after a job): this shell is niced (+10) and, when the system has `taskpolicy`, put in the background class (less CPU and
  # disk I/O); `du`, the deletes and git inherit both.
  renice -n 10 -p $$ > /dev/null 2>&1
  command -v taskpolicy > /dev/null 2>&1 && taskpolicy -b -p $$ > /dev/null 2>&1
  [ -n "$TEST_PRUNE_NICE_FILE" ] && lps -o nice= -p $$ | tr -d ' ' > "$TEST_PRUNE_NICE_FILE"      # test hook
  OLD_REFS=0; OLD_BASES=0
  if [ -f "$ROOT/repo.git/HEAD" ]; then
    REF_CUT=$(( $(date +%s) - 86400 ))
    REF_LIST="$(git --git-dir "$ROOT/repo.git" for-each-ref '--format=%(refname) %(committerdate:unix)' refs/heads/wip-run refs/heads/wipsub-run refs/heads/wip refs/heads/wipsub 2>/dev/null)"
    DELFILE="$(mktemp)"
    while read -r rname rts; do
      [ -n "$rname" ] && [ "${rts:-0}" -le "$REF_CUT" ] 2>/dev/null || continue
      OLD_REFS=$((OLD_REFS + 1))
      echo "delete $rname" >> "$DELFILE"
    done <<EOF
$REF_LIST
EOF
    [ "${APPLY:-0}" = 1 ] && [ -s "$DELFILE" ] && OLD_REFS="$(delete_refs "$DELFILE" refs/heads/wip-run refs/heads/wipsub-run refs/heads/wip refs/heads/wipsub)"
    rm -f "$DELFILE"
  fi
  # The Git LFS store (remote/lfs.sh stamps every object a sync asks for): an object nobody asked for in 14 days goes (a run fetches within a day of
  # its sync, and its folder keeps the file), and so does what a transfer that never finished left a day ago.
  if [ "${APPLY:-0}" = 1 ] && [ -d "$ROOT/repo.git/lfs" ]; then
    find "$ROOT/repo.git/lfs/objects" -type f -mmin +20160 -delete 2>/dev/null
    find "$ROOT/repo.git/lfs/incoming" -mindepth 1 -maxdepth 1 -type d -mmin +1440 -exec rm -rf {} + 2>/dev/null
  fi
  KEEPFILE="$(mktemp)"
  printf %s "$KEEP_B64" | base64 -D | tr 'A-Z' 'a-z' | tr -d '\r' > "$KEEPFILE"
  if [ ! -s "$KEEPFILE" ] || [ -z "$REPO" ]; then rm -f "$KEEPFILE"; echo 'RC-FAIL no worktree list or repository id: nothing is ours to judge'; exit 3; fi
  LOCKED=",$LEASED,"
  for l in "$ROOT"/lock/*; do
    [ -d "$l" ] || continue
    case "$l" in *.stale.*) continue ;; esac
    owner_alive "$(small "$l/pid")" && LOCKED="$LOCKED$(basename "$l"),"
  done
  NOW_S="$(date +%s)"; AGED=; SKEW=$(( NOW_S - ${CTL_NOW:-0} ))
  [ "${KEEP_SEC:-0}" -gt 0 ] && [ "${SKEW#-}" -le 86400 ] && AGED=1      # clocks a day apart: nothing goes by age
  TMP="$(mktemp)"
  for d in "$ROOT"/wt/*; do
    [ -d "$d" ] || continue
    n="$(basename "$d")"
    mb=$(( $(du -sk "$d" 2>/dev/null | awk '{print $1}') / 1024 ))
    t="$(stat -f %m "$d/.git/index" 2>/dev/null || stat -f %m "$d")"
    mrepo=; mpath=; mclone=; mname=; mby=
    mk="$d/.$PFX-owner"
    if [ -f "$mk" ]; then
      mrepo="$(sed -n 's/^repo=//p' "$mk" | tr -d '\r' | head -1)"
      mpath="$(sed -n 's/^path=//p' "$mk" | tr -d '\r' | head -1 | tr 'A-Z' 'a-z')"
      mclone="$(sed -n 's/^clone=//p' "$mk" | tr -d '\r' | head -1 | tr 'A-Z' 'a-z')"
      mname="$(sed -n 's/^name=//p' "$mk" | tr -d '\r' | head -1)"
      mby="$(sed -n 's/^controller=//p' "$mk" | tr -d '\r' | head -1)"
    fi
    theirs=; unnamed=0
    if [ -n "$CONTROLLER" ]; then
      if [ -z "$mby" ]; then unnamed=1; elif ! printf %s "$mby" | grep -qixF -e "$CONTROLLER" -e "${CONTROLLER%%/*}"; then theirs=1; fi
    fi
    if [ -z "$mrepo" ] || [ -z "$mpath" ] || [ "$mrepo" != "$REPO" ] || [ -z "$CLONE" ] || [ "$mclone" != "$(printf %s "$CLONE" | tr 'A-Z' 'a-z')" ] || [ "$mname" != "$n" ] || [ -n "$theirs" ]; then st=foreign
    else
      case "$LOCKED" in
      *",$n,"*|*",${n%@*},"*) st=locked ;;
      *) if [ "$unnamed" = 1 ]; then st=keep; [ -n "$AGED" ] && [ $((NOW_S - t)) -gt "$KEEP_SEC" ] && st=old
         elif grep -qxF -- "$mpath" "$KEEPFILE"; then st=keep; else st=stale; fi ;;
      esac
    fi
    echo "$t|$n|$mb|$st|$unnamed" >> "$TMP"
  done
  total=$(awk -F'|' '$4 != "foreign" && $5 == 0 {s += $3} END {print s + 0}' "$TMP")
  [ "${APPLY:-0}" = 1 ] && rm -rf "$ROOT"/wt/.trash-*
  # test hook: the scan is done, wait for a file before the first delete (a run may start meanwhile)
  if [ -n "$TEST_PRUNE_WAIT_FILE" ]; then : > "$TEST_PRUNE_WAIT_FILE.waiting"; w=0; while [ ! -f "$TEST_PRUNE_WAIT_FILE" ] && [ "$w" -lt 600 ]; do sleep 0.1; w=$((w + 1)); done; fi
  PME_START="$(pstart $$)"; PME="$$ $PME_START"
  sort -n "$TMP" | while IFS='|' read -r t n mb st unnamed; do
    if [ "$st" = keep ] && [ "$unnamed" = 0 ] && [ "${BUDGET_GB:-0}" -gt 0 ] && [ "$total" -gt $((BUDGET_GB * 1024)) ]; then st=lru; total=$((total - mb)); fi
    del=0
    if [ "${APPLY:-0}" = 1 ] && { [ "$st" = stale ] || [ "$st" = lru ] || [ "$st" = old ]; }; then
      delete_worktree "$n"; rc=$?
      if [ "$rc" -eq 0 ]; then del=1; elif [ "$rc" -eq 3 ]; then st=locked; fi
    fi
    echo "WT|$n|$mb|$t|$st|$del"
  done
  rm -f "$TMP" "$KEEPFILE"
  if [ -f "$ROOT/repo.git/HEAD" ]; then
    # the keys of the worktrees that still have a folder (a per-run folder `<key>@<n>` counts for `<key>`)
    HAVE_KEYS=" "
    # (and of the leased and locked names: a leased run whose folder is not made yet keeps its base)
    for n in $(printf %s "$LOCKED" | tr ',' ' '); do HAVE_KEYS="$HAVE_KEYS$(sub_key "$n") $(sub_key "${n%@*}") "; done
    for d in "$ROOT"/wt/*; do
      [ -d "$d" ] || continue
      n="$(basename "$d")"
      HAVE_KEYS="$HAVE_KEYS$(sub_key "$n") $(sub_key "${n%@*}") "
    done
    DELFILE="$(mktemp)"
    while read -r bname; do
      [ -n "$bname" ] || continue
      bk="${bname#refs/mq-base/}"; bk="${bk:0:16}"
      case "$HAVE_KEYS" in *" $bk "*) continue ;; esac
      OLD_BASES=$((OLD_BASES + 1)); echo "delete $bname" >> "$DELFILE"
    done <<EOF
$(git --git-dir "$ROOT/repo.git" for-each-ref '--format=%(refname)' refs/mq-base 2>/dev/null)
EOF
    [ "${APPLY:-0}" = 1 ] && [ -s "$DELFILE" ] && OLD_BASES="$(delete_refs "$DELFILE")"
    rm -f "$DELFILE"
  fi
  echo "BASES|$OLD_BASES|$([ "${APPLY:-0}" = 1 ] && echo deleted || echo stale)"
  echo "REFS|$OLD_REFS|$([ "${APPLY:-0}" = 1 ] && echo deleted || echo stale)"
  # -APPLY: `git gc --auto` in repo.git (the pushes of every run leave loose objects; gc packs them only past git's own threshold). Bounded to 300 s or what the caller's timeout leaves,
  # no detach (a background gc would outlive the call). A failure is a line (`GC|failed|why`), never an error: the folders and refs above are already done.
  # Beside running jobs: git packs with 2 threads, not one per core (this shell is niced already). A gc that was ended leaves temporary packs (the old ones, over an hour, go first: git removes them after
  # 2 weeks; a push in flight writes its own), and a gc rewrites the packs: it is skipped when the disk has less free than the objects' size + a 1 GB margin, or when the free space cannot be read.
  if [ "${APPLY:-0}" = 1 ] && [ -f "$ROOT/repo.git/HEAD" ]; then
    find "$ROOT/repo.git/objects/pack" -maxdepth 1 -type f \( -name 'tmp_pack_*' -o -name 'tmp_idx_*' -o -name '.tmp-*-pack*' \) -mmin +60 -delete 2>/dev/null
    find "$ROOT/repo.git/objects" -maxdepth 1 -type f -name 'tmp_obj_*' -mmin +60 -delete 2>/dev/null
    # (what a gc that was killed left: its lock files, the same one-hour rule; a stale `gc.pid` lock or commit-graph lock makes every later `gc --auto` fail with 128)
    find "$ROOT/repo.git" -maxdepth 1 -type f -name 'gc.pid.lock' -mmin +60 -delete 2>/dev/null
    find "$ROOT/repo.git/objects/info" -maxdepth 1 -type f -name 'commit-graph.lock' -mmin +60 -delete 2>/dev/null
    find "$ROOT/repo.git/objects/info/commit-graphs" -maxdepth 1 -type f -name '*.lock' -mmin +60 -delete 2>/dev/null
    find "$ROOT/repo.git/objects/pack" -maxdepth 1 -type f -name 'multi-pack-index.lock' -mmin +60 -delete 2>/dev/null
    GC_SECS="$(time_left 300)"
    GC_FREE_MB="${TEST_GC_FREE_MB:-$(df -k "$ROOT" 2>/dev/null | awk 'NR==2 {print int($4 / 1024)}')}"
    [ "$GC_FREE_MB" != none ] || GC_FREE_MB=      # test hook: free space that cannot be read
    GC_OBJ_MB=0
    if [ "$GC_SECS" -gt 0 ] && [ -n "$GC_FREE_MB" ]; then
      GC_OBJ_KB="$(du -sk "$ROOT/repo.git/objects" 2>/dev/null | awk '{print $1}')"; GC_OBJ_MB=$(( ${GC_OBJ_KB:-0} / 1024 ))
      [ -z "$TEST_GC_WALK_SLEEP" ] || sleep "$TEST_GC_WALK_SLEEP"      # test hook: a slow walk
      GC_SECS="$(time_left 300)"      # after the walk: its time is not the gc's
    fi
    if [ "$GC_SECS" -le 0 ]; then echo 'GC|skipped|no time left in this call'
    elif [ -z "$GC_FREE_MB" ]; then echo 'GC|skipped|free space unreadable'      # a gc rewrites the packs: not without knowing the room it has
    elif [ "$GC_FREE_MB" -lt $(( GC_OBJ_MB + 1024 )) ]; then echo "GC|skipped|low disk ($GC_FREE_MB MB free, less than the objects' $GC_OBJ_MB MB plus a 1024 MB margin)"
    else
      run_bounded "$GC_SECS" /dev/null git --git-dir "$ROOT/repo.git" -c gc.autoDetach=false -c pack.threads=2 gc --auto --quiet; GC_RC=$?
      if [ "$GC_RC" -eq 0 ]; then echo 'GC|ok'; elif [ "$GC_RC" -eq 124 ]; then echo "GC|failed|ended after $GC_SECS s"; else echo "GC|failed|exit $GC_RC"; fi
    fi
  fi
  echo "RC-OK pruned"
  ;;
probe)
  stop_stale_agent_calls
  echo "host=$(hostname -s)"
  # The toolchain and cross-tool lines only when the controller asks (a project with no `Toolchain` compares nothing).
  [ -n "$CHANNEL" ] && echo "rustc=$(rustc "+$CHANNEL" -Vv 2>/dev/null | sed -n 's/^commit-hash: *//p')"
  [ -n "$PROBE_XWIN" ] && echo "xwin=$(cargo xwin --version 2>/dev/null | head -1 | awk '{print $NF}')"
  echo "free_gb=$(df -k "$ROOT" 2>/dev/null | awk 'NR==2 {print int($4 / 1048576)}')"
  # Free + inactive + speculative pages (macOS gives inactive memory back on demand): a machine can be idle in CPU and still out of memory.
  # vm_stat lists `Pages speculative` apart: its `Pages free` does not hold them (readahead pages, free to reuse), so they are added.
  # `memory_pressure` counts all of the file cache (active file pages too) and everything but wired and compressed pages as free: it is too
  # generous to admit jobs by, so free + inactive + speculative is the conservative figure.
  echo "mem_free_gb=$(vm_stat 2>/dev/null | awk '/page size of/ {ps = $8} /^Pages free/ {f = $3} /^Pages inactive/ {i = $3} /^Pages speculative/ {s = $3} END {if (ps > 0) printf "%.1f", (f + i + s) * ps / 1073741824}')"
  # Capacity: the physical memory and the logical CPUs (the scheduler's room when the machine's file has no MemGb / Threads).
  echo "mem_total_gb=$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.1f", $1 / 1073741824}')"
  echo "cpus=$(sysctl -n hw.logicalcpu 2>/dev/null)"
  if pmset -g batt 2>/dev/null | head -1 | grep -q 'AC Power'; then echo ac=yes; else echo ac=no; fi
  echo "busy=$(busy_text)"
  # Our own runs that are alive (a run folder without `exit` whose runner lives): the scheduler counts them as held slots.
  runners=0
  for r in "$ROOT"/run/*; do
    if [ -d "$r" ] && [ ! -f "$r/exit" ]; then
      runner_state "$(small "$r/pid")" "$r"
      if [ $? -ne 1 ]; then   # unreadable counts as alive
        runners=$((runners + 1))
        # what that run's tree uses now (its `usage` file, docs/transport/limits-and-usage.md "Usage"): one `run=` line per live run that has one
        small "$r/usage" | tr ' ' '\n' | awk -F= -v id="$(basename "$r")" '
          $1 ~ /^(mem_mb|mem_max60_mb|peak_mb|cores30|run_sec)$/ && $2 ~ /^[0-9]+(\.[0-9]+)?$/ { v[$1] = $2 }
          END { if ("mem_mb" in v) { s = "run=" id; n = split("mem_mb mem_max60_mb peak_mb cores30 run_sec", k, " "); for (i = 1; i <= n; i++) if (k[i] in v) s = s " " k[i] "=" v[k[i]]; print s } }'
      fi
    fi
  done
  echo "runners=$runners"
  # the memory pressure level of macOS (1 normal, 2 warn, 4 critical): a machine can be idle in CPU and short of memory, whatever its free pages say
  echo "mem_pressure=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)"
  # heavy=<name>: a heavy job runs here (a process whose command line matches the machine's `Heavy.Match` and not `Heavy.Ignore`): a busy machine.
  # A process that matches `Ignore` (a long-lived server, say) is not a job: its memory shows in mem_free_gb, so it never makes the machine "not free".
  # The patterns are read from the environment, not the command line, so no process of this probe matches itself. The value is HEAVY_NAME (default `yes`):
  # any non-empty value means heavy. No `Match` configured: always `heavy=`.
  heavy=
  if [ -n "$HEAVY_MATCH" ] && ps -axo command= 2>/dev/null | HM="$HEAVY_MATCH" HI="$HEAVY_IGNORE" awk '
      BEGIN { m = tolower(ENVIRON["HM"]); i = tolower(ENVIRON["HI"]) }
      { l = tolower($0); if (l ~ m && (i == "" || l !~ i)) { found = 1; exit } }
      END { exit (found ? 0 : 1) }'; then
    heavy="${HEAVY_NAME:-yes}"
  fi
  echo "heavy=$heavy"
  if [ -n "$heavy" ]; then
    # What that job really uses: the heap (GB) and the thread count of the state files that match `Heavy.StateGlob` (`heap=`, `cpu=` and `status=running` lines;
    # a file without `status=running` is a finished or failed run and is ignored). Several running: the largest of each. A glob that is not absolute is read
    # from $ROOT; several globs may be separated by spaces (a path with a space does not work). Nothing readable: no line, the scheduler reserves the
    # machine's configured `Heavy.MemGb` and `Heavy.Threads` instead.
    hh=0; hc=0
    sg="$HEAVY_STATE_GLOB"
    case "$sg" in ''|/*) ;; *) sg="$ROOT/$sg" ;; esac
    for sf in $sg; do
      [ -f "$sf" ] || continue
      grep -q '^status=running$' "$sf" 2>/dev/null || continue
      h="$(sed -n 's/^heap=//p' "$sf" 2>/dev/null | tail -1)"; c="$(sed -n 's/^cpu=//p' "$sf" 2>/dev/null | tail -1)"
      case "$h" in ''|*[!0-9]*) h=0 ;; esac
      case "$c" in ''|*[!0-9]*) c=0 ;; esac
      [ "$h" -gt "$hh" ] && hh="$h"
      [ "$c" -gt "$hc" ] && hc="$c"
    done
    [ "$hh" -gt 0 ] && echo "heavy_heap=$hh"
    [ "$hc" -gt 0 ] && echo "heavy_cpu=$hc"
  fi
  idle=$(top -l 2 -s 2 -n 0 | grep '^CPU usage' | tail -1 | sed -E 's/.* ([0-9.]+)% idle.*/\1/')
  echo "cpu_pct=$(awk -v i="$idle" 'BEGIN { printf "%d", 100 - i + 0.5 }')"
  ;;
*)
  echo "RC-FAIL unknown action $ACTION"; exit 3
  ;;
esac
