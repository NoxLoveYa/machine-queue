# Shared by the macOS suites (test/*.test.sh source it): a temp folder and tags of this run's own, the record of every process a suite starts and their
# end by pid, the check and wait helpers, and mac_finish (the last checks: nothing the suite started outlives it). Written for bash 3.2 (macOS) and 5.x.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_DIR="$SELF_DIR/../remote"
ROOT_TMP="$(mktemp -d)"
# The markers of the commands this test starts end in $TAG, which is this run's own: two copies of the test at once (two worktrees) never see each other's processes.
TAG="$$-$RANDOM-t"
T0="$(date +%s)"      # the test began: a process of a recorded group that started later is ours
# Every process the test starts has `<pid> <start>` appended to $ROOT_TMP/pids, and its process group id to $ROOT_TMP/pgids (the test's own group left out); the end (the EXIT trap, and
# before the last check) ends them by pid AND start, never by name and never a pid that now belongs to somebody else (other sessions' processes share the names): TERM first (a stub's
# trap ends its own child), a bounded wait, then KILL; a tracked process that leads a group of its own gets the signal for its whole group. The last check (group_left) finds what a
# command left in those groups. After a run that was killed (no trap): `ps -p` each pid in that file, then end it.
pstart_of() { /usr/bin/env -u TZ LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed -E 's/^ +//; s/ +$//; s/ +/ /g'; }
pgid_of() { ps -o pgid= -p "$1" 2>/dev/null | tr -d ' '; }
MYPG="$(pgid_of $$)"
track() {
  local p s g
  for p in "$@"; do
    [ -n "$p" ] || continue; s="$(pstart_of "$p")"; [ -n "$s" ] || continue
    echo "$p $s" >> "$ROOT_TMP/pids"
    g="$(pgid_of "$p")"; [ -n "$g" ] && [ "$g" != "$MYPG" ] && echo "$g" >> "$ROOT_TMP/pgids"
  done
  return 0
}
# 0 when $1 is a process this test tracked and it is still the one it recorded (not a stranger that was given its pid)
ours() { local s; s="$(awk -v p="$1" '$1 == p { s = $0; sub(/^[0-9]+ /, "", s) } END { print s }' "$ROOT_TMP/pids" 2>/dev/null)"; [ -n "$s" ] && [ "$(pstart_of "$1")" = "$s" ]; }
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
cleanup() { reap_tracked; rm -rf "$ROOT_TMP"; }
trap cleanup EXIT
# Processes of this test's own process group that outlived it: its descendants (a leftover `sleep 300` is one) and orphans that went to launchd, never its ancestors
# (the harness that runs it), the check's own `ps` and `awk`, or processes of the harness that have a live parent of their own. Prints them; 0 = none.
strays() {
  local pg anc x
  pg="$(pgid_of $$)"; anc=" "; x=$$
  while [ -n "$x" ] && [ "$x" -gt 1 ]; do anc="$anc$x "; x="$(ps -o ppid= -p "$x" 2>/dev/null | tr -d ' ')"; done
  ps -axo pid=,ppid=,pgid=,command= 2>/dev/null | awk -v me="$$" -v pg="$pg" -v anc="$anc" -v mycmd="$(ps -o command= -p $$ 2>/dev/null)" '
    { pid[NR] = $1; ppid[NR] = $2; pgd[NR] = $3; cmd[NR] = $0; sub(/^ *[0-9]+ +[0-9]+ +[0-9]+ +/, "", cmd[NR]); n = NR }
    END {
      d[me] = 1; grew = 1
      while (grew) { grew = 0; for (i = 1; i <= n; i++) if (!(pid[i] in d) && (ppid[i] in d)) { d[pid[i]] = 1; grew = 1 } }
      for (i = 1; i <= n; i++) {
        if (pgd[i] != pg || pid[i] == me || index(anc, " " pid[i] " ")) continue
        if (cmd[i] ~ /^(\/bin\/)?ps -axo / || cmd[i] ~ /^(\/usr\/bin\/)?awk -v me/ || cmd[i] ~ /^\(.*\)$/) continue
        if (ppid[i] == me && cmd[i] == mycmd) continue
        if (ppid[i] == 1 || (pid[i] in d)) { found = 1; print pid[i] " " cmd[i] }
      }
      exit found ? 1 : 0
    }'
}
# 0 when nothing is left of this test's group, waiting (bounded) for a process that is on its way out
no_strays() { local i=0 out; while :; do out="$(strays)" && return 0; [ $i -ge 50 ] && { echo "$out" >&2; return 1; }; sleep 0.2; i=$((i + 1)); done; }
PASS=0; FAIL=0
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; fi; }
# A hook that never ends writes its own pid (`echo $$ >> <file>; exec sleep 900`: the exec keeps the pid), and is found by that pid, never by its command line: a sleep of the same length that
# another run's hook has (bash 3.2's RANDOM is the same in shells started together, so two runs drew the same length) is not ours. True when one of the pids in $1 lives.
hook_left() { local p; for p in $(cat "$1" 2>/dev/null); do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
export -f hook_left
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
wait_gone() { local i=0; while kill -0 "$1" 2>/dev/null && [ $i -lt "${2:-250}" ]; do sleep 0.2; i=$((i + 1)); done; ! kill -0 "$1" 2>/dev/null; }
wait_for() { local i=0; while ! grep -qE -- "$2" "$1" 2>/dev/null && [ $i -lt "${3:-250}" ]; do sleep 0.2; i=$((i + 1)); done; grep -qE -- "$2" "$1" 2>/dev/null; }
wait_file() { local i=0; while [ ! -e "$1" ] && [ $i -lt "${2:-250}" ]; do sleep 0.2; i=$((i + 1)); done; [ -e "$1" ]; }      # an EMPTY marker file: wait_for's pattern never matches one
has() { grep -qE -- "$2" "$1"; }
# the pid of a run's command: `child` is `<pid> <start>`
cpid() { cut -d' ' -f1 "$1" 2>/dev/null; }
lacks() { ! grep -qE -- "$2" "$1" 2>/dev/null; }
# watchdog text with its limit
dog() { sed -e "s/@@SEC@@/$1/" -e "s/@@CALL@@/${2:-$1}/" "$REMOTE_DIR/watchdog.sh"; }      # $1 = the watchdog's limit, $2 = the caller's timeout (default: the same)
g() { git -c user.name=t -c user.email=t@t "$@"; }
gone_pid() { [ -n "$1" ] && ! kill -0 "$1" 2>/dev/null; }
live_pid() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
ufig() { sed -n "s/.*[ ^]$2=\([0-9.][0-9.]*\).*/\1/p" "$1" 2>/dev/null | head -1; }      # one figure of a usage file
ubetween() { awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v != "" && v + 0 >= lo && v + 0 <= hi) }'; }

