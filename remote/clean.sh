# clean.sh -- the part of `mq clean` and `mq tool` that runs ON a macOS worker (bash 3.2, LF): the same actions, lines and rules as remote/clean.ps1
# (docs/clean.md). lib/clean.ps1 sends a prelude, the functions of agent.sh named below (the locks and the worktree delete, the same as the prune's)
# and this text over `bash -s`: everything runs inside `main </dev/null`, so nothing can read the rest of the script from stdin.
# agent.sh functions: small lps pstart owner_alive take_lock delete_worktree
renice -n 10 -p $$ > /dev/null 2>&1
command -v taskpolicy > /dev/null 2>&1 && taskpolicy -b -p $$ > /dev/null 2>&1      # background CPU and disk I/O
[ -z "$TEST_CLEAN_NICE_FILE" ] || lps -o nice= -p $$ | tr -d ' ' > "$TEST_CLEAN_NICE_FILE"      # test hook
eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"
PATH="$PATH:/usr/local/bin:$HOME/.cargo/bin:/usr/sbin"      # (lsof)
OLD_IFS="$IFS"; IFS=:
for d in $PATH_APPEND; do case "$d" in "~/"*) d="$HOME/${d:2}" ;; esac; [ -n "$d" ] && PATH="$PATH:$d"; done
IFS="$OLD_IFS"
[ -z "$JOB_TEST_PATH_FRONT" ] || PATH="$JOB_TEST_PATH_FRONT:$PATH"      # test hook: stubs of brew, cargo, npm
# (no auto-update, no upgrade of what is there, and above all no `autoremove` of its own: it would remove packages that were never ours)
export PATH NONINTERACTIVE=1 HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_AUTOREMOVE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1

b64() { printf %s "$1" | base64 | tr -d '\n'; }
mtime() { stat -f %m "$1" 2>/dev/null || echo 0; }
entry() { echo "E|$1|$(b64 "$2")|$3|$4|$5|$(b64 "$6")"; }      # kind name bytes last-use state extra
size_of() { local k; k="$(du -sk "$1" 2>/dev/null | awk '{print $1}')"; echo $(( ${k:-0} * 1024 )); }
# the newest write time in a tree; neither find nor stat follows a symlink
newest() { local t; t="$(find "$1" -exec stat -f %m {} + 2>/dev/null | sort -n | tail -1)"; echo "${t:-0}"; }
last_use() { stat -f %m "$1/.git/index" 2>/dev/null || mtime "$1"; }
children() { [ -d "$1" ] && [ ! -L "$1" ] && find "$1" -mindepth 1 -maxdepth 1 -print0 2>/dev/null; }
free_bytes() { local p="$ROOT" k; [ -d "$p" ] || p="$HOME"; k="$(df -k "$p" 2>/dev/null | awk 'NR==2 {print $4}')"; echo $(( ${k:-0} * 1024 )); }

# Why nothing under $ROOT may be touched, nothing when it may.
refusal() {
  local r h
  [ -n "$ROOT" ] || { echo 'it is empty'; return; }
  case "$ROOT" in /*) ;; *) echo 'it is not an absolute path'; return ;; esac
  [ -L "${ROOT%/}" ] && { echo 'it is a symlink'; return; }
  if [ -d "$ROOT" ]; then r="$(cd "$ROOT" && pwd -P)"; else r="${ROOT%/}"; fi
  [ -n "$r" ] || r=/
  h="$(cd "$HOME" 2>/dev/null && pwd -P)"
  case "$h/" in "${r%/}/"*) echo 'it is a home folder or holds one'; return ;; esac
  [ "$(dirname "$r")" != /Users ] || { echo 'it is a folder directly under the users folder'; return; }
  case "$r" in
    /|/Users|/Volumes|/private|/private/var|/private/tmp|/private/etc|/Library|/Applications|/opt|/bin|/sbin|/System|/System/*|/usr|/usr/*) echo 'it is a system folder' ;;
    /Volumes/*/*) ;;
    /Volumes/*) echo 'it is a volume root' ;;
  esac
}

read_locks() {
  local l
  LOCKED=",$LEASED,"
  for l in "$ROOT"/lock/*; do
    [ -d "$l" ] || continue
    case "$l" in *.stale.*) continue ;; esac
    owner_alive "$(small "$l/pid")" && LOCKED="$LOCKED${l##*/},"
  done
}
# tmp/ and cache/ are only cleaned where a run made this a build root (its repo.git): a `Root` set to some other folder keeps them.
build_root() { [ -f "$ROOT/repo.git/HEAD" ]; }
# a per-run folder `<name>@<n>` is held with its worktree `<name>` too
is_locked() { case "$LOCKED" in *",$1,"*|*",${1%@*},"*) return 0 ;; esac; return 1; }

