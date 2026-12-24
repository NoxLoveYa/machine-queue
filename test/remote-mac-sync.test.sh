#!/bin/bash
# Submodules, refs of a run and per-run folders (runner.sh and agent.sh on macOS), and their audit.
# Run: bash test/remote-mac-sync.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"

DEADPID=61000; while kill -0 "$DEADPID" 2>/dev/null; do DEADPID=$((DEADPID + 1)); done

# ---- 7. submodules: the runner builds each one from repo.git (refs wipsub-run/<run id>/<key of its path>), nested ones too, never from the URL ----
# The repositories are made by hand the way the controller's sync leaves them: the parent's commit has the gitlinks, the submodule's commit has the nested
# gitlink, each commit is pushed to the bare repo under its own ref. .gitmodules names a URL nothing can reach: a runner that used it would fail.
M="$ROOT_TMP/subs"; mkdir -p "$M/root/run/20261214-100000-aaaa" "$M/root/run/20261214-100001-bbbb" "$M/root/run/20261214-100002-cccc"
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
# a run's submodule refs are its own (wipsub-run/<run id>/<key>, deleted by its runner after the checkout): pushed for each run just before it, $2 = the submodule's commit
push_subs() { git -C "$M/inner" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wipsub-run/$1/$(sub_key_of libs/sub/inner)" && git -C "$M/sub" push -q -f "$M/root/repo.git" "$2:refs/heads/wipsub-run/$1/$(sub_key_of libs/sub)"; }
git -C "$M/par" push -q "$M/root/repo.git" HEAD:refs/heads/wip/t
sub_job() {     # $1 run id, $2 the command words
  cat > "$M/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$M/root'
JOB_WORKTREE='t'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$M/par" rev-parse HEAD)'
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
push_subs 20261214-100000-aaaa "$SUB_SHA"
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
push_subs 20261214-100001-bbbb "$SUB2_SHA"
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
push_subs 20261214-100002-cccc "$SUB2_SHA"      # (the ref holds the commit before sub3: the gitlink names one that was never pushed)
RM3="$M/root/run/20261214-100002-cccc"
sub_job 20261214-100002-cccc "true"
bash "$REMOTE_DIR/runner.sh" "$RM3" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$RM3/exit" '^[0-9]+$' 300
check "submodules: a gitlink whose commit was never pushed is not synced and the run goes on (the command runs)" bash -c "grep -q '^0\$' '$RM3/exit' && grep -q 'submodule libs/sub not synced' '$RM3/log'"

# ---- 8. every run has refs of its own and tests the commit it was given; a per-run class has a folder per run (docs/transport/sync.md "Sync", docs/scheduler.md "Checkout") ----
# The refs are pushed by hand, as the controller does (wip-run/<run id>), the job files are written by hand. The runner's test hook JOB_TEST_HOLD_SYNC keeps a run pushed and started
# but not fetched until <run>/sync-go exists. Every wait is for a file, a state or a process, never a time.
Q="$ROOT_TMP/perrun"; mkdir -p "$Q/root/run" "$Q/src"
git init -q "$Q/src" && git init -q --bare "$Q/root/repo.git"
echo ONE > "$Q/src/tree.txt" && g -C "$Q/src" add -A && g -C "$Q/src" commit -q -m one; SHA_A="$(git -C "$Q/src" rev-parse HEAD)"
echo TWO > "$Q/src/tree.txt" && g -C "$Q/src" commit -q -am two; SHA_B="$(git -C "$Q/src" rev-parse HEAD)"
cat > "$Q/cmd.sh" <<'EOS'
#!/bin/bash
# $1 = a mark file (made when the command starts: its tree and commit), $2 = a go file to wait for (at most 60 s)
echo "$(cat tree.txt) $(git rev-parse HEAD)" > "$1"
i=0; while [ ! -f "$2" ] && [ $i -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
echo "TREE=$(cat tree.txt)"; echo "HEAD=$(git rev-parse HEAD)"; echo "DIR=$PWD"
EOS
: > "$Q/go-open"
q_push() { git -C "$Q/src" push -q -f "$Q/root/repo.git" "$2:refs/heads/wip-run/$1"; }      # run id, commit
q_job() {     # run id, commit, checkout mode, the mark file, the go file, extra job lines
  mkdir -p "$Q/root/run/$1"
  cat > "$Q/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$Q/root'
JOB_WORKTREE='t'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='$3'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
$6
JOB_CMD=(bash '$Q/cmd.sh' '$4' '$5')
EOS
}
q_start() { bash "$REMOTE_DIR/runner.sh" "$Q/root/run/$1" </dev/null >/dev/null 2>&1 & track "$!"; }
q_run() { echo "$Q/root/run/$1"; }
run_refs_left() { git --git-dir "$Q/root/repo.git" for-each-ref refs/heads/wip-run refs/heads/wipsub-run; }
# the race: a second run of the worktree is pushed while the first is pushed but not fetched; the first still tests its own commit
J1=20261214-110001-aa01; J2=20261214-110002-aa02; D1="$(q_run $J1)"; D2="$(q_run $J2)"
q_push $J1 "$SHA_A"; q_job $J1 "$SHA_A" shared "$Q/mark1" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $J1
wait_for "$D1/state" '^syncing$' 300
q_push $J2 "$SHA_B"; q_job $J2 "$SHA_B" shared "$Q/mark2" "$Q/go-open"; q_start $J2
check "refs: the second run waits for the worktree's folder while the first is held before its fetch" wait_for "$D2/state" '^waiting-worktree$' 300
touch "$D1/sync-go"
wait_for "$D1/exit" '^[0-9]+$' 300; wait_for "$D2/exit" '^[0-9]+$' 300
check "refs: the first run tests ITS commit and tree (TREE=ONE, HEAD=A), exit 0" bash -c "grep -qx 'TREE=ONE' '$D1/log' && grep -qx 'HEAD=$SHA_A' '$D1/log' && grep -qx 0 '$D1/exit'"
check "refs: the second run tests its own (TREE=TWO, HEAD=B), exit 0" bash -c "grep -qx 'TREE=TWO' '$D2/log' && grep -qx 'HEAD=$SHA_B' '$D2/log' && grep -qx 0 '$D2/exit'"
check "refs: both runners deleted the refs of their runs" [ -z "$(run_refs_left)" ]
check "refs: the folder keeps no tracking ref of a run" [ -z "$(git -C "$Q/root/wt/t" for-each-ref refs/remotes)" ]
# a ref overwritten before the fetch: infrastructure with the reason, the command never starts, the ref is deleted all the same
J3=20261214-110003-aa03; D3="$(q_run $J3)"
q_push $J3 "$SHA_A"; q_job $J3 "$SHA_A" shared "$Q/mark3" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $J3
wait_for "$D3/state" '^syncing$' 300
q_push $J3 "$SHA_B"; touch "$D3/sync-go"
wait_for "$D3/exit" '^[0-9]+$' 300
check "sha: the ref holds another commit at the fetch: exit 3, infrastructure, 'not at the commit this run was given', the command never ran" bash -c "grep -qx 3 '$D3/exit' && grep -q 'not at the commit this run was given' '$D3/infra' && grep -q \"checkout is at '$SHA_B'\" '$D3/infra' && [ ! -e '$Q/mark3' ]"
check "sha: and the run's ref is gone" [ -z "$(run_refs_left)" ]
# a job file with no commit: the same refusal (a runner never runs what it cannot check)
J3B=20261214-110013-aa03; D3B="$(q_run $J3B)"
q_push $J3B "$SHA_A"; q_job $J3B "" shared "$Q/mark3b" "$Q/go-open"; q_start $J3B
wait_for "$D3B/exit" '^[0-9]+$' 300
check "sha: a job file with no commit ends as infrastructure and runs nothing" bash -c "grep -qx 3 '$D3B/exit' && grep -q 'not at the commit this run was given' '$D3B/infra' && [ ! -e '$Q/mark3b' ]"
# per-run: two runs of one worktree side by side
J4=20261214-110004-aa04; J5=20261214-110005-aa05; D4="$(q_run $J4)"; D5="$(q_run $J5)"
q_push $J4 "$SHA_A"; q_push $J5 "$SHA_B"
q_job $J4 "$SHA_A" per-run "$Q/mark4" "$Q/go-pr"; q_job $J5 "$SHA_B" per-run "$Q/mark5" "$Q/go-pr"
q_start $J4; wait_for "$Q/mark4" '.' 300
q_start $J5; wait_for "$Q/mark5" '.' 300
check "per-run: both runs of the same worktree are in their command at once, in folders t@1 and t@2, each holding its folder's lock, none the worktree's" bash -c "grep -qx running '$D4/state' && grep -qx running '$D5/state' && [ -d '$Q/root/wt/t@1/.git' ] && [ -d '$Q/root/wt/t@2/.git' ] && [ -f '$Q/root/lock/t@1/pid' ] && [ -f '$Q/root/lock/t@2/pid' ] && [ ! -e '$Q/root/lock/t' ]"
check "per-run: each tests its own tree and commit (marks)" bash -c "[ \"\$(cat '$Q/mark4')\" = 'ONE $SHA_A' ] && [ \"\$(cat '$Q/mark5')\" = 'TWO $SHA_B' ]"
touch "$Q/go-pr"
wait_for "$D4/exit" '^[0-9]+$' 300; wait_for "$D5/exit" '^[0-9]+$' 300
check "per-run: both end with exit 0 in folders of their own, each log names its folder" bash -c "grep -qx 0 '$D4/exit' && grep -qx 0 '$D5/exit' && [ \"\$(cat '$D4/log' '$D5/log' | grep -E '^remote: per-run folder t@[12]\$' | sort -u | wc -l | tr -d ' ')\" = 2 ] && grep -qE '^DIR=.*/wt/t@[12]\$' '$D4/log'"
check "per-run: the folder locks are released at the end" lacks <(ls "$Q/root/lock") '^t'
check "per-run: the owner marker of a folder names the folder (prune compares it)" has "$Q/root/wt/t@2/.mq-owner" '^name=t@2$'
J6=20261214-110006-aa06; D6="$(q_run $J6)"
q_push $J6 "$SHA_A"; q_job $J6 "$SHA_A" per-run "$Q/mark6" "$Q/go-pr"; q_start $J6
wait_for "$D6/exit" '^[0-9]+$' 300
check "per-run: a later run reuses t@1, and the number of folders stays 2" bash -c "grep -qx 0 '$D6/exit' && grep -qx 'remote: per-run folder t@1' '$D6/log' && [ \"\$(ls -d '$Q'/root/wt/t@* | wc -l | tr -d ' ')\" = 2 ]"
# a shared class still waits for the worktree's one folder
J7=20261214-110007-aa07; J8=20261214-110008-aa08; D7="$(q_run $J7)"; D8="$(q_run $J8)"
q_push $J7 "$SHA_A"; q_push $J8 "$SHA_B"
q_job $J7 "$SHA_A" shared "$Q/mark7" "$Q/go-sh"; q_job $J8 "$SHA_B" shared "$Q/mark8" "$Q/go-sh"
q_start $J7; wait_for "$Q/mark7" '.' 300
q_start $J8
wait_for "$D8/state" '^waiting-worktree$' 300
check "shared: the second run is in waiting-worktree while the first holds the folder, and has not started" bash -c "grep -qx waiting-worktree '$D8/state' && [ ! -e '$Q/mark8' ]"
touch "$Q/go-sh"
wait_for "$D7/exit" '^[0-9]+$' 300; wait_for "$D8/exit" '^[0-9]+$' 300
check "shared: both end with exit 0 in the one folder wt/t (no per-run folder named)" bash -c "grep -qx 0 '$D7/exit' && grep -qx 0 '$D8/exit' && grep -qE '^DIR=.*/wt/t\$' '$D7/log' && grep -qE '^DIR=.*/wt/t\$' '$D8/log' && ! grep -q 'per-run folder' '$D7/log'"
# a killed runner frees its folder's lock (its supervisor does, before it writes the exit file), and the number is the next run's
J9=20261214-110009-aa09; D9="$(q_run $J9)"
rm -f "$Q/go-k"
q_push $J9 "$SHA_A"; q_job $J9 "$SHA_A" per-run "$Q/mark9" "$Q/go-k"; q_start $J9
wait_for "$Q/mark9" '.' 300
RP9="$(cut -d' ' -f1 "$D9/pid")"
check "killed run: the run is in its command, holding the lock of t@1" [ -f "$Q/root/lock/t@1/pid" ]
kill -9 "$RP9" 2>/dev/null
wait_for "$D9/exit" '^[0-9]+$' 300
check "killed run: the exit file says 3 (infrastructure) and the lock of t@1 is released" bash -c "grep -qx 3 '$D9/exit' && [ ! -e '$Q/root/lock/t@1' ]"
J10=20261214-110010-aa10; D10="$(q_run $J10)"; : > "$Q/go-k"
q_push $J10 "$SHA_A"; q_job $J10 "$SHA_A" per-run "$Q/mark10" "$Q/go-k"; q_start $J10
wait_for "$D10/exit" '^[0-9]+$' 300
check "killed run: the next run takes t@1 and ends with exit 0" bash -c "grep -qx 0 '$D10/exit' && grep -qx 'remote: per-run folder t@1' '$D10/log'"
# an index.lock a killed git left in the folder: it goes when no git that could hold it lives (one that started after the lock's write cannot), and stays while an older git does
J20=20261214-110020-aa20; D20="$(q_run $J20)"; J21=20261214-110021-aa21; D21="$(q_run $J21)"; LK="$Q/root/wt/t/.git/index.lock"
echo left > "$LK"; touch -t 202001010000 "$LK"
mkfifo "$Q/git-in"; git -C "$Q/src" cat-file --batch < "$Q/git-in" > /dev/null 2>&1 & LATE=$!; exec 9> "$Q/git-in"; track "$LATE"      # (a live git, younger than the lock)
for i in $(seq 1 250); do case "$(ps -o comm= -p "$LATE")" in *git) break ;; esac; sleep 0.2; done
q_push $J20 "$SHA_A"; q_job $J20 "$SHA_A" shared "$Q/mark20" "$Q/go-open"; q_start $J20 9>&-
wait_for "$D20/exit" '^[0-9]+$' 300
check "index.lock: a lock older than every live git is removed and the run goes through, exit 0" bash -c "grep -qx 0 '$D20/exit' && [ ! -e '$LK' ] && grep -q 'removed a stale .*index.lock' '$D20/log' && kill -0 $LATE"
# (an older git with no -C: its working folder may be this one. One with -C of another folder is not this one's: the function's cases below)
exec 9>&-; wait "$LATE" 2>/dev/null
mkfifo "$Q/git-in2"; (cd "$Q/src" && exec git cat-file --batch) < "$Q/git-in2" > /dev/null 2>&1 & LATE=$!; exec 9> "$Q/git-in2"; track "$LATE"
for i in $(seq 1 250); do case "$(ps -o comm= -p "$LATE")" in *git) break ;; esac; sleep 0.2; done
echo held > "$LK"
q_push $J21 "$SHA_A"; q_job $J21 "$SHA_A" shared "$Q/mark21" "$Q/go-open"; q_start $J21 9>&-
wait_for "$D21/exit" '^[0-9]+$' 300
check "index.lock: a lock written while a live git already ran stays, the run ends as infrastructure" bash -c "grep -qx 3 '$D21/exit' && [ -e '$LK' ] && grep -q 'index.lock stays: a live git may hold it' '$D21/log' && [ ! -e '$Q/mark21' ]"
rm -f "$LK"; exec 9>&-; wait "$LATE" 2>/dev/null
# the rule on one command line (the runner's own function, taken from its text)
eval "$(sed -n '/^git_args_hold() {/,/^}/p' "$SELF_DIR/../remote/runner.sh" | tr -d '\r')"
W=/Volumes/x/root/wt/t
for c in "git commit -a" "git -C ../wt status" "git -C $W status" "git -C $W/sub status" "git -C /Volumes/x/Root/wt/T log" "/usr/bin/git add ."; do
  check "index.lock rule: holds: $c" git_args_hold "$W" "$c"
done
for c in "git -C /Volumes/x/other status" "git -C $W@1 status" "git fsmonitor--daemon run --detach" "/usr/bin/git -c core.x=y fsmonitor--daemon run" "git credential-cache--daemon /tmp/s"; do
  not_held() { ! git_args_hold "$@"; }
  check "index.lock rule: does not hold: $c" not_held "$W" "$c"
done
git --git-dir "$Q/root/repo.git" update-ref -d "refs/heads/wip-run/$J21" 2>/dev/null

# prune: the refs of dead runs and of the older layout go once their commit is a day old (APPLY only); a young one stays; a per-run folder is locked when its lock or its worktree is
OLD_SHA="$(GIT_COMMITTER_DATE='2020-01-01T00:00:00' g -C "$Q/src" commit-tree -m old "$(git -C "$Q/src" rev-parse 'HEAD^{tree}')")"
for rf in wip/old-layout-x wipsub/old-layout-x/0123456789abcdef wip-run/20200101-000000-dead wipsub-run/20200101-000000-dead/0123456789abcdef; do git -C "$Q/src" push -q -f "$Q/root/repo.git" "$OLD_SHA:refs/heads/$rf"; done
git -C "$Q/src" push -q -f "$Q/root/repo.git" "$SHA_B:refs/heads/wip-run/29990101-000000-beef"
prune_refs() { env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" bash "$REMOTE_DIR/agent.sh" 2>&1; }
prune_refs 0 > "$Q/prune0.out"
check "prune refs: without APPLY nothing is deleted and the 4 stale refs are counted (REFS|4|stale)" bash -c "grep -qx 'REFS|4|stale' '$Q/prune0.out' && [ \"\$(git --git-dir '$Q/root/repo.git' for-each-ref refs/heads/wip refs/heads/wipsub refs/heads/wip-run refs/heads/wipsub-run | wc -l | tr -d ' ')\" = 5 ]"
prune_refs 1 > "$Q/prune1.out"
check "prune refs: APPLY deletes the 4 old ones (dead run, older layout, the submodule refs of both) and keeps the young run ref (REFS|4|deleted)" bash -c "grep -qx 'REFS|4|deleted' '$Q/prune1.out' && [ \"\$(git --git-dir '$Q/root/repo.git' for-each-ref --format='%(refname)' refs/heads/wip refs/heads/wipsub refs/heads/wip-run refs/heads/wipsub-run)\" = 'refs/heads/wip-run/29990101-000000-beef' ]"
mkdir -p "$Q/root/wt/pn@2"; printf 'repo=R1\npath=/p/gone\nclone=/c\nname=pn@2\n' > "$Q/root/wt/pn@2/.mq-owner"
env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 LEASED=pn bash "$REMOTE_DIR/agent.sh" > "$Q/prune2.out" 2>&1
env ACTION=prune ROOT="$Q/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=0 bash "$REMOTE_DIR/agent.sh" > "$Q/prune3.out" 2>&1
check "prune: a per-run folder (pn@2) is locked while its worktree (pn) is leased" has "$Q/prune2.out" '^WT\|pn@2\|[0-9]+\|[0-9]+\|locked\|0$'
check "prune: and stale (its controller worktree is gone) when it is not" has "$Q/prune3.out" '^WT\|pn@2\|[0-9]+\|[0-9]+\|stale\|0$'

# ---- 9. the audit of M-B: the negotiation refs (H1), a run id two jobs drew (M1), the submodules a job lists (M2), what a killed runner leaves (L2), the leftovers of a reused folder (L3) ----
# H1: a run that has run before sends and fetches only what is new. The controller's push is a plain `git push` of the sync commit here (done by hand, as in 8); git's own count of the
# objects it packs (trace2 `write_pack_file/wrote`) measures the push, and the fetch (the runner inherits the variable: upload-pack's pack-objects writes the count too).
N="$ROOT_TMP/audit"; mkdir -p "$N/root/run" "$N/src"
git init -q "$N/src" && git init -q --bare "$N/root/repo.git"
i=1; while [ $i -le 60 ]; do echo "file $i" > "$N/src/f$i.txt"; i=$((i + 1)); done
g -C "$N/src" add -A && g -C "$N/src" commit -q -m init
packed() { grep -o '"key":"write_pack_file/wrote","value":"[0-9]*"' "$1" 2>/dev/null | sed 's/.*"value":"\([0-9]*\)"/\1/' | awk '{ s += $1 } END { print s + 0 }'; }
n_job() {     # run id, commit, checkout mode, the command words
  mkdir -p "$N/root/run/$1"
  cat > "$N/root/run/$1/job.sh" <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$N/root'
JOB_WORKTREE='n'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='$3'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=($4)
EOS
}
n_run() {     # run id, the file to change, checkout mode, the command words: a new commit, pushed and fetched with the objects counted, the run waited for
  echo "change $RANDOM$RANDOM" > "$N/src/$2"; g -C "$N/src" add -A; g -C "$N/src" commit -q -m "$1"
  N_SHA="$(git -C "$N/src" rev-parse HEAD)"
  GIT_TRACE2_EVENT="$N/push-$1.trace" git -C "$N/src" push -q -f "$N/root/repo.git" "$N_SHA:refs/heads/wip-run/$1"
  n_job "$1" "$N_SHA" "$3" "$4"
  GIT_TRACE2_EVENT="$N/fetch-$1.trace" bash "$REMOTE_DIR/runner.sh" "$N/root/run/$1" </dev/null >/dev/null 2>&1 &
  N_PID=$!; track "$N_PID"
  [ -n "$N_NOWAIT" ] || wait_for "$N/root/run/$1/exit" '^[0-9]+$' "${N_WAIT:-300}"      # N_NOWAIT: the caller waits for what it needs
}
NK="$(sub_key_of n)"
n_run 20261214-130001-aa000001 f1.txt shared true; n_run 20261214-130002-aa000002 f2.txt shared true
P1="$(packed "$N/push-20261214-130001-aa000001.trace")"; P2="$(packed "$N/push-20261214-130002-aa000002.trace")"; F2="$(packed "$N/fetch-20261214-130002-aa000002.trace")"
check "negotiation (H1): the first push of a worktree sends its history ($P1 objects), the second only what is new ($P2), and the second fetch too ($F2); both runs end with exit 0" bash -c "[ '$P1' -ge 60 ] && [ '$P2' -gt 0 ] && [ '$P2' -lt 10 ] && [ '$F2' -gt 0 ] && [ '$F2' -lt 10 ] && grep -qx 0 '$N/root/run/20261214-130001-aa000001/exit' && grep -qx 0 '$N/root/run/20261214-130002-aa000002/exit'"
check "negotiation (H1): repo.git keeps refs/mq-base/<key of the worktree> and the folder refs/mq/base, both at the checked-out HEAD; no run ref and no tracking ref is left" bash -c "H=\$(git -C '$N/root/wt/n' rev-parse HEAD) && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = \"\$H\" ] && [ \"\$(git -C '$N/root/wt/n' rev-parse refs/mq/base)\" = \"\$H\" ] && [ -z \"\$(git --git-dir '$N/root/repo.git' for-each-ref refs/heads/wip-run)\" ] && [ -z \"\$(git -C '$N/root/wt/n' for-each-ref refs/remotes)\" ]"
# the same in a per-run folder, reused by the second run (n@1); and L3: what the first run left untracked is gone for the second, the owner marker stays
n_run 20261214-130003-aa000003 f3.txt per-run "bash -c 'echo left > junk.txt'"; n_run 20261214-130004-aa000004 f4.txt per-run "bash -c '[ ! -e junk.txt ]'"
P4="$(packed "$N/push-20261214-130004-aa000004.trace")"; F4="$(packed "$N/fetch-20261214-130004-aa000004.trace")"
check "negotiation (H1): per-run, the push ($P4) and the fetch ($F4) of a later run into the reused folder n@1 are small too" bash -c "[ '$P4' -gt 0 ] && [ '$P4' -lt 10 ] && [ '$F4' -gt 0 ] && [ '$F4' -lt 10 ] && [ \"\$(git -C '$N/root/wt/n@1' rev-parse refs/mq/base)\" = \"\$(git -C '$N/root/wt/n@1' rev-parse HEAD)\" ]"
check "per-run leftovers (L3): run 2 in the reused folder does not see run 1's junk.txt (exit 0), the owner marker is still there" bash -c "grep -qx 0 '$N/root/run/20261214-130004-aa000004/exit' && grep -qx 'remote: per-run folder n@1' '$N/root/run/20261214-130004-aa000004/log' && [ ! -e '$N/root/wt/n@1/junk.txt' ] && grep -qx 'name=n@1' '$N/root/wt/n@1/.mq-owner'"

# N1: a git that hangs while the runner deletes its refs (a reference-transaction hook that never ends for the delete of a run ref) is ended after 20 s together with what it started (the
# hook); the run still ends with exit 0 and nothing is left running (the end checks of this test look for a leftover `sleep`)
mkdir -p "$N/root/repo.git/hooks"
cat > "$N/root/repo.git/hooks/reference-transaction" <<'EOS'
#!/bin/bash
[ "$1" = prepared ] || exit 0
if grep -q ' 0\{40\} refs/heads/wip-run/'; then exec sleep 300; fi
exit 0
EOS
chmod +x "$N/root/repo.git/hooks/reference-transaction"
N_WAIT=900 n_run 20261214-130005-aa000005 f5.txt shared true
rm -f "$N/root/repo.git/hooks/reference-transaction"
check "bounded refs (N1): the run ends with exit 0 although deleting its refs hangs; the log says the deletion was ended after 20 s" bash -c "grep -qx 0 '$N/root/run/20261214-130005-aa000005/exit' && grep -q 'deleting the run.s refs did not end in 20 s' '$N/root/run/20261214-130005-aa000005/log'"
# (the bounded kill of the runner's update-ref may leave lock files, a `packed-refs.lock` among them, which stop every later delete: this cleanup clears what the kill left, then deletes)
find "$N/root/repo.git" -name '*.lock' -delete 2>/dev/null; git --git-dir "$N/root/repo.git" for-each-ref --format='%(refname)' refs/heads/wip-run | while read -r rf; do git --git-dir "$N/root/repo.git" update-ref -d "$rf"; done
check "bounded refs (N1): after the cleanup no lock file is left in repo.git and no run ref is left" bash -c "[ -z \"\$(find '$N/root/repo.git' -name '*.lock')\" ] && [ -z \"\$(git --git-dir '$N/root/repo.git' for-each-ref refs/heads/wip-run)\" ]"

# MBF2 (nice 1): a base ref that a killed `update-ref` left a lock on (older than 1 h) is updated by the next run all the same; a fresh lock is not touched.
# (the lock's mtime is 2 h ago: `touch -t` in local time)
OLD_STAMP="$(date -v-2H +%Y%m%d%H%M)"
RB_BEFORE="$(git --git-dir "$N/root/repo.git" rev-parse "refs/mq-base/$NK")"
: > "$N/root/repo.git/refs/mq-base/$NK.lock"; : > "$N/root/wt/n/.git/refs/mq/base.lock"
touch -t "$OLD_STAMP" "$N/root/repo.git/refs/mq-base/$NK.lock" "$N/root/wt/n/.git/refs/mq/base.lock"
n_run 20261214-130006-aa000006 f6.txt shared true
RB_HEAD="$(git -C "$N/root/wt/n" rev-parse HEAD)"
check "stale base lock (nice 1): the run ends with exit 0 and moves refs/mq-base/<key> and refs/mq/base to its HEAD ($RB_HEAD, was $RB_BEFORE); both old locks are gone" bash -c "grep -qx 0 '$N/root/run/20261214-130006-aa000006/exit' && [ '$RB_HEAD' != '$RB_BEFORE' ] && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = '$RB_HEAD' ] && [ \"\$(git -C '$N/root/wt/n' rev-parse refs/mq/base)\" = '$RB_HEAD' ] && [ ! -e '$N/root/repo.git/refs/mq-base/$NK.lock' ] && [ ! -e '$N/root/wt/n/.git/refs/mq/base.lock' ] && grep -q 'removed a stale' '$N/root/run/20261214-130006-aa000006/log'"
: > "$N/root/repo.git/refs/mq-base/$NK.lock"
n_run 20261214-130007-aa000007 f7.txt shared true
check "stale base lock (nice 1): a lock of the last minutes stays (a live git may hold it): the base keeps the earlier commit, the run ends with exit 0 all the same" bash -c "grep -qx 0 '$N/root/run/20261214-130007-aa000007/exit' && [ \"\$(git --git-dir '$N/root/repo.git' rev-parse refs/mq-base/$NK)\" = '$RB_HEAD' ] && [ -e '$N/root/repo.git/refs/mq-base/$NK.lock' ]"
rm -f "$N/root/repo.git/refs/mq-base/$NK.lock"

# MBF2 (nice 2): a `reference-transaction` hook that never ends for the base refs: the run's command still starts, the update is ended after 20 s together with the hook, the run ends with exit 0
HSLF="$N/hook-sl.pids"; rm -f "$HSLF"
cat > "$N/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if grep -q ' refs/mq-base/'; then echo \$\$ >> "$HSLF"; exec sleep 900; fi
exit 0
EOS
chmod +x "$N/root/repo.git/hooks/reference-transaction"
rm -f "$N/ran-hook"
N_WAIT=900 n_run 20261214-130008-aa000008 f8.txt shared "bash -c 'echo ran > $N/ran-hook'"
rm -f "$N/root/repo.git/hooks/reference-transaction"
check "bounded base refs (nice 2): the command ran and the run ends with exit 0 although updating the base refs hangs; the log says it was ended after 20 s" bash -c "grep -qx 0 '$N/root/run/20261214-130008-aa000008/exit' && [ -f '$N/ran-hook' ] && grep -q 'updating the base refs did not end in 20 s' '$N/root/run/20261214-130008-aa000008/log'"
check "bounded base refs (nice 2): the hook ran (its pid is on record) and no hook process is left" bash -c "[ -s '$HSLF' ] && ! hook_left '$HSLF'"
rm -f "$N/root/repo.git/refs/mq-base/$NK.lock" "$N/root/wt/n/.git/refs/mq/base.lock"

# Q3T 1: the runner deletes its refs in a `capped` git call (a hook that never ends); the call's `<pid> <start>` is in <run>/capped. A `-Stop` (TERM: on_stop) or a `kill -9` of the runner (the
# watcher's dead-runner path) in the middle of it must end the git call's group too, not leave it with parent pid 1. The hook is taken away once the call hangs: the deletion that `finish` / the watcher
# makes after it is quick, and only the first call's hook is what could be left.
# (`late`: the stop comes during the deletion in `finish`, after the command ended on its own with 0; Q4T L1)
for QM in stop kill late; do
  HQF="$N/hook-q-$QM.pids"; rm -f "$HQF"; case $QM in stop) QRUN=20261214-130009-aa000009 ;; kill) QRUN=20261214-130010-aa000010 ;; late) QRUN=20261214-130011-aa000011 ;; esac
  cat > "$N/root/repo.git/hooks/reference-transaction" <<EOS
