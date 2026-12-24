# get.sh -- the part of `mq get` that runs ON a macOS worker (bash 3.2, LF): the same actions and lines as remote/get.ps1. Reads only.
b64() { printf %s "$1" | base64 | tr -d '\n'; }
unb64() { printf %s "$1" | base64 -D; }
fail() { echo "RC-FAIL $1"; exit 3; }

# The physical path: every symlink followed; fails when it cannot be (a broken one, or a loop).
real() {
  local p="$1" t n=0 d
  while [ -L "$p" ]; do
    n=$((n + 1)); [ "$n" -le 32 ] || return 1
    t="$(readlink "$p")"
    case "$t" in /*) p="$t" ;; *) p="${p%/*}/$t" ;; esac
  done
  [ -e "$p" ] || return 1
  if [ -d "$p" ]; then (cd -P "$p" 2>/dev/null && pwd -P); return; fi
  d="$(cd -P "${p%/*}" 2>/dev/null && pwd -P)" || return 1
  echo "$d/${p##*/}"
}
inside() { case "$1/" in "$BASE/"*) return 0 ;; esac; return 1; }
# Sets REAL to the real path of <folder>/$1 ('' when there is none); ends the call when it leaves the folder.
get_inside() {
  case "/$1/" in */../*) fail "'$1' is not a path inside the build folder" ;; esac
  case "$1" in /*) fail "'$1' is not a path inside the build folder" ;; esac
  REAL="$(real "$BASE${1:+/$1}")" || { REAL=; return; }
  inside "$REAL" || fail "'$1' is a link that leaves the build folder: nothing is copied"
}
file_entry() { echo "F|$(b64 "$1")|$(stat -f %z "$2")|$(shasum -a 256 < "$2" | cut -d' ' -f1)"; }
# Another controller with the same worktree path shares the folder's name: its files are not this one's (a marker with only a computer name is ours).
other_owner() {
  local f who=
  f="$(ls -t "$BASE"/.*-owner 2>/dev/null | head -1)"
  [ -n "$f" ] && who="$(sed -n 's/^controller=//p' "$f" | tail -1 | tr -d '\r')"
  [ -n "$who" ] || return 0
  case "$(printf %s "$who" | tr '[:upper:]' '[:lower:]')" in
    "$(printf %s "$CONTROLLER" | tr '[:upper:]' '[:lower:]')"|"$(printf %s "${CONTROLLER%%/*}" | tr '[:upper:]' '[:lower:]')") return 0 ;;
  esac
  fail "the build folder $FOLDER was last used by another controller ($who): if your run is on another machine, name it with -Machine"
}
tree() {
  local top="$1" p r t
  while IFS= read -r -d '' -u 4 p; do
    r="${p#"$top"/}"
    if [ -L "$p" ]; then
      if ! t="$(real "$p")"; then echo "N|$(b64 "skipped $r (a broken link)")"
      elif ! inside "$t"; then fail "'$r' is a link that leaves the build folder: nothing is copied"
      elif [ -d "$t" ]; then echo "N|$(b64 "not followed: $r (a link to a folder of the build folder)")"
      else file_entry "$r" "$t"; fi
    elif [ -d "$p" ]; then echo "D|$(b64 "$r")"
    elif [ -f "$p" ]; then file_entry "$r" "$p"
    fi
  done 4< <(find "$top" -mindepth 1 -print0)
}

# The folder run/$1 of this worktree used, nothing when it never got one.
run_folder() {
  local job="$1/job.sh" w
  [ -f "$job" ] || return
  w="$(sed -n "s/^JOB_WORKTREE='\(.*\)'$/\1/p" "$job" | head -1)"
  [ "$w" = "$WORKTREE" ] || return
  grep -q "^JOB_CHECKOUT='per-run'" "$job" || { echo "$WORKTREE"; return; }
  sed -n 's/^remote: per-run folder \(.*@[0-9][0-9]*\)$/\1/p' "$1/log" 2>/dev/null | head -1
}

find_run() {
  local d id folder done_ take newer="" later n f
  for id in $(ls "$ROOT/run" 2>/dev/null | sort -r); do
    d="$ROOT/run/$id"
    [ -d "$d" ] || continue
    folder="$(run_folder "$d")"
    done_=; [ -f "$d/exit" ] && done_=1
    take=
    if [ -n "$RUN_ID" ]; then [ "$id" = "$RUN_ID" ] && take=1; else [ -n "$done_" ] && [ ! -f "$d/infra" ] && take=1; fi
    if [ -n "$take" ]; then
      [ -n "$done_" ] || fail "run $RUN_ID has not finished"
      if [ -z "$folder" ]; then [ -n "$RUN_ID" ] && fail "run $RUN_ID is not a run of this worktree that had a build folder"; continue; fi
      later=
      for n in $newer; do [ "${n#*:}" = "$folder" ] && later="${n%%:*}"; done
      echo "RUN|$id|$(b64 "$folder")|$later"
      return
    fi
    [ -n "$folder" ] && newer="$newer $id:$folder"
  done
}

main() {
  local path n rb offset length rel f
  case "$ACTION" in
    find) find_run ;;
    list|read)
      case "$FOLDER" in */*|''|.|..) fail "'$FOLDER' is not a folder of this worktree" ;; "$WORKTREE"|"$WORKTREE"@[0-9]*) ;; *) fail "'$FOLDER' is not a folder of this worktree" ;; esac
      [ -d "$ROOT/wt/$FOLDER" ] && [ ! -L "$ROOT/wt/$FOLDER" ] || fail 'the build folder was cleaned already'
      BASE="$(real "$ROOT/wt/$FOLDER")" || fail 'the build folder cannot be read'
      other_owner
      path="$(unb64 "$PATH_B64")"
      if [ "$ACTION" = list ]; then
        get_inside "$path"
        [ -n "$REAL" ] || fail "'$path' is not in the build folder $FOLDER"
        if [ -d "$REAL" ]; then echo 'KIND|dir'; tree "$REAL"; else echo 'KIND|file'; file_entry '' "$REAL"; fi
      else
        n=0
        while IFS='|' read -r -u 3 rb offset length; do
          [ -n "$offset" ] || continue
          rel="$(unb64 "$rb")"
          get_inside "$path${rel:+/$rel}"
          [ -n "$REAL" ] || fail "'$rel' is gone: it changed while it was copied"
          printf 'C|%s|' "$n"
          tail -c "+$((offset + 1))" "$REAL" | head -c "$length" | base64 | tr -d '\n'
          echo
          n=$((n + 1))
        done 3<<EOF
$(unb64 "$ITEMS_B64")
EOF
      fi ;;
    *) fail "unknown action '$ACTION'" ;;
  esac
  echo 'RC-OK'
}
main < /dev/null
exit $?