mac_finish() {
# ---- the end: nothing this test started outlives it ----
# every tracked process is ended (TERM, a bounded wait, KILL), then: no tracked pid lives, no process of this test's own process group is left (its descendants and orphans: a `sleep 300`
# of a stub runner is one), and no process names this test's own folder or markers.
reap_tracked
none_tracked() { ! tracked_alive; }
names_nothing() { ps -axo command= 2>/dev/null | awk -v a="$ROOT_TMP" -v pid="$$" -v tag="$TAG" '$0 !~ /^(\/usr\/bin\/)?awk / && (index($0, a) || index($0, tag) || (index($0, "mq-test-") && index($0, "-" pid "-"))) { f = 1; print } END { exit f ? 1 : 0 }'; }
# the commands the runner starts lead groups of their own (`set -m`), which `strays` (the test's own group) does not see: no live process may hold a group id that `track` recorded
# and have started at or after the test began (a process of that group that is older is a stranger's, a pid number that came round). Prints them; 0 = none.
group_left() {
  [ -s "$ROOT_TMP/pgids" ] || return 0
  local gl p g s t found=0
  gl="$(sort -u "$ROOT_TMP/pgids" | tr '\n' ' ')"
  /usr/bin/env -u TZ LC_ALL=C ps -axo pid=,pgid=,lstart= 2>/dev/null | awk -v gl="$gl" 'BEGIN { n = split(gl, a, " "); for (i = 1; i <= n; i++) g[a[i]] = 1 } $2 in g' > "$ROOT_TMP/groups.txt"
  while read -r p g s; do
    [ -n "$p" ] || continue
    t="$(/usr/bin/env -u TZ LC_ALL=C date -j -f '%a %b %e %T %Y' "$s" +%s 2>/dev/null)"
    if [ -n "$t" ] && [ "$t" -ge "$T0" ]; then echo "$p (group $g, started $s): $(ps -o command= -p "$p" 2>/dev/null)"; found=1; fi
  done < "$ROOT_TMP/groups.txt"
  [ "$found" = 0 ]
}
no_group_left() { local i=0 out; while :; do out="$(group_left)" && return 0; [ $i -ge 50 ] && { echo "$out" >&2; return 1; }; sleep 0.2; i=$((i + 1)); done; }
check "end: no tracked process is alive" none_tracked
check "end: no process of the test's own process group is left (no leftover sleep, no orphan)" no_strays
check "end: no process holds a process group that a tracked process led or joined (the commands' own groups)" no_group_left
check "end: no process names the test's folder or its mq-test markers" names_nothing
if ! no_strays 2>"$ROOT_TMP/strays.txt"; then echo "left over in the test's process group:"; cat "$ROOT_TMP/strays.txt"; fi
if ! no_group_left 2>"$ROOT_TMP/groups-left.txt"; then echo "left over in the commands' own groups:"; cat "$ROOT_TMP/groups-left.txt"; fi
names_nothing || true


echo "$(basename "$0" .test.sh): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
}