#!/bin/bash
[ "\$1" = prepared ] || exit 0
if [ -f "$N/hook-on" ] && grep -q ' 0\{40\} refs/heads/wip-run/'; then echo \$\$ >> "$HQF"; exec sleep 900; fi
exit 0
EOS
  chmod +x "$N/root/repo.git/hooks/reference-transaction"
  rm -f "$N/hook-on" "$N/late-go"; [ $QM = late ] || : > "$N/hook-on"
  # (late: the command waits for a go file; the hook hangs only from then on, so the deletion before the command is quick and the one in `finish` hangs)
  # (the command puts the run's ref back before it ends: the runner's deletion in `finish` has something to delete, and so runs the hook)
  printf '#!/bin/bash\ni=0; while [ ! -f "%s" ] && [ $i -lt 600 ]; do sleep 0.2; i=$((i + 1)); done\ngit --git-dir "%s" update-ref "refs/heads/wip-run/%s" "$(git --git-dir "%s" rev-parse refs/mq-base/%s)"\n' "$N/late-go" "$N/root/repo.git" "$QRUN" "$N/root/repo.git" "$NK" > "$N/late-cmd.sh"
  if [ $QM = late ]; then N_NOWAIT=1 n_run "$QRUN" "fq-$QM.txt" shared "bash $N/late-cmd.sh"; else N_NOWAIT=1 n_run "$QRUN" "fq-$QM.txt" shared true; fi
  QRD="$N/root/run/$QRUN"
  if [ $QM = late ]; then wait_for "$QRD/child" '^[0-9]+ ' 300; track "$(cpid "$QRD/child")"; : > "$N/hook-on"; : > "$N/late-go"; wait_for "$QRD/log" 'command took' 300; fi
  wait_for "$QRD/capped" '^[0-9]+ [A-Z][a-z][a-z] ' 300
  track "$(cpid "$QRD/capped")"
  # (the hook must be hanging before it is taken away: `capped` is recorded when git starts, the hook runs a moment later)
  i=0; while ! hook_left "$HQF" && [ $i -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
  check "capped ended with its runner (Q3T 1, $QM): the hook of the refs deletion hangs while the run is stopped / killed" hook_left "$HQF"
  rm -f "$N/root/repo.git/hooks/reference-transaction"
  if [ $QM != kill ]; then env ACTION=stop ROOT="$N/root" RUN_ID="$QRUN" bash "$REMOTE_DIR/agent.sh" > "$N/stop-$QRUN.out" 2>&1
  else kill -KILL "$N_PID" 2>/dev/null; fi
  wait_for "$QRD/exit" '^[0-9]+$' 400
  # (a late stop, after the command `true` ended on its own with 0, keeps that 0 (Q4T L1); a stop before the command, or a killed runner, is 3)
  QWANT=3; [ $QM = late ] && QWANT=0
  check "capped ended with its runner (Q3T 1, $QM): the run is closed (exit $QWANT), no capped record and no hook process is left" bash -c "grep -qx $QWANT '$QRD/exit' && [ ! -e '$QRD/capped' ] && ! hook_left '$HQF'"
  [ $QM = kill ] && check "capped ended with its runner (Q3T 1, kill -9): the watcher's log says it ended the runner's git call on the refs" grep -q 'its git call on the refs was ended' "$QRD/log"
  find "$N/root/repo.git" -name '*.lock' -delete 2>/dev/null
done
N_NOWAIT=

# M1: two controllers drew one run id. The agent: a second `start` of the id with ANOTHER job is refused and never answers the first run's pid; the same job again answers that pid.
RBN="$(base64 < "$REMOTE_DIR/runner.sh" | tr -d '\n')"
a_job() {     # run id, commit: the job file text (the Q repo's worktree 't', a command that waits for its go file)
  cat <<EOS
JOB_RUN_ID='$1'
JOB_ROOT='$Q/root'
JOB_WORKTREE='t'
JOB_REF='wip-run/$1'
JOB_COMMIT='$2'
JOB_CHECKOUT='per-run'
JOB_SLOTS=4
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_CMD=(bash '$Q/cmd.sh' '$Q/mark-col' '$Q/go-col')
EOS
}
a_start() { env ACTION=start ROOT="$Q/root" RUN_ID="$1" RUNNER_B64="$RBN" JOB_B64="$(a_job "$1" "$2" | base64 | tr -d '\n')" bash "$REMOTE_DIR/agent.sh" 2>&1 | tail -1; }
COL=20261214-120000-c0de0001; DCOL="$(q_run $COL)"
q_push $COL "$SHA_A"
CA="$(a_start $COL "$SHA_A")"; track "${CA#RC-STARTED }"
wait_for "$Q/mark-col" '.' 300
q_push $COL "$SHA_B"      # the other controller's push of the same name: A has fetched, so only its job and its pid are at stake
CB="$(a_start $COL "$SHA_B")"
CA2="$(a_start $COL "$SHA_A")"
: > "$Q/go-col"
wait_for "$DCOL/exit" '^[0-9]+$' 300
check "collision (M1): the first start answers RC-STARTED <pid>, the second (another commit, one run id) RC-FAIL run id taken by another job, the first job's own retry the same pid ($CA | $CB | $CA2)" bash -c "case '$CA' in 'RC-STARTED '[0-9]*) ;; *) exit 1 ;; esac && [ '$CB' = 'RC-FAIL run id taken by another job' ] && [ '$CA2' = '$CA' ]"
check "collision (M1): A ends with exit 0 and its own tree and commit (TREE=ONE, HEAD=A); its job file still names A's commit; B was never run" bash -c "grep -qx 0 '$DCOL/exit' && grep -qx 'TREE=ONE' '$DCOL/log' && grep -qx 'HEAD=$SHA_A' '$DCOL/log' && grep -q \"JOB_COMMIT='$SHA_A'\" '$DCOL/job.sh' && ! grep -q 'TREE=TWO' '$DCOL/log'"
git --git-dir "$Q/root/repo.git" update-ref -d "refs/heads/wip-run/$COL" 2>/dev/null      # (the second controller's push: the leftover of a collision, the prune deletes it after a day)

# M2: a submodule the job lists whose ref is overwritten while the run is held before its fetch ends the run as infrastructure; the refs of the runs of 7 are gone, the base refs are kept
check "submodules (L6): the runners of 7 deleted their wipsub-run refs after the checkout, and kept refs/mq-base/<key of t>-<key of libs/sub>" bash -c "[ -z \"\$(git --git-dir '$M/root/repo.git' for-each-ref refs/heads/wipsub-run)\" ] && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)-$(sub_key_of libs/sub) && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)-$(sub_key_of libs/sub/inner) && git --git-dir '$M/root/repo.git' rev-parse -q --verify refs/mq-base/$(sub_key_of t)"
SM=20261214-120100-5ab00001; DSM="$M/root/run/$SM"; mkdir -p "$DSM"
# (the first commit of libs/sub, which holds the nested gitlink: the later ones of 7 were made with `commit -a`, which dropped it)
git -C "$M/par" update-index --cacheinfo "160000,$SUB_SHA,libs/sub" && g -C "$M/par" commit -q -m par-nested
PAR_SHA="$(git -C "$M/par" rev-parse HEAD)"
git -C "$M/par" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wip-run/$SM"; push_subs "$SM" "$SUB_SHA"
cat > "$DSM/job.sh" <<EOS
JOB_RUN_ID='$SM'
JOB_ROOT='$M/root'
JOB_WORKTREE='sm'
JOB_REF='wip-run/$SM'
JOB_COMMIT='$PAR_SHA'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_TEST_HOLD_SYNC=1
JOB_SUBS+=($(sub_key_of libs/sub)=$SUB_SHA)
JOB_SUBS+=($(sub_key_of libs/sub/inner)=$INNER_SHA)
JOB_CMD=(bash -c 'echo ran > "$M/ran-sm"')
EOS
bash "$REMOTE_DIR/runner.sh" "$DSM" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$DSM/state" '^syncing$' 300
g -C "$M/inner" commit -q --allow-empty -m other
git -C "$M/inner" push -q -f "$M/root/repo.git" "HEAD:refs/heads/wipsub-run/$SM/$(sub_key_of libs/sub/inner)"
touch "$DSM/sync-go"
wait_for "$DSM/exit" '^[0-9]+$' 300
m2_ok() { grep -qx 3 "$DSM/exit" && grep -q 'submodule libs/sub/inner: its ref holds' "$DSM/infra" && grep -q 'the run is not given what it was sent' "$DSM/infra" && [ ! -e "$M/ran-sm" ]; }
m2_ok || { echo "M2 diag: exit=$(cat "$DSM/exit" 2>/dev/null) infra=$(cat "$DSM/infra" 2>/dev/null)"; tail -n 8 "$DSM/log" 2>/dev/null; }
check "submodules (M2): the nested submodule's ref was overwritten before the fetch: exit 3, infrastructure with the reason, the command never ran" m2_ok
check "submodules (M2): and the run's refs are gone all the same" bash -c "[ -z \"\$(git --git-dir '$M/root/repo.git' for-each-ref refs/heads/wipsub-run refs/heads/wip-run)\" ]"

# L2: a runner killed (kill -9) before its checkout leaves its ref; its watcher deletes it before it writes the exit file
KH=20261214-120200-ca110001; DKH="$(q_run $KH)"
q_push $KH "$SHA_A"; q_job $KH "$SHA_A" shared "$Q/mark-kh" "$Q/go-open" 'JOB_TEST_HOLD_SYNC=1'; q_start $KH
wait_for "$DKH/state" '^syncing$' 300
check "killed run (L2): a held run is pushed and not yet fetched: its ref is in repo.git" bash -c "git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KH"
kill -9 "$(cut -d' ' -f1 "$DKH/pid")" 2>/dev/null
wait_for "$DKH/exit" '^[0-9]+$' 300
check "killed run (L2): the exit file says 3 and the watcher deleted the ref (before it wrote the exit file)" bash -c "grep -qx 3 '$DKH/exit' && ! git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KH"
check "killed run (L2): the runs killed in their command (section 8) have no ref left either (only the young run ref of the prune test stays)" [ -z "$(run_refs_left | grep -v 29990101-000000-beef)" ]

# the agent's `stop` of a run whose runner is gone deletes its refs too (a runner that died with no watcher left, or was ended by pid)
KS=20261214-120300-ca110002; DKS="$(q_run $KS)"
q_push $KS "$SHA_A"; mkdir -p "$DKS"; printf '%s Mon Jan  1 00:00:00 2001' "$DEADPID" > "$DKS/pid"; : > "$DKS/claim"
env ACTION=stop ROOT="$Q/root" RUN_ID="$KS" bash "$REMOTE_DIR/agent.sh" > "$Q/stop-ks.out" 2>&1
check "stop (L2): a run whose runner is gone is closed as infrastructure and its ref is deleted" bash -c "grep -qx 3 '$DKS/exit' && ! git --git-dir '$Q/root/repo.git' rev-parse -q --verify refs/heads/wip-run/$KS"

# BASES: prune deletes the negotiation refs of a worktree that has no folder left, keeps those of a worktree with a folder (a per-run folder <key>@<n> counts for <key>, a foreign one too)
B="$ROOT_TMP/bases"; mkdir -p "$B/root/wt/perrun-wt-z@1" "$B/root/wt/kept-wt-z" "$B/root/lock/perrun-wt-z@1"
git init -q --bare "$B/root/repo.git"; git -C "$N/src" push -q -f "$B/root/repo.git" "HEAD:refs/heads/seed"
for rf in "$(sub_key_of gone-wt-z)" "$(sub_key_of gone-wt-z)-$(sub_key_of libs/sub)" "$(sub_key_of perrun-wt-z)" "$(sub_key_of kept-wt-z)"; do git --git-dir "$B/root/repo.git" update-ref "refs/mq-base/$rf" refs/heads/seed; done
printf 'repo=R1\npath=/p/gone\nclone=/c\nname=perrun-wt-z@1\n' > "$B/root/wt/perrun-wt-z@1/.mq-owner"
echo "$$ $(pstart_of $$)" > "$B/root/lock/perrun-wt-z@1/pid"
prune_bases() { env ACTION=prune ROOT="$B/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" bash "$REMOTE_DIR/agent.sh" 2>&1; }
prune_bases 0 > "$B/p0.out"
check "prune bases: without APPLY the 2 orphans are counted (BASES|2|stale) and nothing is deleted" bash -c "grep -qx 'BASES|2|stale' '$B/p0.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref refs/mq-base | wc -l | tr -d ' ')\" = 4 ]"
prune_bases 1 > "$B/p1.out"
check "prune bases: APPLY deletes the 2 orphans (BASES|2|deleted), keeps those of the worktrees with a folder; the per-run folder is locked by its own @1 lock and stays" bash -c "grep -qx 'BASES|2|deleted' '$B/p1.out' && grep -qE '^WT\|perrun-wt-z@1\|[0-9]+\|[0-9]+\|locked\|0\$' '$B/p1.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref refs/mq-base | wc -l | tr -d ' ')\" = 2 ] && [ -d '$B/root/wt/perrun-wt-z@1' ]"
rm -rf "$B/root/lock/perrun-wt-z@1"
prune_bases 1 > "$B/p2.out"
check "prune bases: without the lock the per-run folder is stale and goes, and its base ref goes with it in the same prune; the foreign folder's base stays" bash -c "grep -qE '^WT\|perrun-wt-z@1\|[0-9]+\|[0-9]+\|stale\|1\$' '$B/p2.out' && grep -qx 'BASES|1|deleted' '$B/p2.out' && [ \"\$(git --git-dir '$B/root/repo.git' for-each-ref --format='%(refname)' refs/mq-base)\" = 'refs/mq-base/$(sub_key_of kept-wt-z)' ]"

# MBF2 (should fix): one ref that cannot be locked must not keep the others. A fresh `.lock` on one of two dead run refs and on one of two orphan bases: the other two are deleted and the
# report counts the refs gone (1 each, not the 2 listed); a `.lock` older than an hour (a killed `update-ref` left it) is removed and everything is deleted.
PL="$ROOT_TMP/prune-locks"; mkdir -p "$PL/root"; git init -q --bare "$PL/root/repo.git"
PLK1="$(sub_key_of pl-gone-1)"; PLK2="$(sub_key_of pl-gone-2)"; PLG="$PL/root/repo.git"
pl_seed() {     # the two dead run refs (a commit from 2020) and the two orphan bases
  local r
  for r in "$@"; do case "$r" in wip-run/*) git -C "$Q/src" push -q -f "$PLG" "$OLD_SHA:refs/heads/$r" ;; *) git --git-dir "$PLG" update-ref "refs/mq-base/$r" "$OLD_SHA" ;; esac; done
}
pl_prune() { env ACTION=prune ROOT="$PL/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" 2>&1; }
pl_left() { git --git-dir "$PLG" for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base | sed 's|refs/heads/wip-run/||; s|refs/mq-base/||' | sort | tr '\n' ' '; }
pl_seed wip-run/20200101-000000-d1 wip-run/20200101-000000-d2 "$PLK1" "$PLK2"
: > "$PLG/refs/heads/wip-run/20200101-000000-d1.lock"; : > "$PLG/refs/mq-base/$PLK1.lock"
pl_prune > "$PL/p1.out"
check "prune locks: a fresh lock on one of two dead run refs and on one of two orphan bases: the others are deleted and the report counts them (REFS|1|deleted, BASES|1|deleted; left: $(pl_left))" bash -c "grep -qx 'REFS|1|deleted' '$PL/p1.out' && grep -qx 'BASES|1|deleted' '$PL/p1.out' && [ \"\$(echo $(pl_left) | wc -w | tr -d ' ')\" = 2 ] && echo '$(pl_left)' | grep -q 20200101-000000-d1 && echo '$(pl_left)' | grep -q $PLK1 && [ -e '$PLG/refs/heads/wip-run/20200101-000000-d1.lock' ]"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$PLG/refs/heads/wip-run/20200101-000000-d1.lock" "$PLG/refs/mq-base/$PLK1.lock"
pl_seed wip-run/20200101-000000-d2 "$PLK2"
pl_prune > "$PL/p2.out"
check "prune locks: a lock older than an hour is removed and all are deleted (REFS|2|deleted, BASES|2|deleted; left: '$(pl_left)')" bash -c "grep -qx 'REFS|2|deleted' '$PL/p2.out' && grep -qx 'BASES|2|deleted' '$PL/p2.out' && [ -z \"$(pl_left)\" ] && [ -z \"\$(find '$PLG/refs' -name '*.lock')\" ]"

# QP: APPLY also runs `git gc --auto` in repo.git (bounded; a failure is a line, not an error); without APPLY no gc runs. The proof that git ran it is a pre-auto-gc hook (git calls it only when an
# auto gc is needed: gc.auto = 1 and more than one loose object in objects/17, which 3000 blobs make certain): it writes a marker and refuses the gc, so the repository stays as it was.
GC="$ROOT_TMP/prune-gc"; mkdir -p "$GC/root" "$GC/blobs"; git init -q --bare "$GC/root/repo.git"; GCG="$GC/root/repo.git"
for gn in $(seq 1 3000); do echo "gc blob $gn" > "$GC/blobs/b$gn.txt"; done
ls -d "$GC"/blobs/*.txt | git --git-dir "$GCG" hash-object -w --stdin-paths > /dev/null
git --git-dir "$GCG" config gc.auto 1
mkdir -p "$GCG/hooks"; printf '#!/bin/sh\necho ran > "%s"\ngit config pack.threads > "%s"\nexit 1\n' "$GC/gc-ran" "$GC/gc-threads" > "$GCG/hooks/pre-auto-gc"; chmod +x "$GCG/hooks/pre-auto-gc"
gc_prune() { env ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY="$1" TEST_PRUNE_NICE_FILE="$GC/nice" bash "$REMOTE_DIR/agent.sh" 2>&1; }
gc_prune 0 > "$GC/p0.out"
check "prune gc: without APPLY no git gc runs (no GC line, the hook did not run)" bash -c "! grep -q '^GC|' '$GC/p0.out' && [ ! -e '$GC/gc-ran' ] && grep -qx 'RC-OK pruned' '$GC/p0.out'"
gc_prune 1 > "$GC/p1.out"
check "prune gc: APPLY runs git gc --auto in repo.git (the pre-auto-gc hook ran) and reports GC|ok" bash -c "[ -e '$GC/gc-ran' ] && grep -qx 'GC|ok' '$GC/p1.out' && grep -qx 'RC-OK pruned' '$GC/p1.out'"
git --git-dir "$GCG" config gc.auto notanumber
gc_prune 1 > "$GC/p2.out"
check "prune gc: a git gc that fails is a line (GC|failed|exit N) and the prune still ends RC-OK" bash -c "grep -qE '^GC\|failed\|exit [0-9]+\$' '$GC/p2.out' && grep -qx 'RC-OK pruned' '$GC/p2.out'"

# Q7t S3 (load): the unattended prune runs beside jobs: the agent is niced (+10, `taskpolicy -b` too when there) and git packs with 2 threads (the hook reads the `-c` option through git's own environment).
# `renice -n 10` adds 10 to the nice the agent started with, which is this test's own (a CI runner starts its jobs at -10): the agent must be 10 above it, at most 20 (the highest nice)
GC_WANT=$(( $(ps -o nice= -p $$ | tr -d ' ') + 10 )); [ "$GC_WANT" -le 20 ] || GC_WANT=20
check "prune load (Q7t S3): the agent shell is niced by 10 or more during the prune (nice [$(cat "$GC/nice" 2>/dev/null)], wanted at least $GC_WANT) and gc ran with pack.threads=2 (hook saw [$(cat "$GC/gc-threads" 2>/dev/null)])" bash -c "[ \"\$(cat '$GC/nice')\" -ge $GC_WANT ] && [ \"\$(cat '$GC/gc-threads')\" = 2 ]"

# Q7t S1 (disk): a gc that was ended leaves objects/pack/tmp_pack_* (git removes it only after 2 weeks). Before gc the prune deletes the ones older than an hour (tmp_pack_*, tmp_idx_*, .tmp-*-pack*, objects/tmp_obj_*),
# never a younger one (a push in flight writes its own); without APPLY nothing is deleted. A disk with less free than the objects' size + 1 GB skips the gc (`GC|skipped|low disk`; the hook TEST_GC_FREE_MB is the reading).
mkdir -p "$GCG/objects/pack"
for f in pack/tmp_pack_old pack/tmp_idx_old pack/.tmp-1-pack-old tmp_obj_old pack/tmp_pack_new tmp_obj_new; do echo x > "$GCG/objects/$f"; done
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$GCG/objects/pack/tmp_pack_old" "$GCG/objects/pack/tmp_idx_old" "$GCG/objects/pack/.tmp-1-pack-old" "$GCG/objects/tmp_obj_old"
git --git-dir "$GCG" config gc.auto 1
gc_prune 0 > "$GC/p3.out"
check "prune temp (Q7t S1): without APPLY no temporary file is deleted" bash -c "[ -e '$GCG/objects/pack/tmp_pack_old' ] && [ -e '$GCG/objects/tmp_obj_old' ]"
gc_prune 1 > "$GC/p4.out"
check "prune temp (Q7t S1): APPLY deletes the temporary packs, indexes and objects older than an hour and keeps the younger ones" bash -c "[ ! -e '$GCG/objects/pack/tmp_pack_old' ] && [ ! -e '$GCG/objects/pack/tmp_idx_old' ] && [ ! -e '$GCG/objects/pack/.tmp-1-pack-old' ] && [ ! -e '$GCG/objects/tmp_obj_old' ] && [ -e '$GCG/objects/pack/tmp_pack_new' ] && [ -e '$GCG/objects/tmp_obj_new' ]"
rm -f "$GC/gc-ran"
env TEST_GC_FREE_MB=100 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p5.out" 2>&1
check "prune low disk (Q7t S1): 100 MB free is less than the objects + 1024 MB: GC|skipped|low disk, git gc did not run, the prune ends RC-OK" bash -c "grep -q '^GC|skipped|low disk' '$GC/p5.out' && [ ! -e '$GC/gc-ran' ] && grep -qx 'RC-OK pruned' '$GC/p5.out'"
env TEST_GC_FREE_MB=1000000 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p6.out" 2>&1
check "prune low disk (Q7t S1): plenty free: gc runs again (GC|ok, the hook ran)" bash -c "grep -qx 'GC|ok' '$GC/p6.out' && [ -e '$GC/gc-ran' ]"

# Q7t N6 (gc bound). A pre-auto-gc hook that never ends: the gc is ended after what the caller's timeout leaves (MQ_CALL_SEC 20: 20 - 10 - the shell's seconds), `GC|failed|ended after N s`, and the hook's
# process is gone (the group is ended); with 5 s nothing is left: `GC|skipped|no time left in this call`.
HZG="$GC/hook-gc.pids"; rm -f "$HZG"
printf '#!/bin/sh\necho $$ >> "%s"\nexec sleep 900\n' "$HZG" > "$GCG/hooks/pre-auto-gc"
GCT0=$SECONDS
env MQ_CALL_SEC=20 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7.out" 2>&1
GCT1=$((SECONDS - GCT0))
check "prune gc bound (Q7t N6): a hook that never ends and a 20 s caller: GC|failed|ended after N s, the hook's process is gone, the prune ends RC-OK" bash -c "grep -qE '^GC\|failed\|ended after [0-9]+ s\$' '$GC/p7.out' && grep -qx 'RC-OK pruned' '$GC/p7.out' && ! hook_left '$HZG'"
# Q8t 1: the bound is wall time: the whole agent call ends within the caller's 20 s (it was a count of 0.1 s ticks: under `taskpolicy -b` 20 nominal seconds took 54)
check "prune gc bound (Q8t 1): the agent's wall time ($GCT1 s) is at most the caller's MQ_CALL_SEC (20)" [ "$GCT1" -le 20 ]
# ... and the size walk's time is not the gc's: the walk is delayed 6 s (hook) in a 25 s caller, so the gc gets 25 - 10 - the call's seconds - 6 = 9 at most (not 15)
GCW0=$SECONDS
env TEST_GC_WALK_SLEEP=6 MQ_CALL_SEC=25 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7w.out" 2>&1
GCW1=$((SECONDS - GCW0))
GCWN="$(sed -n 's/^GC|failed|ended after \([0-9]*\) s$/\1/p' "$GC/p7w.out")"
check "prune gc bound (Q8t 1): the gc's bound is computed after the size walk (a walk of 6 s in a 25 s call: ended after [$GCWN] s, 9 at most; wall $GCW1 s, at most 25)" bash -c "[ -n '$GCWN' ] && [ '$GCWN' -le 9 ] && [ '$GCW1' -le 25 ] && grep -qx 'RC-OK pruned' '$GC/p7w.out' && ! hook_left '$HZG'"
env MQ_CALL_SEC=5 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p8.out" 2>&1
check "prune gc bound (Q7t N6): a 5 s caller leaves nothing for the gc: GC|skipped|no time left in this call (no hook process)" bash -c "grep -qx 'GC|skipped|no time left in this call' '$GC/p8.out' && ! hook_left '$HZG'"
# Q9t 1: the bounds do not follow the wall clock ($SECONDS does in bash: the hook steps it by 30 s once, while the gc runs; the third case has no perl: the fallback). A 16 s caller leaves 16 - 10 - the shell's
# seconds = 5 or 6 s: the gc ends after that, not at once (forward step) and not later (backward step): its wall time stays within 16 - 10 (+2 s of the start and the ends) and is not under N - 1.
for st in -30 30 0; do
  GCS0=$SECONDS
  env TEST_SECONDS_STEP=$st TEST_NO_PERL=$([ "$st" = 0 ] && echo 1) MQ_CALL_SEC=16 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7s.out" 2>&1
  GCS1=$((SECONDS - GCS0))
  GCSN="$(sed -n 's/^GC|failed|ended after \([0-9]*\) s$/\1/p' "$GC/p7s.out")"
  check "prune gc bound (Q9t 1): a clock step of [$st] s: the gc ended after [$GCSN] s (4 to 6), the wall time $GCS1 s is within 8 and not under N-1, the hook's process is gone" bash -c "[ -n '$GCSN' ] && [ '$GCSN' -ge 4 ] && [ '$GCSN' -le 6 ] && [ '$GCS1' -le 8 ] && [ '$GCS1' -ge \$(( $GCSN - 1 )) ] && grep -qx 'RC-OK pruned' '$GC/p7s.out' && ! hook_left '$HZG'"
done
# Q9t 4: free space that cannot be read (the hook) is no licence to gc unchecked: GC|skipped|free space unreadable, the hook (a gc that never ends) did not run
env TEST_GC_FREE_MB=none MQ_CALL_SEC=20 ACTION=prune ROOT="$GC/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$GC/p7n.out" 2>&1
check "prune free space unreadable (Q9t 4): GC|skipped|free space unreadable, the gc did not run (no hook process), the prune ends RC-OK" bash -c "grep -qx 'GC|skipped|free space unreadable' '$GC/p7n.out' && grep -qx 'RC-OK pruned' '$GC/p7n.out' && ! hook_left '$HZG'"

# Q8t 2: the lock files a killed gc left (gc.pid.lock, objects/info/commit-graph.lock, objects/info/commit-graphs/*.lock, objects/pack/multi-pack-index.lock) are swept when older than an hour, never a
# younger one. The hook lets the gc go on (exit 0), so a stale gc.pid.lock would make it fail with 128 (git dies on a lock file that exists). The gc packs the blobs: the last case that needs them.
rm -f "$GC/gc-ran"
printf '#!/bin/sh\necho ran > "%s"\nexit 0\n' "$GC/gc-ran" > "$GCG/hooks/pre-auto-gc"
mkdir -p "$GCG/objects/info/commit-graphs"
for f in gc.pid.lock objects/info/commit-graph.lock objects/info/commit-graphs/graph-old.lock objects/pack/multi-pack-index.lock; do echo x > "$GCG/$f"; touch -t "$(date -v-2H +%Y%m%d%H%M)" "$GCG/$f"; done
gc_prune 1 > "$GC/p9.out"
check "prune gc locks (Q8t 2): aged gc.pid.lock, commit-graph.lock, commit-graphs/*.lock and multi-pack-index.lock are swept, the hook ran and the gc is GC|ok ($(grep '^GC|' "$GC/p9.out" | tr '\n' ' '))" bash -c "[ -e '$GC/gc-ran' ] && grep -qx 'GC|ok' '$GC/p9.out' && [ ! -e '$GCG/gc.pid.lock' ] && [ ! -e '$GCG/objects/info/commit-graph.lock' ] && [ ! -e '$GCG/objects/info/commit-graphs/graph-old.lock' ] && [ ! -e '$GCG/objects/pack/multi-pack-index.lock' ]"
for gn in $(seq 1 3000); do echo "gc blob again $gn" > "$GC/blobs/c$gn.txt"; done
ls -d "$GC"/blobs/c*.txt | git --git-dir "$GCG" hash-object -w --stdin-paths > /dev/null
echo x > "$GCG/gc.pid.lock"
gc_prune 1 > "$GC/p10.out"
check "prune gc locks (Q8t 2): a young gc.pid.lock stays (git refuses the gc: GC|failed|exit N, the prune ends RC-OK) ($(grep '^GC|' "$GC/p10.out" | tr '\n' ' '))" bash -c "[ -e '$GCG/gc.pid.lock' ] && grep -qE '^GC\|failed\|exit [0-9]+\$' '$GC/p10.out' && grep -qx 'RC-OK pruned' '$GC/p10.out'"
rm -f "$GCG/gc.pid.lock" "$GCG/hooks/pre-auto-gc"; git --git-dir "$GCG" config --unset gc.auto

# Q7t N2 (base of a leased run). A run that holds a lease whose worktree folder is not made yet keeps its negotiation ref (refs/mq-base/<key>); an unleased orphan goes.
N2="$ROOT_TMP/q7t-n2"; mkdir -p "$N2/root/wt" "$N2/root/lock"; git init -q --bare "$N2/root/repo.git"; N2G="$N2/root/repo.git"
git -C "$Q/src" push -q "$N2G" HEAD:refs/heads/seed 2>/dev/null; N2SHA="$(git --git-dir "$N2G" rev-parse refs/heads/seed)"
N2K="$(sub_key_of leased-wt-q7t)"; N2O="$(sub_key_of orphan-wt-q7t)"
git --git-dir "$N2G" update-ref "refs/mq-base/$N2K" "$N2SHA"; git --git-dir "$N2G" update-ref "refs/mq-base/$N2O" "$N2SHA"
env ACTION=prune ROOT="$N2/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c LEASED=leased-wt-q7t APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$N2/p1.out" 2>&1
check "prune bases (Q7t N2): LEASED names a worktree with no folder: its base stays, the unleased orphan's goes (BASES|1|deleted)" bash -c "grep -qx 'BASES|1|deleted' '$N2/p1.out' && git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2K' > /dev/null && ! git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2O' > /dev/null"
env ACTION=prune ROOT="$N2/root" KEEP_B64="$(printf '/p/other\n' | base64 | tr -d '\n')" REPO=R1 CLONE=/c LEASED= APPLY=1 bash "$REMOTE_DIR/agent.sh" > "$N2/p2.out" 2>&1
check "prune bases (Q7t N2): without the lease the base goes (BASES|1|deleted)" bash -c "grep -qx 'BASES|1|deleted' '$N2/p2.out' && ! git --git-dir '$N2G' rev-parse -q --verify 'refs/mq-base/$N2K' > /dev/null"


mac_finish