tool_entries() {
  local f n
  [ -L "$ROOT/tools" ] && return
  for f in "$ROOT"/tools/*; do
    n="${f##*/}"
    case "$n" in brew.*|cargo.*|npm.*|winget.*) [ -f "$f" ] && entry tool "$n" 0 "$(mtime "$f")" '' '' ;; esac
  done
}

scan() {
  local p n st text mk sub
  read_locks
  children "$ROOT/wt" | while IFS= read -r -d '' p; do
    n="${p##*/}"
    case "$n" in .trash-*) entry trash "$n" "$(size_of "$p")" 0 '' ''; continue ;; esac
    if [ -L "$p" ]; then entry wt "$n" 0 "$(mtime "$p")" link ''; continue; fi
    [ -d "$p" ] || continue
    # the owner marker of whatever prefix (the newest: the runner writes it after every checkout)
    mk="$(ls -t "$p"/.*-owner 2>/dev/null | head -1)"
    text=; [ -n "$mk" ] && text="$(cat "$mk" 2>/dev/null)"
    st=; is_locked "$n" && st=locked
    entry wt "$n" "$(size_of "$p")" "$(last_use "$p")" "$st" "$text"
  done
  for sub in tmp run; do
    [ "$sub" = tmp ] && ! build_root && continue
    children "$ROOT/$sub" | while IFS= read -r -d '' p; do
      n="${p##*/}"
      if [ -L "$p" ]; then entry "$sub" "$n" 0 "$(mtime "$p")" link ''; continue; fi
      st=; [ "$sub" = run ] && owner_alive "$(small "$p/pid")" && st=locked
      entry "$sub" "$n" "$(size_of "$p")" "$(newest "$p")" "$st" ''
    done
  done
  for n in npm pip go-build go-mod uv bun; do
    p="$ROOT/cache/$n"
    { [ -L "$ROOT/cache" ] || ! build_root; } && break
    if [ -L "$p" ]; then entry cache "$n" 0 "$(mtime "$p")" link ''; continue; fi
    [ -d "$p" ] && entry cache "$n" "$(size_of "$p")" "$(newest "$p")" '' ''
  done
  tool_entries
}

# chmod first: go's module cache is read-only, and `rm -rf` cannot empty a read-only folder
remove_trash() { [ -e "$1" ] || return 0; chmod -R u+w "$1" 2>/dev/null; rm -rf "$1"; }
# renamed into wt/.trash-* first, then removed: a half-done delete never leaves a folder that looks whole
move_to_trash() { mkdir -p "$ROOT/wt"; if mv "$1" "$TRASHED" 2>/dev/null; then echo deleted; else echo failed; fi; }

