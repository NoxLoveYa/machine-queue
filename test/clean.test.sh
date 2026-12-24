#!/bin/bash
# Tests of the macOS worker's side of `mq clean`, `mq tool` and `mq get` (remote/clean.sh, remote/get.sh; docs/clean.md) on real folders in a root of this
# run's own, with stubs in place of brew, cargo and npm. The rules that decide WHY a thing goes are the controller's (test/clean.test.ps1); here: what is
# listed, what each delete refuses, links, locks, tools and reading files back. No network. Run: bash test/clean.test.sh (macOS; test/run.sh).
SELF="$(cd "$(dirname "$0")" && pwd)"
REMOTE="$SELF/../remote"
TMP="$(mktemp -d)"; TMP="$(cd "$TMP" && pwd -P)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
ROOT="$TMP/build root"; OUT="$TMP/outside"; STUBS="$TMP/stubs"
pass=0; failn=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { failn=$((failn + 1)); echo "FAIL - $1${2:+: $2}"; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
has() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3" "no '$2' in: $(printf %s "$1" | head -c 600)" ;; esac; }
b64() { printf %s "$1" | base64 | tr -d '\n'; }
unb64() { printf %s "$1" | base64 -D; }
q() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }

# the script a call sends, as lib/clean.ps1 builds it: variables, the functions of agent.sh the header names, the script
functions() {
  local n
  for n in $(sed -n 's/^# agent\.sh functions: //p' "$REMOTE/clean.sh"); do
    awk -v n="$n" 'index($0, n "() {") == 1 { p = 1; f = 1; print; if ($0 ~ /\}[ \t]*(#.*)?$/) p = 0; next } p { print; if ($0 ~ /^\}/) p = 0 } END { if (!f) exit 1 }' "$REMOTE/agent.sh" ||
      { echo "echo 'RC-FAIL agent.sh has no function $n'; exit 9"; return; }
  done
}
call() {      # call <script> NAME=value ...
  local script="$1" v; shift
  { echo "ROOT=$(q "$ROOT")"
    for v in "$@"; do echo "${v%%=*}=$(q "${v#*=}")"; done
    echo "JOB_TEST_PATH_FRONT=$(q "$STUBS")"
    [ "$script" = clean ] && functions
    cat "$REMOTE/$script.sh"
    echo '# end'
  } | /bin/bash -s
}
# the line of the scan for <kind> <name>: `E|kind|b64name|bytes|used|state|b64extra`
line_of() { printf '%s\n' "$1" | grep "^E|$2|$(b64 "$3")|" | head -1; }
used_of() { line_of "$1" "$2" "$3" | cut -d'|' -f5; }
state_of() { line_of "$1" "$2" "$3" | cut -d'|' -f6; }
# delete <scan> <kind> <name> [LEASED=...] -> the result word
delete() {
  local scan="$1" kind="$2" name="$3" items; shift 3
  items="$kind|$(b64 "$name")|$(used_of "$scan" "$kind" "$name")"
  call clean ACTION=delete LEASED= BUDGET_SEC=600 "ITEMS_B64=$(b64 "$items")" "$@" | sed -n 's/^D|[a-z]*|[^|]*|//p'
}
old() { find "$1" -exec touch -h -t 202001010000 {} +; }
mkdir -p "$ROOT/repo.git"; echo 'ref: refs/heads/main' > "$ROOT/repo.git/HEAD"      # (a build root of ours: only there are tmp/ and cache/ cleaned)
wt() {      # wt <name> <controller path|''>
  local d="$ROOT/wt/$1"
  mkdir -p "$d/.git" "$d/out dir"; echo i > "$d/.git/index"; echo built > "$d/out dir/app.bin"
  [ -z "$2" ] || printf 'repo=abc\npath=%s\nclone=c\nname=%s\n' "$2" "$1" > "$d/.mq-owner"
}

mkdir -p "$ROOT/wt" "$OUT" "$STUBS/state"
echo 'keep me' > "$OUT/precious.txt"
wt 'gone one-11' 'C:\src\gone'
ln -s "$OUT" "$ROOT/wt/gone one-11/out dir/to outside"
mkdir -p "$ROOT/wt/gone one-11/mod"; echo ro > "$ROOT/wt/gone one-11/mod/f"; chmod 500 "$ROOT/wt/gone one-11/mod"
wt 'locked-22' 'C:\src\gone'
wt 'used-33' 'C:\src\gone'; old "$ROOT/wt/used-33"
wt 'foreign-44' ''
ln -s "$OUT" "$ROOT/wt/linked-55"
mkdir -p "$ROOT/lock/locked-22" "$ROOT/wt/.trash-1" "$ROOT/tmp/old job" "$ROOT/run/20260101-000000-aaaa" "$ROOT/cache/pip" "$ROOT/cache/other"
sleep 120 & HOLDER=$!
echo "$HOLDER $(/usr/bin/env -u TZ LC_ALL=C ps -o lstart= -p $HOLDER | sed -E 's/^ +//; s/ +$//; s/ +/ /g')" > "$ROOT/lock/locked-22/pid"
echo x > "$ROOT/wt/.trash-1/left"; echo x > "$ROOT/tmp/old job/a b"; old "$ROOT/tmp/old job"
echo x > "$ROOT/run/20260101-000000-aaaa/log"; echo x > "$ROOT/cache/pip/f"
ln -s "$OUT" "$ROOT/cache/npm"

scan="$(call clean ACTION=scan LEASED=)"
has "$scan" 'RC-OK' 'scan: ends well'
has "$scan" 'NOW|' 'scan: the worker clock'
has "$scan" 'FREE|' 'scan: free disk'
check 'scan: a worktree folder, with a space in its name' test -n "$(line_of "$scan" wt 'gone one-11')"
has "$(unb64 "$(line_of "$scan" wt 'gone one-11' | cut -d'|' -f7)")" 'path=C:\src\gone' 'scan: its owner marker'
check 'scan: a live lock' test "$(state_of "$scan" wt locked-22)" = locked
check 'scan: a symlink as an entry' test "$(state_of "$scan" wt linked-55)" = link
check 'scan: a symlinked cache' test "$(state_of "$scan" cache npm)" = link
check 'scan: a foreign folder has no marker text' test -z "$(line_of "$scan" wt foreign-44 | cut -d'|' -f7)"
check 'scan: a cache that is not ours is not listed' test -z "$(line_of "$scan" cache other)"
check 'scan: changes nothing' test -d "$ROOT/wt/.trash-1" -a -d "$ROOT/tmp/old job"

check 'delete: a locked folder' test "$(delete "$scan" wt locked-22)" = locked
check 'delete: a leased folder' test "$(delete "$scan" wt 'gone one-11' 'LEASED=gone one-11')" = locked
check 'delete: a folder without a marker' test "$(delete "$scan" wt foreign-44)" = refused
check 'delete: a symlink' test "$(delete "$scan" wt linked-55)" = refused
check 'delete: a symlinked cache' test "$(delete "$scan" cache npm)" = refused
for name in .. . '../outside' ''; do
  r="$(call clean ACTION=delete LEASED= BUDGET_SEC=600 "ITEMS_B64=$(b64 "wt|$(b64 "$name")|0")" | sed -n 's/^D|[a-z]*|[^|]*|//p')"
  check "delete: the name '$name' is refused" test "$r" = refused
done
touch "$ROOT/wt/used-33/.git/index"
check 'delete: used since the scan' test "$(delete "$scan" wt used-33)" = changed
check 'delete: nothing of these went' test -d "$ROOT/wt/locked-22" -a -d "$ROOT/wt/gone one-11" -a -d "$ROOT/wt/foreign-44" -a -L "$ROOT/wt/linked-55" -a -d "$ROOT/wt/used-33"
check 'delete: a cache while a job runs' test "$(delete "$scan" cache pip)" = busy
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
check 'delete: the gone folder, read-only files inside and all' test "$(delete "$scan" wt 'gone one-11')" = deleted
check 'delete: and it is gone' test ! -e "$ROOT/wt/gone one-11"
check 'delete: trash' test "$(delete "$scan" trash .trash-1)" = deleted
( cd "$ROOT/tmp/old job" && exec sleep 120 ) & HOLDER=$!
check 'delete: scratch a process still works in' test "$(delete "$scan" tmp 'old job')" = busy
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
check 'delete: scratch' test "$(delete "$scan" tmp 'old job')" = deleted
check 'delete: a run folder' test "$(delete "$scan" run 20260101-000000-aaaa)" = deleted
check 'delete: a cache, no job running' test "$(delete "$scan" cache pip)" = deleted
check 'delete: again is gone' test "$(delete "$scan" cache pip)" = gone
check 'delete: nothing behind a symlink was touched' test "$(cat "$OUT/precious.txt")" = 'keep me'
check 'delete: no trash left' test -z "$(ls -d "$ROOT/wt"/.trash-* 2>/dev/null)"

real="$ROOT"
for bad_root in '' / "$HOME" "$(dirname "$HOME")" mq-build "$(dirname "$HOME")/Shared" /usr/local /tmp /Volumes; do
  ROOT="$bad_root"
  has "$(call clean ACTION=scan LEASED=)" 'RC-FAIL build root' "refused root: '$bad_root'"
done
ln -s "$real" "$TMP/root link"; ROOT="$TMP/root link"
has "$(call clean ACTION=scan LEASED=)" 'RC-FAIL build root' 'refused root: a symlink'
ROOT="$real"

# a root no run made into a build root (no repo.git): its tmp/ and cache/ are somebody else's; run/ only holds run ids
ROOT="$TMP/plain"; mkdir -p "$ROOT/tmp/theirs" "$ROOT/cache/pip" "$ROOT/run/notes"
plain="$(call clean ACTION=scan LEASED=)"
check 'no repo.git: tmp and cache are not listed' test -z "$(line_of "$plain" tmp theirs)$(line_of "$plain" cache pip)"
check 'no repo.git: tmp is refused' test "$(delete "$plain" tmp theirs)" = refused
check 'no repo.git: cache is refused' test "$(delete "$plain" cache pip)" = refused
check 'a run folder that is no run id is refused' test "$(delete "$plain" run notes)" = refused
check 'all three are still there' test -d "$ROOT/tmp/theirs" -a -d "$ROOT/cache/pip" -a -d "$ROOT/run/notes"
ROOT="$real"

# ---- tools: brew, cargo and npm are stubs; a package is a file in state/ ----
cat > "$STUBS/brew" <<'EOF'
#!/bin/bash
S="$(dirname "$0")/state"
echo "brew $*" >> "$S/../calls"
case "$1" in
  shellenv) exit 0 ;;
  list) [ -f "$S/../fail-brew" ] && exit 1
        if [ "$3" = -1 ]; then ls "$S" | sed -n 's/^brew\.//p'; elif [ -n "$4" ]; then [ -f "$S/brew.$4" ] || exit 1; echo "$4 1.0"; fi ;;
  # (`app` brings `libapp`, which nothing else needs)
  install) : > "$S/brew.$3"; [ "$3" = app ] && : > "$S/brew.libapp"; printf '#!/bin/sh\n' > "$S/../$3-cli"; chmod +x "$S/../$3-cli"; [ "$3" = half ] && exit 1 ;;
  uninstall) rm -f "$S/brew.$3" ;;
  autoremove) [ "$2" = --dry-run ] || exit 9; [ -f "$S/brew.app" ] || { [ -f "$S/brew.libapp" ] && echo libapp; [ -f "$S/brew.orphan" ] && echo orphan; } ;;
