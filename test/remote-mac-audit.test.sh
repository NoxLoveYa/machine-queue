#!/bin/bash
# The macOS runner's audit: the job's Env, the blind watchdog, the sync fork, stop times, an empty start.
# Run: bash test/remote-mac-audit.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-world.sh"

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
R13H=20261215-100007-bbb8; RD13H="$W/root/run/$R13H"
# (the runner's `brew shellenv` puts Homebrew's git first in PATH, where there is one, e.g. a hosted CI runner: JOB_TEST_PATH_FRONT puts the stub folder before it)
start_with "$R13H" gt1 "bash -c 'sleep 60 # neverrun-gt1'" "$(printf 'JOB_IDLE_SECONDS=0\nJOB_TEST_PATH_FRONT=%q' "$W/stubgit")"
wait_for "$W/stubgit.pid" '^[0-9]+$' 150; wait_for "$RD13H/sync" '^[0-9]+ [A-Z][a-z][a-z] ' 150
GSTUB="$(cat "$W/stubgit.pid" 2>/dev/null)"; track "$GSTUB" "$(cut -d' ' -f1 "$RD13H/pid")" "$(cpid "$RD13H/sync")"
kill -9 "$(cut -d' ' -f1 "$RD13H/pid")"
wait_for "$RD13H/log" 'the runner died' 100
env ACTION=stop ROOT="$W/root" RUN_ID="$R13H" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$R13H.out" 2>&1
check "sync file (L2): when the stop answers, the git that ignores TERM is gone (the lock is freed only after it)" gone_pid "$GSTUB"
check "sync file (L2): the run is closed (exit 3), no sync file, the worktree lock is freed" bash -c "[ \"\$(cat '$RD13H/exit')\" = 3 ] && [ ! -e '$RD13H/sync' ] && [ ! -d '$W/root/lock/gt1' ]"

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
wait_file "$RD13I/tickdone" 300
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


mac_finish
