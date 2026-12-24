#!/bin/bash
# runner.sh started by agent.sh (macOS): the runner copy of a run, a repeated start, prepare and prune, the hang rule, the time limit, a stop by hand.
# Run: bash test/remote-mac-runs.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-world.sh"

# ---- 6. every run keeps its own runner copy (<run>/bin/runner.sh): a runner waiting in it finishes its own text, whoever rewrites bin/runner.sh ----
# Run A waits for a flag file inside its command. Run B starts with another runner text: the same up to the `wait` line, a different tail (`finish 42`).
# Written in place (the same inode), bash would read A's next commands from B's text at the old offset: A would end with 42 and B's log line. A checkout
# without this code rewrites the shared bin/runner.sh in place on every start; the test does that to the file while A waits.
WAITLINE="$(grep -n '^wait "\$CHILD"$' "$REMOTE_DIR/runner.sh" | head -1 | cut -d: -f1)"
{ head -n "$WAITLINE" "$REMOTE_DIR/runner.sh"; printf 'log "SECOND-RUNNER-TAIL"\nfinish 42\n'; } > "$W/runner-b.sh"
RA=20261213-130000-aaaa; RB=20261213-130001-bbbb
write_job "$RA" a "bash -c 'i=0; while [ ! -f \"\$1\" ] && [ \$i -lt 300 ]; do sleep 0.2; i=\$((i + 1)); done' x '$W/flagA'"
write_job "$RB" b "true"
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
# Q11t 2: a push never runs its own `gc --auto` (the prune's bounded gc is the one): prepare sets receive.autogc = false, on a repo.git it made and on one that was there, and twice is the same
PG="$ROOT_TMP/q11t-autogc"; mkdir -p "$PG"
env ACTION=prepare ROOT="$PG/new" bash "$REMOTE_DIR/agent.sh" > "$PG/prepare1.out" 2>&1; env ACTION=prepare ROOT="$PG/new" bash "$REMOTE_DIR/agent.sh" > "$PG/prepare2.out" 2>&1
check "prepare (Q11t 2): receive.autogc is false in the repo.git it created (and after a second prepare), and in the one that was there" bash -c "[ \"\$(git --git-dir '$PG/new/repo.git' config --get receive.autogc)\" = false ] && [ \"\$(git --git-dir '$W/root/repo.git' config --get receive.autogc)\" = false ] && [ \"\$(git --git-dir '$PG/new/repo.git' config --get-all receive.autogc | wc -l | tr -d ' ')\" = 1 ]"

# Q12t 4: a second prepare does not rewrite repo.git/config (a rewrite makes a new file: its inode changes) when receive.autogc is false already; a changed value is set to false again
CFG="$W/root/repo.git/config"; CFG_A="$(stat -f '%i %m' "$CFG")"
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare-q12.out" 2>&1
CFG_B="$(stat -f '%i %m' "$CFG")"
git --git-dir "$W/root/repo.git" config receive.autogc true
env ACTION=prepare ROOT="$W/root" bash "$REMOTE_DIR/agent.sh" > "$W/prepare-q12.out" 2>&1
check "prepare (Q12t 4): a second prepare leaves repo.git/config as it is ($CFG_A / $CFG_B), a changed receive.autogc is set to false again" bash -c "[ '$CFG_A' = '$CFG_B' ] && [ \"\$(git --git-dir '$W/root/repo.git' config --get receive.autogc)\" = false ]"
# Q12t 3: `stop` is written whole (temp, then rename): a hand stop over a `stop` that stands is never seen empty by a reader looping on the file meanwhile (bounded: 3 stops, 20000 reads each at most)
Q12E=0; Q12R=0
for n in 1 2 3; do
  Q12=20261216-100001-ccc$n; Q12D="$W/root/run/$Q12"; mkdir -p "$Q12D"
  sh -c 'echo $$' > "$Q12D/pid"; printf stop > "$Q12D/stop"      # a pid that is gone (no start recorded: not a live runner)
  env ACTION=stop ROOT="$W/root" RUN_ID="$Q12" WHY=hand bash "$REMOTE_DIR/agent.sh" > "$W/stop-$Q12.out" 2>&1 &
  Q12P=$!; track "$Q12P"; i=0
  while kill -0 "$Q12P" 2>/dev/null && [ $i -lt 20000 ]; do
    if [ -f "$Q12D/stop" ]; then Q12R=$((Q12R + 1)); [ -s "$Q12D/stop" ] || Q12E=$((Q12E + 1)); fi
    i=$((i + 1))
  done
  wait "$Q12P" 2>/dev/null