esac
exit 0
EOF
cat > "$STUBS/npm" <<'EOF'
#!/bin/bash
S="$(dirname "$0")/state"; for n; do :; done
key="$S/npm.$(printf %s "$n" | tr / '~')"
case "$1" in
  ls)
    [ -f "$S/../fail-npm" ] && { echo '{ "error": { "code": "EACCES" } }'; exit 1; }
    deps="$(ls "$S" | sed -n 's/^npm\.//p' | tr '~' / | sed 's/.*/"&": { "version": "1.0.0" }/' | paste -sd, -)"
    echo "{ \"name\": \"lib\", \"dependencies\": { $deps } }" ;;
  install) : > "$key" ;;
  uninstall) rm -f "$key" ;;
esac
EOF
chmod +x "$STUBS/brew" "$STUBS/npm"
# a dependency that was unneeded before mq: it is never ours to remove
: > "$STUBS/state/brew.orphan"
tool() { call clean ACTION=tool-add LEASED= MANAGER="$1" NAME="$2"; }
has "$(tool brew app)" 'RC-OK installed' 'tool add: installs'
check 'tool add: records it and its dependency' test -f "$ROOT/tools/brew.app" -a -f "$ROOT/tools/dep.brew.libapp" -a ! -f "$ROOT/tools/dep.brew.orphan"
has "$(cat "$ROOT/tools/brew.app")" 'bin=app-cli' 'tool add: with the program it brought'
has "$(tool brew orphan)" 'RC-OK present' 'tool add: a tool that was there'
check 'tool add: is not recorded' test ! -f "$ROOT/tools/brew.orphan"
has "$(tool brew app)" 'RC-OK renewed' 'tool add again: renews'
has "$(tool npm '@app/alice')" 'RC-OK installed' 'tool add: a scoped npm name'
# a manager that cannot say is no "not installed"
for m in brew npm; do
  : > "$STUBS/fail-$m"
  has "$(tool $m unsure)" "RC-FAIL $m could not say whether unsure is installed" "tool add: $m cannot list: an error"
  check "tool add: $m cannot list: no install, no record" test ! -f "$STUBS/state/$m.unsure" -a ! -f "$ROOT/tools/$m.unsure"
  rm "$STUBS/fail-$m"
