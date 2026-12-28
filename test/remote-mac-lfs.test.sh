#!/bin/bash
# Git LFS on macOS: what lfs.sh takes into the store and reports, the runner's checkout from it, and the store's prune in agent.sh. Needs git-lfs.
# Run: bash test/remote-mac-lfs.test.sh     (test/run.sh runs every such file, side by side)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mac-fixture.sh"
command -v git-lfs >/dev/null 2>&1 || eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"

R="$ROOT_TMP/lfs root"; TOKEN=0123456789abcdef0123456789abcdef; RUN=20261214-100000-aaaa
IN="$R/repo.git/lfs/incoming/$TOKEN"; mkdir -p "$IN" "$R/run/$RUN"
git init -q --bare "$R/repo.git"
P="$ROOT_TMP/par"; g init -q "$P"; git -C "$P" lfs install --local --skip-repo >/dev/null
echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$P/.gitattributes"; printf '[lfs]\n\turl = https://lfs.invalid.invalid/repo\n' > "$P/.lfsconfig"
head -c 200000 /dev/urandom > "$P/a.bin"; g -C "$P" add -A; g -C "$P" commit -q -m init
git -C "$P" push -q --no-verify "$R/repo.git" HEAD:refs/heads/wip/t
oid_of() { shasum -a 256 < "$1" | cut -c1-64; }
store_of() { echo "$R/repo.git/lfs/objects/${1:0:2}/${1:2:2}/$1"; }
OID="$(oid_of "$P/a.bin")"; BAD="$(printf 'b%.0s' $(seq 64))"
lfs_call() { { printf 'ROOT=%q\nTOKEN=%q\nOIDS=%q\n' "$R" "$TOKEN" "$1"; cat "$REMOTE_DIR/lfs.sh"; } | bash -s > "$ROOT_TMP/answer"; }

cp "$P/a.bin" "$IN/$OID"; echo 'not the content' > "$IN/$BAD"
lfs_call "$OID $BAD"
check "lfs.sh: a whole object moves into the store" cmp -s "$P/a.bin" "$(store_of "$OID")"
check "lfs.sh: a file that does not hash to its name is not stored and is reported missing" bash -c "[ ! -e '$(store_of "$BAD")' ] && grep -qx 'M|$BAD' '$ROOT_TMP/answer'"
check "lfs.sh: the stored one is not reported missing, git-lfs is found, the answer is whole" bash -c "! grep -q 'M|$OID' '$ROOT_TMP/answer' && grep -qx 'LFS|yes' '$ROOT_TMP/answer' && grep -qx 'RC-OK' '$ROOT_TMP/answer'"

cat > "$R/run/$RUN/job.sh" <<EOS
JOB_RUN_ID='$RUN'
JOB_ROOT='$R'
JOB_WORKTREE='t'
JOB_REF='wip/t'
JOB_COMMIT='$(git -C "$P" rev-parse HEAD)'
JOB_SLOTS=1
JOB_AUTOCRLF='input'
JOB_REPO_ID=''
JOB_OWNER_PATH=''
JOB_CLONE_PATH=''
JOB_POLL_LIMIT=300
JOB_SLOT_LIMIT=60
JOB_LFS=1
JOB_CMD=(true)
EOS
bash "$REMOTE_DIR/runner.sh" "$R/run/$RUN" </dev/null >/dev/null 2>&1 &
track "$!"
wait_for "$R/run/$RUN/exit" '^[0-9]+$' 300
check "runner: the checkout has the real content, from the store, not from the .lfsconfig server" bash -c "grep -qx 0 '$R/run/$RUN/exit' && cmp -s '$P/a.bin' '$R/wt/t/a.bin'"

# the prune: 14 days unused goes, a younger one stays
YOUNG="$(store_of "$BAD")"; mkdir -p "$(dirname "$YOUNG")"; echo x > "$YOUNG"
touch -t "$(date -v-15d +%Y%m%d%H%M)" "$(store_of "$OID")"; touch -t "$(date -v-13d +%Y%m%d%H%M)" "$YOUNG"
{ printf 'ACTION=prune\nROOT=%q\nAPPLY=1\nKEEP_B64=%q\nREPO=none\nCLONE=none\nLEASED=\nBUDGET_GB=0\n' "$R" "$(printf '/nowhere' | base64)"; cat "$REMOTE_DIR/agent.sh"; } | bash -s > "$ROOT_TMP/prune" 2>&1
check "prune: an object unused for 15 days goes, one of 13 days stays" bash -c "grep -q 'RC-OK pruned' '$ROOT_TMP/prune' && [ ! -e '$(store_of "$OID")' ] && [ -f '$YOUNG' ]"
mac_finish