done
check "stop file (Q12t 3): $Q12R reads of it while 3 hand stops rewrote it, none empty ($Q12E), it says hand, the stop closed the run (exit 130), no stop.tmp is left" bash -c "[ $Q12R -gt 0 ] && [ $Q12E -eq 0 ] && [ \"\$(cat '$Q12D/stop')\" = hand ] && [ \"\$(cat '$Q12D/exit')\" = 130 ] && [ ! -e '$Q12D/stop.tmp' ] && grep -q '^RC-STOPPED .* not a live runner' '$W/stop-$Q12.out'"

# ---- 9b. prune judges a folder by the marker of its prefix: a folder of this clone whose controller worktree is gone is `stale`, any other marker is `foreign` ----
mkdir -p "$W/root/wt/pn"
printf 'repo=R1\npath=/p/one\nclone=/c\nname=pn\n' > "$W/root/wt/pn/.zz-owner"
prune_line() { # $1 prefix ('' = none sent: the default `mq`); the WT line of the folder `pn`
  env ACTION=prune ROOT="$W/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 ${1:+MQ_PREFIX=$1} bash "$REMOTE_DIR/agent.sh" 2>&1 | grep '^WT|pn|' | awk -F'|' '{print $5 "|" $6}'
}
check "prune: with its prefix (zz) the marker is ours: stale, nothing deleted (APPLY=0)" [ "$(prune_line zz)" = 'stale|0' ]
check "prune: with the default prefix (mq) a .zz-owner marker is no marker: foreign" [ "$(prune_line)" = 'foreign|0' ]
check "prune: the folder is still there (APPLY=0)" [ -d "$W/root/wt/pn" ]

# ---- 9c. prune and other controllers (as `mq clean`): another controller's folder is never touched by either rule, nor counted; an unnamed one goes by age only ----
PC="$ROOT_TMP/prune-ctl"; mkdir -p "$PC/stub" "$PC/root/lock"      # (a delete takes its lock there)
printf '#!/bin/sh\ncase "$2" in *-big) echo "2000000 $2" ;; *) exec /usr/bin/du "$@" ;; esac\n' > "$PC/stub/du"; chmod +x "$PC/stub/du"      # (a `-big` folder is 2 GB to the prune)
marked() { mkdir -p "$PC/root/wt/$1"; printf 'repo=R1\npath=%s\nclone=/c\nname=%s\ncontroller=%s\n' "$2" "$1" "$3" > "$PC/root/wt/$1/.mq-owner"; }      # name, worktree, controller
marked theirs /p/gone OTHER-PC; marked unnamed /p/gone ''; marked mine /p/gone Me-PC/me; marked mine-short /p/gone ME-pc; marked unnamed-old /p/other ''; marked theirs-big /p/other OTHER-PC; marked mine-kept /p/other me-pc/ME
touch -t "$(date -v-8d +%Y%m%d%H%M)" "$PC/root/wt/unnamed-old"
ctl_prune() { env ACTION=prune ROOT="$PC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" BUDGET_GB=1 CONTROLLER="$2" KEEP_SEC=604800 CTL_NOW="${3:-$(date +%s)}" JOB_TEST_PATH_FRONT="$PC/stub" bash "$REMOTE_DIR/agent.sh" 2>&1; }
ctl_prune 0 '' > "$PC/p0.out"
check "prune, no controller name sent (an older controller): no name is judged (theirs is stale)" has "$PC/p0.out" '^WT\|theirs\|.*\|stale\|0$'
ctl_prune 0 me-pc/me "$(( $(date +%s) - 172800 ))" > "$PC/p2.out"
check "prune: with the two clocks days apart an unnamed folder does not go by age" has "$PC/p2.out" '^WT\|unnamed-old\|.*\|keep\|0$'
ctl_prune 1 me-pc/me > "$PC/p1.out"
check "prune: another controller's folders survive the 'worktree gone' rule and the budget rule, and are not counted (mine-kept stays)" bash -c "grep -qE '^WT\|theirs\|.*\|foreign\|0\$' '$PC/p1.out' && grep -qE '^WT\|theirs-big\|.*\|foreign\|0\$' '$PC/p1.out' && grep -qE '^WT\|mine-kept\|.*\|keep\|0\$' '$PC/p1.out' && [ -d '$PC/root/wt/theirs' ] && [ -d '$PC/root/wt/theirs-big' ]"
check "prune: an unnamed folder is not stale though its worktree is gone; one not used for KEEP_SEC goes; mine (other case, computer name alone too) go" bash -c "grep -qE '^WT\|unnamed\|.*\|keep\|0\$' '$PC/p1.out' && [ -d '$PC/root/wt/unnamed' ] && grep -qE '^WT\|unnamed-old\|.*\|old\|1\$' '$PC/p1.out' && [ ! -e '$PC/root/wt/unnamed-old' ] && [ ! -e '$PC/root/wt/mine' ] && [ ! -e '$PC/root/wt/mine-short' ]"