done
has "$(tool brew half)" 'RC-FAIL brew could not install half' 'tool add: an install that exits with an error'
check 'tool add: leaves no record, even when the package is there' test ! -f "$ROOT/tools/brew.half"
rm -f "$STUBS/state/brew.half"
has "$(tool npm '--prefix=x')" 'RC-FAIL' 'tool add: a switch as a name is refused'
has "$(tool winget x)" 'RC-FAIL' 'tool add: winget is not on macOS'
scan="$(call clean ACTION=tools LEASED=)"
check 'tools: lists what mq installed, not the dependencies' test "$(printf '%s\n' "$scan" | grep -c '^E|tool|')" = 2
check 'tool remove: not while a lease is held' test "$(delete "$scan" tool brew.app LEASED=x)" = busy
: > "$STUBS/fail-brew"
has "$(delete "$scan" tool brew.app)" 'failed: brew could not say' 'tool remove: a manager that cannot say: failed'
check 'tool remove: and keeps the records' test -f "$ROOT/tools/brew.app" -a -f "$ROOT/tools/dep.brew.libapp" -a -f "$STUBS/state/brew.app"
rm "$STUBS/fail-brew"
check 'tool remove' test "$(delete "$scan" tool brew.app)" = deleted
check 'tool remove: the package, its dependency and the records' test ! -f "$STUBS/state/brew.app" -a ! -f "$STUBS/state/brew.libapp" -a ! -f "$ROOT/tools/brew.app" -a ! -f "$ROOT/tools/dep.brew.libapp"
check 'tool remove: never what was there before' test -f "$STUBS/state/brew.orphan"
check 'tool remove: npm' test "$(delete "$scan" tool 'npm.@app~alice')" = deleted
check 'tool remove: brew autoremove only ever asked' test -z "$(grep '^brew autoremove$' "$STUBS/calls")"

