#!/bin/sh
# SPDX-License-Identifier: MIT
# Compare installed Ansible collections with the Git tag they were released from.
# Read-only, never contacts Ansible Galaxy. Requires git 2.17 or later.
set -u
RELEASE=1.0.0
LC_ALL=C; export LC_ALL
unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_NAMESPACE
GIT_TERMINAL_PROMPT=0; GIT_ALLOW_PROTOCOL=https; export GIT_TERMINAL_PROMPT GIT_ALLOW_PROTOCOL
# Give up on a stalled connection
GIT_HTTP_LOW_SPEED_LIMIT=1; GIT_HTTP_LOW_SPEED_TIME=60; export GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME

usage() {
  cat <<'USAGE'
Usage: sh verify-ansible-collections.sh [options] [directory ...]

  --since YYYY-MM-DD         only check collections changed since that date
  --trust URL_PREFIX         also trust repositories under this https:// prefix
  --pin NAME:VERSION=COMMIT  require the tag to point to this full commit
  --skip NAME                do not check this collection (e.g. an internal one)
  --version                  show the version of this script
  -h, --help                 show this help

Default directories: $HOME (on macOS, without ~/Library except
~/Library/Python) and /usr/share/ansible. System Python packages, other users'
homes and ANSIBLE_COLLECTIONS_PATH are NOT searched: pass them as arguments,
with the defaults you still want. Directories named .git, .Trash and
node_modules are not searched.

  OK        every installed file matches the tag of a trusted repository, except
            MANIFEST.json and FILES.json (generated at build time, not compared)
            and compiled Python files
  MISMATCH  a file was changed or added, the collection is not the one its
            location says, or the tag does not point to the pinned commit
  REVIEW    could not be verified: no trusted repository, or unusual layout
  FAILED    the comparison could not be completed

Not covered: files missing from the installed copy, file permissions, compiled
Python files in __pycache__, standalone roles, container images, and directories
reached only through a symbolic link (except collection directories themselves).

Exit status: 0 no difference found; 1 something to review, incomplete search,
unused pin or nothing compared; 2 usage or setup error
USAGE
}
die() { say "error: $1" >&2; exit 2; }
# Untrusted text: only printable ASCII may reach the terminal
say() { printf '%s\n' "$1" | tr -d '\000-\010\013-\037\177' | tr '\200-\377' '?'; }

SINCE=; PINS=; SKIPS=; TAB=$(printf '\t')
TRUST='https://github.com/ansible-collections/
https://github.com/ansible/
https://github.com/containers/
https://opendev.org/openstack/'
while [ $# -gt 0 ]; do
  case $1 in
    --since | --trust | --pin | --skip) [ $# -ge 2 ] || die "$1 needs a value" ;;
  esac
  case $1 in
    --since)
      printf '%s\n' "$2" | grep -qxE '[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])' || die "invalid date: $2"
      SINCE=$2; shift 2 ;;
    --trust)
      case $2 in *[!A-Za-z0-9._/:-]* | *..*) die "invalid prefix: $2" ;; https://?*/?*) TRUST="$TRUST
${2%/}/" ;; *) die "invalid prefix: $2" ;; esac; shift 2 ;;
    --pin)
      printf '%s\n' "$2" | grep -qxE '[a-z0-9_]+\.[a-z0-9_]+:[A-Za-z0-9.+-]+=([0-9a-f]{40}|[0-9a-f]{64})' || die "invalid pin: $2"
      PINS="$PINS
$2"; shift 2 ;;
    --skip)
      printf '%s\n' "$2" | grep -qxE '[a-z0-9_]+\.[a-z0-9_]+' || die "invalid name: $2"
      SKIPS="$SKIPS $2 "; shift 2 ;;
    --version) echo "$RELEASE"; exit 0 ;;
    -h | --help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