# Runs "$@" while every slot of the machine is held, so no job runs and none starts: `busy` when one runs or a lease is held.
while_idle() {
  local i d t held= busy=
  [ -z "$LEASED" ] || { echo busy; return; }
  mkdir -p "$ROOT/slot" "$ROOT/lock"
  # (all 64 whatever MaxJobs this controller has: a controller with more must not start a job meanwhile)
  i=1
  while [ "$i" -le 64 ]; do
    if take_lock "$ROOT/slot/$i"; then held="$held $i"; else busy=1; break; fi
    i=$((i + 1))
  done
  if [ -z "$busy" ]; then
    for d in "$ROOT"/lock/* "$ROOT"/slot/*; do
      [ -d "$d" ] || continue
      case "$d" in *.stale.*) continue ;; esac
      t="$(small "$d/pid")"
      [ "$t" != "$PME" ] && owner_alive "$t" && busy=1
    done
  fi
  if [ -n "$busy" ]; then echo busy; else "$@"; fi
  for i in $held; do [ "$(cat "$ROOT/slot/$i/pid" 2>/dev/null)" = "$PME" ] && rm -rf "$ROOT/slot/$i"; done
}

# ---- tools ----
name_ok() {
  case "$1" in *$'\n'*) return 1 ;; esac
  printf '%s\n' "$1" | grep -qE '^(@[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*|[A-Za-z0-9][A-Za-z0-9._+@-]{0,127})$'
}
manager_ok() { case "$1" in brew|cargo|npm) command -v "$1" > /dev/null 2>&1 ;; *) return 1 ;; esac; }
# 0 installed, 1 not installed, 2 the manager cannot say: an error read as "not installed" would record, or forget, a tool of the user's.
installed() {
  local out rc
  case "$1" in
    brew)
      [ -n "$(brew list --formula --versions "$2" 2>/dev/null)" ] && return 0      # (by name: an alias resolves; a missing one exits 1 too)
      brew list --formula --versions > /dev/null 2>&1 && return 1 ;;
    cargo)
      if out="$(cargo install --list 2>/dev/null)"; then printf '%s\n' "$out" | awk -v n="$2" '$1 == n && $2 ~ /^v/ {f = 1} END {exit !f}'; return; fi ;;
    npm)
      npm ls -g --depth=0 --json 2>/dev/null | node -e 'let j; try { j = JSON.parse(require("fs").readFileSync(0, "utf8")) } catch (e) { process.exit(2) } process.exit(j.error ? 2 : Object.prototype.hasOwnProperty.call(j.dependencies || {}, process.argv[1]) ? 0 : 1)' -- "$2" 2>/dev/null
      rc=$?; [ "$rc" -le 1 ] && return "$rc" ;;
  esac
  return 2
}
programs() { local IFS=: d; for d in $PATH; do ls -1 "$d" 2>/dev/null; done | sort -u; }
formulae() { local o; o="$(brew list --formula -1 2>/dev/null)" || return 1; printf '%s\n' "$o" | sed '/^$/d' | sort; }

add_tool() {
  local file before fb log rc canon dep bins
  manager_ok "$MANAGER" || { echo "RC-FAIL $MANAGER was not found on this machine"; exit 3; }
  name_ok "$NAME" || { echo 'RC-FAIL bad package name'; exit 3; }
  file="$ROOT/tools/$MANAGER.$(printf %s "$NAME" | tr / '~')"
  installed "$MANAGER" "$NAME"
  case $? in
    0) if [ -f "$file" ]; then touch "$file"; echo 'RC-OK renewed'; else echo 'RC-OK present'; fi
       return ;;
    1) ;;
    *) echo "RC-FAIL $MANAGER could not say whether $NAME is installed"; exit 3 ;;
  esac
  before="$(mktemp)"; fb="$(mktemp)"; log="$(mktemp)"
  programs > "$before"
  # (without the list from before, every formula of the user's would be recorded as brought by this install)
  if [ "$MANAGER" = brew ] && ! formulae > "$fb"; then echo 'RC-FAIL brew could not list its formulae'; rm -f "$before" "$fb" "$log"; exit 3; fi
  case "$MANAGER" in
    brew) brew install --formula "$NAME" > "$log" 2>&1 ;;
    cargo) cargo install "$NAME" > "$log" 2>&1 ;;
    npm) npm install -g "$NAME" > "$log" 2>&1 ;;
  esac
  rc=$?
  mkdir -p "$ROOT/tools"
  # what brew installed for it, recorded first (also when the install then failed half way)
  if [ "$MANAGER" = brew ]; then
    canon="$(brew list --formula --versions "$NAME" 2>/dev/null | awk 'NR==1 {print $1}')"
    formulae | comm -13 "$fb" - | while read -r dep; do
      [ -n "$dep" ] && [ "$dep" != "$NAME" ] && [ "$dep" != "$canon" ] && : > "$ROOT/tools/dep.brew.$dep"
    done
  fi
  if [ "$rc" = 0 ] && installed "$MANAGER" "$NAME"; then
    bins="$(programs | comm -13 "$before" -)"
    [ -n "$bins" ] || bins="${NAME##*/}"
    printf '%s\n' "$bins" | sed 's/^/bin=/' > "$file"
    echo 'RC-OK installed'
    rm -f "$before" "$fb" "$log"
  else
    echo "RC-FAIL $MANAGER could not install $NAME (exit $rc): $(tail -3 "$log" | tr '\n|' '  ')"
    rm -f "$before" "$fb" "$log"
    exit 3
  fi
}
# Removes the dependencies we recorded that brew now calls unneeded; one removal can free the next, so until nothing changes.
sweep_brew_deps() {
  local f p unneeded did
  while :; do
    unneeded="$(brew autoremove --dry-run 2>/dev/null)"; did=
    for f in "$ROOT"/tools/dep.brew.*; do
      [ -f "$f" ] || continue
      p="${f##*/dep.brew.}"
      installed brew "$p"
      case $? in 0) ;; 1) rm -f "$f"; continue ;; *) continue ;; esac
      printf '%s\n' "$unneeded" | grep -qxF -- "$p" || continue
      brew uninstall --formula "$p" > /dev/null 2>&1 && { rm -f "$f"; did=1; }
    done
    [ -n "$did" ] || break
  done
}
# deleted, gone (not installed any more: only the record goes) or failed
remove_tool() {
  local leaf="${1##*/}" m n res=gone
  m="${leaf%%.*}"; n="$(printf %s "${leaf#*.}" | tr '~' /)"
  name_ok "$n" || { echo refused; return; }
  manager_ok "$m" || { echo "failed: $m was not found"; return; }
  installed "$m" "$n"
  case $? in
    0)
      case "$m" in
        brew) brew uninstall --formula "$n" > /dev/null 2>&1 ;;
        cargo) cargo uninstall "$n" > /dev/null 2>&1 ;;
        npm) npm uninstall -g "$n" > /dev/null 2>&1 ;;
      esac
      installed "$m" "$n"
      [ $? = 1 ] || { echo failed; return; }
      res=deleted ;;
    1) ;;
    *) echo "failed: $m could not say whether $n is installed"; return ;;
  esac
  rm -f "$1"
  [ "$m" = brew ] && sweep_brew_deps
  echo "$res"
}