# ---- get ----
wt 'mine-77' 'C:\src\mine'
W="$ROOT/wt/mine-77"; echo 'two words' > "$W/out dir/b c.txt"; : > "$W/out dir/empty"
mkdir -p "$ROOT/run/20260201-000000-aaaa"
printf "JOB_RUN='20260201-000000-aaaa'\nJOB_WORKTREE='mine-77'\nJOB_CHECKOUT='shared'\n" > "$ROOT/run/20260201-000000-aaaa/job.sh"
echo 0 > "$ROOT/run/20260201-000000-aaaa/exit"
mkdir -p "$ROOT/run/20260202-000000-bbbb"
printf "JOB_WORKTREE='mine-77'\nJOB_CHECKOUT='per-run'\n" > "$ROOT/run/20260202-000000-bbbb/job.sh"
echo 'remote: per-run folder mine-77@2' > "$ROOT/run/20260202-000000-bbbb/log"
get() { call get WORKTREE=mine-77 CONTROLLER=PC/me "$@"; }
r="$(get ACTION=find RUN_ID=)"
has "$r" "RUN|20260201-000000-aaaa|$(b64 mine-77)|" 'get: the last finished run (one still running is passed over)'
echo 0 > "$ROOT/run/20260202-000000-bbbb/exit"
has "$(get ACTION=find RUN_ID=)" "RUN|20260202-000000-bbbb|$(b64 'mine-77@2')|" 'get: a per-run folder, from the log'
has "$(get ACTION=find RUN_ID=20260201-000000-aaaa)" "RUN|20260201-000000-aaaa|$(b64 mine-77)|" 'get: a named run'
files() { get ACTION="$1" FOLDER=mine-77 "PATH_B64=$(b64 "$2")" "${@:3}"; }
r="$(files list 'out dir')"
has "$r" 'KIND|dir' 'get list: a folder'
has "$r" "F|$(b64 'b c.txt')|10|$(printf 'two words\n' | shasum -a 256 | cut -d' ' -f1)" 'get list: size and SHA-256'
has "$r" "F|$(b64 empty)|0|" 'get list: an empty file'
has "$(files read 'out dir' "ITEMS_B64=$(b64 "$(b64 'b c.txt')|4|5")")" "C|0|$(b64 words)" 'get read: a piece of a file'
for p in '../x' '/etc/hosts'; do has "$(files list "$p")" 'not a path inside' "get: '$p' is refused"; done
ln -s "$OUT" "$W/out dir/away"; ln -s "$OUT/precious.txt" "$W/out dir/leak"
has "$(files list 'out dir')" 'link that leaves the build folder' 'get: a folder holding a link out'
has "$(files list 'out dir/away/precious.txt')" 'link that leaves the build folder' 'get: through a link out'
has "$(files list 'out dir/leak')" 'link that leaves the build folder' 'get: a link to a file outside'
has "$(files read 'out dir' "ITEMS_B64=$(b64 "$(b64 leak)|0|5")")" 'link that leaves the build folder' 'get read: checks again'
rm "$W/out dir/away" "$W/out dir/leak"; mkdir "$W/out dir/sub"; ln -s sub "$W/out dir/inner"
has "$(files list 'out dir')" "N|$(b64 'not followed: inner (a link to a folder of the build folder)')" 'get: a link inside is named, not followed'
has "$(get ACTION=list FOLDER=used-33 "PATH_B64=$(b64 x)")" 'not a folder of this worktree' 'get: another worktree'
for who in OTHERPC/me other; do
  echo "controller=$who" > "$ROOT/wt/mine-77/.mq-owner"
  has "$(get ACTION=list FOLDER=mine-77 "PATH_B64=$(b64 x)")" "another controller ($who)" "get: the build folder of $who is refused"
done
for who in pc/ME pc; do
  echo "controller=$who" > "$ROOT/wt/mine-77/.mq-owner"
  has "$(get ACTION=list FOLDER=mine-77 "PATH_B64=$(b64 x)")" 'is not in the build folder' "get: the marker $who is ours"
done
rm -f "$ROOT/wt/mine-77/.mq-owner"
rm -rf "$W"
has "$(files list 'out dir')" 'the build folder was cleaned already' 'get: a cleaned folder'

echo "RESULT passed=$pass failed=$failn"
[ "$failn" -eq 0 ]