for c in git find awk sed sort cut paste tr grep; do command -v "$c" >/dev/null || die "$c is required"; done
git --version | awk '{ split($3, v, "."); exit !(v[1] > 2 || (v[1] == 2 && v[2] >= 17)) }' || die "git 2.17 or later is required"
DEFAULTS=
if [ $# -eq 0 ]; then
  DEFAULTS=1
  [ -d "${HOME:-}" ] || die "HOME is not a directory"
  set -- "$HOME"
  for r in "$HOME/Library/Python" /usr/share/ansible; do [ ! -d "$r" ] || set -- "$@" "$r"; done
fi
for r; do [ -d "$r" ] || die "not a directory: $r"; done
TMP=$(mktemp -d "${TMPDIR:-/tmp}/collections.XXXXXX") || die "cannot create a temporary directory"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' HUP INT TERM
: >"$TMP/unread" && : >"$TMP/raw" && : >"$TMP/covered" && : >"$TMP/used" || die "cannot write to $TMP"

# Age in days of --since, plus one day of margin for time zones
DAYS=$(echo "$SINCE" | awk -F - -v now="$(date +%s)" 'NF == 3 {
  y = $1 - ($2 <= 2); m = $2 + ($2 > 2 ? -3 : 9)
  print int(now / 86400) - (365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * m + 2) / 5) + $3 - 1 - 719468) + 2 }')
[ -z "$SINCE" ] || [ "${DAYS:-0}" -gt 1 ] || die "--since is in the future: $SINCE"
# BusyBox find may ignore -ctime, and would miss files installed with their original dates
if [ -n "$SINCE" ]; then
  touch -t 200001010000 "$TMP/old" || die "cannot write to $TMP"
  if [ -z "$(find "$TMP/old" -ctime -2 -print 2>/dev/null)" ]; then
    echo "Note: this version of find cannot apply --since reliably, checking everything"
    SINCE=
  fi
fi

trusted() {
  case $1 in *[!A-Za-z0-9._/:-]* | *..*) return 1 ;; esac
  while IFS= read -r t; do
    case $1 in "$t"?*) return 0 ;; esac
  done <<LIST
$TRUST
LIST
  return 1
}

field() { sed -n "s/^ *\"$1\": *\"\([^\"]*\)\".*/\1/p" "$2" | head -n 1; }

# Git on the clone, unaffected by the user's URL rewriting
repo() { git -c "url.$URL.insteadOf=$URL" --git-dir="$REF" "$@"; }

# Path without . and .. components; fails if it leaves the repository
normalize() {
  printf '%s\n' "$1" | awk -F / '{ n = 0
    for (i = 1; i <= NF; i++) if ($i == "..") { if (n-- == 0) exit 1 } else if ($i != "." && $i != "") a[++n] = $i
    for (i = 1; i <= n; i++) printf "%s%s", a[i], (i < n ? "/" : "\n") }'
}