# ---- 10. the hang rule (CPU of the command's process group), the runner's own time limit and a stop by hand: exit 124 / 130, not infrastructure ----
# Each run starts the way the controller starts it (agent start), with the job file's JOB_IDLE_SECONDS / JOB_IDLE_CPU / JOB_LIMIT shortened to seconds. The idle command
# prints a line a second and runs `sleep`: no CPU, but output (so output must not count as progress). Its processes are looked for by a word in their command line.
RH=20261213-160000-aaa1; RDH="$W/root/run/$RH"
start_with "$RH" h1 "bash -c 'while :; do echo beat; sleep 1; done # hungmark-aaa1-$TAG'" "$(printf 'JOB_IDLE_SECONDS=6\nJOB_IDLE_CPU=1')"
wait_for "$RDH/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDH/child")"
wait_for "$RDH/exit" '^[0-9]+$' 300
check "hung: the run ends with exit 124 (not 3, not the command's)" has "$RDH/exit" '^124$'
check "hung: the reason is in infra: 'hung: no CPU for N s (tree: ...)' with a process of the group named" has "$RDH/infra" '^hung: no CPU for [0-9]+ s \(tree: .+ [0-9]+ [0-9.]+ s'
check "hung: a hung file, and no stop was involved" [ -f "$RDH/hung" -a ! -f "$RDH/stop" ]
check "hung: its output kept coming (the log has beats): output is not progress" has "$RDH/log" '^beat$'
check "hung: the log says why" has "$RDH/log" '^remote: stopped: hung: no CPU for '
hung_gone() { unmarked hungmark-aaa1-$TAG && [ ! -d "$W/root/lock/h1" ]; }
check "hung: the whole process group was ended (nothing with the command's word is left) and the lock is freed" hung_gone
PL="$(env ACTION=poll ROOT="$W/root" RUN_ID="$RH" OFFSET=0 bash "$REMOTE_DIR/agent.sh" | grep '^RC|' | tail -1 | awk -F'|' '{print $3 "|" $7}')"
check "hung: the poll line carries exit 124 and the reason (what the follower reads)" bash -c "case '$PL' in '124|hung: no CPU for '*) exit 0 ;; *) exit 1 ;; esac"

RL=20261213-160001-aaa2; RDL="$W/root/run/$RL"
start_with "$RL" l1 "bash -c 'while :; do echo x; sleep 1; done # limitmark-aaa2-$TAG'" "$(printf 'JOB_LIMIT=5\nJOB_IDLE_SECONDS=0')"
wait_for "$RDL/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDL/child")"
wait_for "$RDL/exit" '^[0-9]+$' 300
check "limit: the runner ends the command itself at JOB_LIMIT: exit 124" [ "$(val "$RDL/exit")" = 124 ]
check "limit: the reason is 'time limit 5 s', a limit file, no stop file" [ "$(val "$RDL/infra")" = 'time limit 5 s' -a -f "$RDL/limit" -a ! -f "$RDL/stop" ]
check "limit: its process group is gone" unmarked limitmark-aaa2-$TAG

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
start_with "$RS" s1 "bash -c 'sleep 120 # handmark-aaa4-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS" WHY=hand bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS.out" 2>&1
wait_for "$RDS/exit" '^[0-9]+$' 100
check "stop by hand: exit 130" [ "$(val "$RDS/exit")" = 130 ]
check "stop by hand: the reason 'stopped by hand: -Stop' and the stop file says hand" [ "$(val "$RDS/infra")" = 'stopped by hand: -Stop' -a "$(val "$RDS/stop")" = hand ]
check "stop by hand: its process group is gone" unmarked handmark-aaa4-$TAG
RS2=20261213-160004-aaa5; RDS2="$W/root/run/$RS2"
start_with "$RS2" s2 "bash -c 'sleep 120 # plainmark-aaa5-$TAG'" "JOB_IDLE_SECONDS=0"
wait_for "$RDS2/child" '^[0-9]+( |$)' 150
track "$(cpid "$RDS2/child")"
env ACTION=stop ROOT="$W/root" RUN_ID="$RS2" bash "$REMOTE_DIR/agent.sh" > "$W/stop-$RS2.out" 2>&1
wait_for "$RDS2/exit" '^[0-9]+$' 100
check "stop (any other kind): exit 3 and 'stopped by -Stop' as before (the follower's own limit stop, an internal stop)" [ "$(val "$RDS2/exit")" = 3 -a "$(val "$RDS2/infra")" = 'stopped by -Stop' ]


mac_finish
