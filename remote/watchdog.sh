# watchdog.sh -- goes in front of every agent script (the controller puts the call's limit in seconds where the one marker below stands):
# ends this call's own process tree that long after it started, however the script blocks. A runner (bin/runner.sh) and what it started
# are left alone. Writes nothing. MQ_CALL_SEC (the caller's own timeout, the limit less the margin) lets the script know how much of the call is left before the caller gives up (agent.sh: time_left).
MQ_CALL_SEC=@@CALL@@
MQ_ME=$$
bash -c '
  mq_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do [ "$c" = "$$" ] && continue; ps -o command= -p "$c" 2>/dev/null | grep -q "bin/runner\.sh" || { mq_tree "$c"; echo "$c"; }; done; }
  trap "kill \$sp 2>/dev/null; exit 0" TERM
  sleep "$2" & sp=$!
  st="$(ps -o lstart= -p "$1" 2>/dev/null)"
  wait "$sp" || exit 0
  # the call must still be the process the watchdog was made for (a pid is reused): the same start time
  [ -n "$st" ] && [ "$(ps -o lstart= -p "$1" 2>/dev/null)" = "$st" ] || exit 0
  ids="$(mq_tree "$1")"
  kill -TERM $ids 2>/dev/null
  kill -TERM "$1" 2>/dev/null
  sleep 2
  kill -KILL $ids "$1" 2>/dev/null
' mq-watchdog "$MQ_ME" @@SEC@@ >/dev/null 2>&1 </dev/null &
MQ_DOG=$!
trap 'kill "$MQ_DOG" 2>/dev/null' EXIT