# ---- delete ----
# Deletes one listed thing after checking again what protects it: deleted, gone, locked, busy, changed (used since the scan), refused or failed.
remove_listed() {
  local kind="$1" name="$2" seen="$3" sub p res rc
  case "$name" in ''|.|..|*/*) echo refused; return ;; esac
  case "$kind" in wt|trash) sub=wt ;; tmp|run|cache) sub="$kind" ;; tool) sub=tools ;; *) echo refused; return ;; esac
  [ -L "$ROOT/$sub" ] && { echo refused; return; }
  p="$ROOT/$sub/$name"
  [ -L "$p" ] && { echo refused; return; }
  [ -e "$p" ] || { echo gone; return; }
  case "$kind" in tmp|cache) build_root || { echo refused; return; } ;; esac
  [ "$kind" != run ] || printf '%s\n' "$name" | grep -qE '^[0-9]{8}-[0-9]{6}-([0-9a-f]{4}|[0-9a-f]{8})$' || { echo refused; return; }
  TRASHED="$ROOT/wt/.trash-$$-$RANDOM"
  case "$kind" in
    trash)
      case "$name" in .trash-*) remove_trash "$p"; echo deleted ;; *) echo refused ;; esac
      return ;;
    wt)
      read_locks
      is_locked "$name" && { echo locked; return; }
      ls "$p"/.*-owner > /dev/null 2>&1 || { echo refused; return; }
      [ "$(last_use "$p")" = "$seen" ] || { echo changed; return; }
      delete_worktree "$name" 2>/dev/null; rc=$?
      # (its own `rm -rf` cannot empty a read-only folder: finish what it left, under this process's trash names)
      for res in "$ROOT"/wt/.trash-$$-*; do remove_trash "$res"; done
      case "$rc" in 0) echo deleted ;; 3) echo locked ;; *) echo failed ;; esac
      return ;;
    tool)
      [ "$(mtime "$p")" = "$seen" ] || { echo changed; return; }
      while_idle remove_tool "$p"
      return ;;
    cache)
      case "$name" in npm|pip|go-build|go-mod|uv|bun) ;; *) echo refused; return ;; esac
      # (renamed while every slot is held, deleted after: a job that starts then finds no cache and makes a new one)
      res="$(while_idle move_to_trash "$p")"
      remove_trash "$TRASHED"
      echo "$res"
      return ;;
    run)
      owner_alive "$(small "$p/pid")" && { echo locked; return; } ;;
    tmp)
      [ -z "$(lsof -t +D "$p" 2>/dev/null)" ] || { echo busy; return; } ;;      # (a process still works in it)
  esac
  [ "$(newest "$p")" -le "$seen" ] || { echo changed; return; }
  res="$(move_to_trash "$p")"
  remove_trash "$TRASHED"
  echo "$res"
}

main() {
  local why kind nb seen res w
  why="$(refusal)"
  [ -z "$why" ] || { echo "RC-FAIL build root '$ROOT' is refused: $why"; exit 3; }
  ROOT="${ROOT%/}"
  PME_START="$(pstart $$)"; PME="$$ $PME_START"
  case "$ACTION" in
    scan|tools)
      echo "NOW|$(date +%s)"
      echo "FREE|$(free_bytes)"
      if [ "$ACTION" = scan ]; then scan; else tool_entries; fi ;;
    delete)
      # test hook: wait for a file before the first delete (a run may start meanwhile)
      if [ -n "$TEST_CLEAN_WAIT_FILE" ]; then : > "$TEST_CLEAN_WAIT_FILE.waiting"; w=0; while [ ! -f "$TEST_CLEAN_WAIT_FILE" ] && [ "$w" -lt 600 ]; do sleep 0.1; w=$((w + 1)); done; fi
      while IFS='|' read -r -u 3 kind nb seen; do
        [ -n "$kind" ] || continue
        # (no new delete once the time of this call is used up: the next run takes the rest)
        if [ "$SECONDS" -ge "${BUDGET_SEC:-1500}" ]; then res=later; else res="$(remove_listed "$kind" "$(printf %s "$nb" | base64 -D)" "$seen")"; fi
        echo "D|$kind|$nb|$res"
      done 3<<EOF
$(printf %s "$ITEMS_B64" | base64 -D)
EOF
      echo "FREE|$(free_bytes)" ;;
    tool-add) add_tool; return ;;
    *) echo "RC-FAIL unknown action '$ACTION'"; exit 3 ;;
  esac
  echo 'RC-OK'
}
main < /dev/null
exit $?