# Follow the symlinks of the repository from path $1, itself or a parent being one.
# Prints the final blob, or stops with success when reaching path $2.
# Returns 1 when it leads nowhere, 2 when the repository cannot be read
resolve() {
  at=$1; hops=0
  while [ $hops -lt 10 ]; do
    [ $# -eq 1 ] || [ $hops -eq 0 ] || [ "$at" != "$2" ] || return 0
    line=$(P=$at awk -F '\t' 'BEGIN { p = ENVIRON["P"] }
      $2 == p { print $1 "\t"; exit }
      $1 ~ /^120000/ && index(p, $2 "/") == 1 { print $1 "\t" substr(p, length($2) + 1) "\t" $2; exit }' "$TMP/tree") || return 2
    entry=${line%%"$TAB"*}
    case $entry in
      '') return 1 ;;
      120000*)
        rest=${line#*"$TAB"}; link=${rest#*"$TAB"}; rest=${rest%%"$TAB"*}; [ -n "$link" ] || link=$at
        target=$(repo cat-file blob "${entry##* }" 2>/dev/null) || return 2
        case $target in /*) return 1 ;; esac
        at=$(normalize "$(dirname "$link")/$target$rest") || return 1 ;;
      *) [ $# -eq 1 ] || return 1; echo "${entry##* }"; return 0 ;;
    esac
    hops=$((hops + 1))
  done
  return 1
}

# Clone the tag into $REF; a branch of the same name is not accepted
fetch() {
  : >"$TMP/err"
  for tag in "$VERSION" "v$VERSION"; do
    rm -rf "$REF"
    git -c "url.$URL.insteadOf=$URL" clone -q --bare --depth 1 --no-tags --filter=blob:none --branch "$tag" -- "$URL" "$REF" 2>>"$TMP/err" || continue
    COMMIT=$(repo rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null) &&
      [ "$COMMIT" = "$(repo rev-parse HEAD)" ] && return 0
    echo "fatal: $tag is not a tag" >>"$TMP/err"
  done
  return 1
}

# Every helper returns 0 OK, 1 mismatch, 2 failure, 3 review and explains why in $TMP/out
because() { printf '%s\n' "$2" >"$TMP/out"; return "$1"; }

compare() {
  D=$1; : >"$TMP/out" || return 2
  M=$D/MANIFEST.json
  if [ -L "$M" ] || [ ! -f "$M" ]; then because 3 "no regular MANIFEST.json (source checkout?)"; return; fi
  [ -r "$M" ] || { because 2 "unreadable MANIFEST.json"; return; }
  FOUND=$(field namespace "$M").$(field name "$M"); URL=$(field repository "$M"); URL=${URL%/}
  # Some publishers link to a directory of their repository
  case $URL in https://github.com/*/*/tree/*) URL=${URL%%/tree/*} ;; esac
  [ "$FOUND" = "$NAME" ] || { because 1 "MANIFEST.json says it is $FOUND"; return; }
  case $VERSION in '' | -*) because 3 "invalid version"; return ;; esac
  [ -n "$URL" ] || { because 3 "no upstream repository declared, not verified (see --skip)"; return; }
  trusted "$URL" || { because 3 "untrusted repository: $URL (see --trust)"; return; }

  REF=$TMP/ref
  fetch || { because 2 "tag not found or repository unreachable: $(sed -n '/^fatal/{p;q;}' "$TMP/err")"; return; }
  repo ls-tree -rz HEAD >"$TMP/treez" && tr '\n\000' '\001\n' <"$TMP/treez" >"$TMP/tree" && [ -s "$TMP/tree" ] ||
    { because 2 "cannot read repository"; return; }
  PIN=$(printf '%s\n' "$PINS" | awk -v k="$NAME:$VERSION=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }')
  if [ -n "$PIN" ]; then
    echo "$NAME:$VERSION=$PIN" >>"$TMP/used"
    [ "$COMMIT" = "$PIN" ] || { because 1 "tag points to $COMMIT, expected $PIN"; return; }
  fi

  PREFIX=; MANIFESTS=0; MATCH=
  awk -F '\t' '$2 ~ /(^|\/)galaxy\.yml$/ { print length($2) "\t" $2 }' "$TMP/tree" >"$TMP/galaxies0" &&
    sort -n "$TMP/galaxies0" >"$TMP/galaxies" || { because 2 "cannot read repository"; return; }
  while IFS= read -r g; do
    MANIFESTS=1; g=${g#*"$TAB"}
    repo show "HEAD:$g" 2>/dev/null </dev/null >"$TMP/galaxy0" && tr -d "\"'" <"$TMP/galaxy0" >"$TMP/galaxy" ||
      { because 2 "cannot read $g from the repository"; return; }
    if [ "$(sed -n 's/^namespace: *\([A-Za-z0-9_]*\).*/\1/p' "$TMP/galaxy").$(sed -n 's/^name: *\([A-Za-z0-9_]*\).*/\1/p' "$TMP/galaxy")" = "$NAME" ]; then
      PREFIX=${g%galaxy.yml}; MATCH=1; break
    fi
  done <"$TMP/galaxies"
  [ "$MANIFESTS" -eq 0 ] || [ -n "$MATCH" ] || { because 3 "repository $URL is not the source of $NAME"; return; }

  # Names or file types that have no place in a collection
  (cd "$D" && find . \( -name '*[[:cntrl:]]*' -o ! -type f ! -type l ! -type d \) -print) >"$TMP/odd" 2>"$TMP/err" &&
    [ ! -s "$TMP/err" ] || { because 2 "unreadable files: $(head -n 1 "$TMP/err")"; return; }
  [ ! -s "$TMP/odd" ] || { because 1 "file name with control characters, or special file: $(head -n 1 "$TMP/odd")"; return; }

  # Git blob hash of every installed file
  (cd "$D" && find . -name __pycache__ -type d -prune -o -type f -print) >"$TMP/f" 2>"$TMP/err" &&
    (cd "$D" && find . -name __pycache__ -type d -prune -o -type l -print) >"$TMP/l" 2>>"$TMP/err" &&
    (cd "$D" && find . -path '*/__pycache__/*' ! -type d -print) >"$TMP/p" 2>>"$TMP/err" &&
    [ ! -s "$TMP/err" ] || { because 2 "unreadable files: $(head -n 1 "$TMP/err")"; return; }
  # Paths keep their leading ./ because git would unquote a path starting with a double quote
  awk '$0 != "./MANIFEST.json" && $0 != "./FILES.json"' "$TMP/f" >"$TMP/files" &&
    (cd "$D" && GIT_DIR=$REF git hash-object --no-filters --stdin-paths) <"$TMP/files" >"$TMP/hash" 2>"$TMP/err" ||
    { because 2 "unreadable files: $(head -n 1 "$TMP/err")"; return; }
  FILES=$(wc -l <"$TMP/files"); LINKS=$(wc -l <"$TMP/l")
  [ "$FILES" -gt 0 ] && [ "$FILES" -eq "$(wc -l <"$TMP/hash")" ] || { because 2 "incomplete read"; return; }
  paste "$TMP/hash" "$TMP/files" | awk '{ sub(/\t\.\//, "\t"); print "F\t" $0 }' >"$TMP/local" || { because 2 "comparison failed"; return; }
  while IFS= read -r l; do
    h=$(printf %s "$(readlink "$D/$l")" | GIT_DIR=$REF git hash-object --stdin) && printf 'L\t%s\t%s\n' "$h" "${l#./}" || break
  done <"$TMP/l" >>"$TMP/local"
  [ "$(wc -l <"$TMP/local")" -eq $((FILES + LINKS)) ] || { because 2 "comparison failed"; return; }

  awk -F '\t' -v p="$PREFIX" '
    NR == FNR { split($1, m, " "); mode[$2] = m[1]; sha[$2] = m[3]; if (m[1] == "120000") links[$2]; next }
    { n++; f = p $3; link = (mode[f] == "120000") }
    !(f in sha) { for (l in links) if (index(f, l "/") == 1) { print ($1 == "F" ? "LINK" : "HOP") "\t" $2 "\t" $3; next } }
    !(f in sha) { print "not in repository: " $3; next }
    $1 == "L" && !link { print "replaced by a link: " $3; next }
    $1 == "F" && link { print "LINK\t" $2 "\t" $3; next }
    (sha[f] "") != ($2 "") && $1 == "L" { print "HOP\t" $2 "\t" $3; next }
    (sha[f] "") != ($2 "") { print "modified: " $3 }
    END { print "END " n + 0 }
  ' "$TMP/tree" "$TMP/local" >"$TMP/gaps" && [ "$(tail -n 1 "$TMP/gaps")" = "END $((FILES + LINKS))" ] ||
    { because 2 "comparison failed"; return; }
  GAPS=0; END=; BROKEN=
  while IFS= read -r gap; do
    case $gap in
      "END "*) END=1; break ;;
      LINK*)
        f=$(printf '%s\n' "$gap" | cut -f 3); h=$(resolve "$PREFIX$f")
        case $? in 0) [ "$h" != "$(printf '%s\n' "$gap" | cut -f 2)" ] || continue ;; 2) BROKEN=1; break ;; esac
        gap="modified: $f" ;;
      HOP*) # ansible-galaxy rewrites links: accept another path to the same target
        f=$(printf '%s\n' "$gap" | cut -f 3); t=$(readlink "$D/$f")
        case $t in
          # The system would follow a link before applying a .. that comes after it
          /* | *[!./]*/..* | *.../..*) ;;
          *) if [ -e "$D/$f" ] && t=$(normalize "$(dirname "$PREFIX$f")/$t") && [ -n "$t" ]; then
               resolve "$PREFIX$f" "$t"
               case $? in 0) continue ;; 2) BROKEN=1; break ;; esac
               h=$(resolve "$PREFIX$f") && [ "$h" = "$(resolve "$t")" ] && continue
             fi ;;
        esac
        gap="modified: $f" ;;
    esac
    GAPS=$((GAPS + 1)); printf '%s\n' "$gap"
  done <"$TMP/gaps" >"$TMP/out"
  [ -z "$BROKEN" ] || { because 2 "repository unreachable during the comparison"; return; }
  [ -n "$END" ] || { because 2 "comparison failed"; return; }

  # Bytecode cannot be compared, but it must at least belong to an existing source file
  while IFS= read -r c; do
    b=${c##*/}; s=${c%/__pycache__/*}/${b%%.*}.py
    case $c in
      */__pycache__/*/*) ;;
      *.pyc) [ -f "$D/$s" ] && [ ! -L "$D/$c" ] && { PYC=$((PYC + 1)); continue; } ;;
    esac
    GAPS=$((GAPS + 1)); printf 'unexpected in __pycache__: %s\n' "$c"
  done <"$TMP/p" >>"$TMP/out"
  NOTE="${URL#https://} @ $(printf %.12s "$COMMIT")"
  [ "$GAPS" -eq 0 ]
}

lost() { printf '%s\n' "$1" >>"$TMP/unread" || die "cannot write to $TMP"; }

for r; do
  r=$(cd "$r" && pwd -P) || die "cannot enter $r"
  case $r in
    */ansible_collections) r=${r%/*} ;;
    */ansible_collections/*) die "pass the directory that contains ansible_collections instead of $r" ;;
  esac
  [ "$r" != / ] || r=
  LIBRARY=/dev/null; [ -z "$DEFAULTS" ] || LIBRARY=$r/./Library
  { find "$r/." \( -name .git -o -name .Trash -o -path "$LIBRARY" -o -name node_modules ! -path '*/ansible_collections/*' \) -prune \
    -o \( -type d -o -type l \) \( -name ansible_collections -o -path '*/ansible_collections/*' \) -print 2>>"$TMP/unread" ||
    lost "search incomplete in $r"; } |
    ROOT=$r/./ awk -F / 'BEGIN { root = ENVIRON["ROOT"] }
      index($0, root) != 1 { print "?" $0; next }
      { path = substr(root, 1, length(root) - 2) substr($0, length(root) + 1) }
      $NF == "ansible_collections" { print "A" path; next }
      $(NF - 1) == "ansible_collections" { print "N" path; next }
      $(NF - 2) == "ansible_collections" { print "C" path }' || lost "search failed in $r"
done >"$TMP/raw"

# Expand linked ansible_collections and namespace directories, which find does not follow
readable() {
  [ -e "$1" ] || { lost "broken or unreadable link: $1"; return 1; }
  [ -d "$1" ] || return 1
  [ -r "$1" ] && [ -x "$1" ] || { lost "unreadable: $1"; return 1; }
}
found() { printf '%s\n' "$1" >>"$TMP/list" || die "cannot write to $TMP"; }
: >"$TMP/list" || die "cannot write to $TMP"
while IFS= read -r x; do
  p=${x#?}
  case $x in
    C* | \?*) found "$x" ;;
    N*) if [ -L "$p" ] && readable "$p"; then
          for c in "$p"/*; do [ ! -d "$c" ] && [ ! -L "$c" ] || found "C$c"; done
        fi ;;
    A*) if [ -L "$p" ] && readable "$p"; then
          for d in "$p"/*; do
            if { [ -d "$d" ] || [ -L "$d" ]; } && readable "$d"; then
              for c in "$d"/*; do [ ! -d "$c" ] && [ ! -L "$c" ] || found "C$c"; done
            fi
          done
        fi ;;
  esac
done <"$TMP/raw"
sort -u "$TMP/list" >"$TMP/found" || die "cannot sort the list of collections"

TOTAL=0; OLD=0; SKIPPED=0; CORE=0; BAD=0; PYC=0
while IFS= read -r x <&3; do
  DIR=${x#?}; NOTE=; VERSION=
  case $x in
    \?*) BAD=$((BAD + 1)); say "[REVIEW] path with a line break: $DIR"; continue ;;
  esac
  n=${DIR##*/}; ns=${DIR%/*}; ns=${ns##*/}; NAME=$ns.$n
  # Ansible can only load collections whose names are plain identifiers
  case $ns$n in
    *[!\ -~]*) BAD=$((BAD + 1)); say "[REVIEW] unusual collection name: $DIR"; continue ;;
    *[!A-Za-z0-9_]*) continue ;;
  esac
  if [ ! -d "$DIR" ]; then
    [ -e "$DIR" ] || lost "broken or unreadable link: $DIR"
    continue
  fi
  # Shipped inside ansible-core, which this script does not check
  case $DIR in */ansible/_internal/ansible_collections/ansible/_protomatter | */ansible_test/_util/controller/ansible_collections/ansible_test/_internal)
    CORE=$((CORE + 1)); say "[SKIPPED] part of ansible-core, not a collection: $DIR"; continue ;;
  esac
  if CONTENT=$(find "$DIR/." ! -type d -print 2>/dev/null) && [ -z "$CONTENT" ]; then continue; fi
  # Bytecode of the namespace package itself
  if [ "$n" = __pycache__ ] && CONTENT=$(find "$DIR/." ! -name . \( -type d -o ! -name '*.pyc' \) -print 2>/dev/null) && [ -z "$CONTENT" ]; then continue; fi
  # Test fixtures nested in a collection that was itself compared file by file
  covered=
  while IFS= read -r c; do case $DIR in "$c"/*) covered=1; break ;; esac; done <"$TMP/covered"
  [ -z "$covered" ] || continue
  case $SKIPS in *" $NAME "*) SKIPPED=$((SKIPPED + 1)); say "[SKIPPED] $NAME  $DIR"; continue ;; esac
  if [ -n "$SINCE" ] && RECENT=$(find "$DIR/." -name __pycache__ -prune -o ! -type d \( -mtime "-$DAYS" -o -ctime "-$DAYS" \) -print 2>/dev/null) &&
    [ -z "$RECENT" ]; then
    OLD=$((OLD + 1)); continue
  fi
  TOTAL=$((TOTAL + 1))
  M=$DIR/MANIFEST.json
  if [ -f "$M" ] && [ ! -L "$M" ] && [ -r "$M" ]; then VERSION=$(field version "$M"); fi
  case $VERSION in *[!A-Za-z0-9.+-]*) VERSION= ;; esac
  compare "$DIR"
  case $? in 0) R=OK ;; 1) R=MISMATCH ;; 3) R=REVIEW ;; *) R=FAILED ;; esac
  [ "$R" = OK ] || BAD=$((BAD + 1))
  case $R in OK | MISMATCH) [ -z "$NOTE" ] || printf '%s\n' "$DIR" >>"$TMP/covered" ;; esac
  say "[$R] $NAME $VERSION  $DIR${NOTE:+  ($NOTE)}"
  if [ "$R" != OK ]; then
    say "$(head -n 20 "$TMP/out" | sed 's/^/    /')"
    N=$(wc -l <"$TMP/out"); [ "$N" -le 20 ] || echo "    ... and $((N - 20)) more"
  fi
done 3<"$TMP/found"

echo
SKIPNOTE=; [ "$SKIPPED" -eq 0 ] || SKIPNOTE=", $SKIPPED skipped on request"
echo "$TOTAL collection(s) checked${SINCE:+, $OLD unchanged since $SINCE not checked}$SKIPNOTE"
[ "$PYC" -eq 0 ] || echo "Note: $PYC compiled Python file(s) in __pycache__ could not be verified"
RC=0
[ "$BAD" -eq 0 ] || { echo "$BAD item(s) to review: do not delete or reinstall them yet"; RC=1; }
printf '%s\n' "$PINS" | sed '/^$/d' >"$TMP/pins"
while IFS= read -r p; do
  grep -qxF -e "$p" "$TMP/used" || { say "Pin never used: $p"; RC=1; }
done <"$TMP/pins"
if [ -s "$TMP/unread" ]; then
  echo "Incomplete: some directories could not be searched, for example:"
  say "$(head -n 5 "$TMP/unread" | sed 's/^/    /')"
  RC=1
fi
[ "$TOTAL" -gt 0 ] || { echo "Nothing was compared"; RC=1; }
[ "$RC" -ne 0 ] || echo "No difference found in the $TOTAL collection(s) checked"
exit "$RC"
