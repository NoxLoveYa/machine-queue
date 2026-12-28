# lfs.sh -- the part of the sync's Git LFS step that runs ON a macOS worker (bash 3.2, LF). The controller sends a prelude and this text.
# Vars: ROOT, TOKEN (this sync's folder under repo.git/lfs/incoming, where its transfer unpacks), OIDS (space apart), PATH_APPEND.
# First it moves every unpacked file whose SHA-256 is its name into the store (a rename: an object is there whole or not at all), then answers
# `M|<oid>` for each asked one the store lacks and `LFS|yes|no` (git-lfs runs here). An asked object that is there is stamped now: the prune drops
# the ones nobody asked for in 14 days (docs/clean.md).
eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null)"
IFS=: read -r -a more <<EOF
${PATH_APPEND:-}
EOF
for d in ${more[@]+"${more[@]}"}; do
  case "$d" in "~/"*) d="$HOME/${d:2}" ;; esac
  [ -n "$d" ] && PATH="$PATH:$d"
done
case "$TOKEN" in *[!0-9a-f]*|'') echo 'RC-FAIL bad token'; exit 3 ;; esac
store="$ROOT/repo.git/lfs/objects"
in="$ROOT/repo.git/lfs/incoming/$TOKEN"
for f in "$in"/*; do
  [ -f "$f" ] || continue
  oid="${f##*/}"
  if [ "$(shasum -a 256 < "$f" | cut -c1-64)" = "$oid" ]; then
    to="$store/${oid:0:2}/${oid:2:2}"
    mkdir -p "$to" && mv -f "$f" "$to/$oid" || { echo "RC-FAIL cannot store $oid"; exit 3; }
  fi
  rm -f "$f"
done
missing=
for oid in $OIDS; do
  p="$store/${oid:0:2}/${oid:2:2}/$oid"
  touch -c "$p" 2>/dev/null      # (stamped before it is looked for: what the prune took meanwhile reads as missing)
  [ -f "$p" ] || { echo "M|$oid"; missing=1; }
done
if [ -n "$missing" ]; then mkdir -p "$in"; else rm -rf "$in"; fi
if git lfs version >/dev/null 2>&1; then echo 'LFS|yes'; else echo 'LFS|no'; fi
# a git-lfs that `mq tool` installed is renewed, as the runner does for a command's own program (its record's write time is its last use: docs/clean.md)
[ -d "$ROOT/tools" ] && grep -lxF -- 'bin=git-lfs' "$ROOT/tools"/* 2>/dev/null | while IFS= read -r f; do touch "$f"; done
echo 'RC-OK'
