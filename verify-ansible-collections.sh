#!/bin/sh
# SPDX-License-Identifier: MIT
# Compare installed Ansible collections with the Git tag they were released from.
# Read-only, never contacts Ansible Galaxy. Requires git.
set -u
LC_ALL=C; export LC_ALL
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
GIT_TERMINAL_PROMPT=0; GIT_ALLOW_PROTOCOL=https; export GIT_TERMINAL_PROMPT GIT_ALLOW_PROTOCOL

usage() {
  cat <<'USAGE'
Usage: sh verify-ansible-collections.sh [options] [directory ...]

  --since YYYY-MM-DD         only check collections changed since that date
  --trust URL_PREFIX         also trust repositories under this https:// prefix
  --pin NAME:VERSION=COMMIT  require the tag to point to this full commit
  --skip NAME                do not check this collection (e.g. an internal one)
  -h, --help                 show this help

Default directories: $HOME (without ~/Library, except ~/Library/Python) and
/usr/share/ansible. Add any other location Ansible uses, such as
ANSIBLE_COLLECTIONS_PATH or a system site-packages directory.

  OK        every installed file matches the tag of a trusted repository
  MISMATCH  a file was changed or added; some publishers do this at build time
  REVIEW    could not be verified: no trusted repository, or unusual layout
  FAILED    the comparison could not be completed

Not covered: files missing from the installed copy, compiled Python files in
__pycache__, standalone roles, container images, and directories reached only
through a symbolic link (except collection directories themselves).

Exit status: 0 no difference found, 1 something to review, 2 usage or setup error
USAGE
}
die() { say "error: $1" >&2; exit 2; }
# Untrusted text: never let control characters reach the terminal
say() { printf '%s\n' "$1" | tr -d '\000-\010\013-\037\177'; }

SINCE=; PINS=; SKIPS=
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
      case $2 in [0-9][0-9][0-9][0-9]-[01][0-9]-[0-3][0-9]) SINCE=$2 ;; *) die "invalid date: $2" ;; esac; shift 2 ;;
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
    -h | --help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
command -v git >/dev/null || die "git is required"
if [ $# -eq 0 ]; then
  [ -d "${HOME:-}" ] || die "HOME is not a directory"
  set -- "$HOME"
  for r in "$HOME/Library/Python" /usr/share/ansible; do [ ! -d "$r" ] || set -- "$@" "$r"; done
fi
for r; do [ -d "$r" ] || die "not a directory: $r"; done
TMP=$(mktemp -d "${TMPDIR:-/tmp}/collections.XXXXXX") || die "cannot create a temporary directory"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT TERM
: >"$TMP/unread" && : >"$TMP/raw" && : >"$TMP/covered" && : >"$TMP/used" || die "cannot write to $TMP"

# Age in days of --since, plus one day of margin for time zones
DAYS=$(echo "$SINCE" | awk -F - -v now="$(date +%s)" 'NF == 3 {
  y = $1 - ($2 <= 2); m = $2 + ($2 > 2 ? -3 : 9)
  print int(now / 86400) - (365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * m + 2) / 5) + $3 - 1 - 719468) + 2 }')
[ -z "$SINCE" ] || [ "$DAYS" -gt 1 ] || die "--since is in the future: $SINCE"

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

# Blob of a repository entry, following symlinks
resolve() {
  r=$1; n=0
  while [ $n -lt 10 ]; do
    line=$(awk -F '\t' -v p="$r" '$2 == p { print $1; exit }' "$TMP/tree")
    case $line in
      '') return 1 ;;
      120000*) r=$(printf '%s/%s\n' "$(dirname "$r")" "$(git -C "$REF" cat-file blob "${line##* }" 2>/dev/null)" |
        awk -F / '{ n = 0; for (i = 1; i <= NF; i++) if ($i == "..") n--; else if ($i != "." && $i != "") a[++n] = $i
                    for (i = 1; i <= n; i++) printf "%s%s", a[i], (i < n ? "/" : "\n") }') ;;
      *) echo "${line##* }"; return 0 ;;
    esac
    n=$((n + 1))
  done
  return 1
}

# Clone the tag into $REF; a branch of the same name is not accepted
fetch() {
  for tag in "$VERSION" "v$VERSION"; do
    rm -rf "$REF"
    git clone -q --bare --depth 1 --filter=blob:none --branch "$tag" -- "$URL" "$REF" 2>"$TMP/err" || continue
    COMMIT=$(git -C "$REF" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null) &&
      [ "$COMMIT" = "$(git -C "$REF" rev-parse HEAD)" ] && return 0
    echo "$tag is not a tag" >"$TMP/err"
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
  [ "$FOUND" = "$NAME" ] || { because 1 "MANIFEST.json says it is $FOUND"; return; }
  case $VERSION in '' | -* | *[!A-Za-z0-9.+-]*) because 3 "invalid version"; return ;; esac
  [ -n "$URL" ] || { because 3 "no upstream repository declared, not verified (see --skip)"; return; }
  trusted "$URL" || { because 3 "untrusted repository: $URL (see --trust)"; return; }

  REF=$TMP/ref
  fetch || { because 2 "tag not found or repository unreachable: $(tail -n 1 "$TMP/err")"; return; }
  git -C "$REF" -c core.quotePath=false ls-tree -r HEAD >"$TMP/tree" && [ -s "$TMP/tree" ] ||
    { because 2 "cannot read repository"; return; }
  PIN=$(printf '%s\n' "$PINS" | awk -v k="$NAME:$VERSION=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }')
  if [ -n "$PIN" ]; then
    echo "$NAME:$VERSION=$PIN" >>"$TMP/used"
    [ "$COMMIT" = "$PIN" ] || { because 1 "tag points to $COMMIT, expected $PIN"; return; }
  fi

  PREFIX=; MANIFESTS=0; MATCH=
  awk -F '\t' '$2 ~ /(^|\/)galaxy\.yml$/ { print length($2) "\t" $2 }' "$TMP/tree" | sort -n | cut -f 2 >"$TMP/galaxies"
  while IFS= read -r g; do
    MANIFESTS=1
    git -C "$REF" show "HEAD:$g" 2>/dev/null </dev/null | tr -d "\"'" >"$TMP/galaxy"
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
  awk '{ sub(/^\.\//, "") } $0 != "MANIFEST.json" && $0 != "FILES.json"' "$TMP/f" >"$TMP/files" &&
    (cd "$D" && GIT_DIR=$REF git hash-object --no-filters --stdin-paths) <"$TMP/files" >"$TMP/hash" 2>"$TMP/err" ||
    { because 2 "unreadable files: $(head -n 1 "$TMP/err")"; return; }
  FILES=$(wc -l <"$TMP/files"); LINKS=$(wc -l <"$TMP/l")
  [ "$FILES" -gt 0 ] && [ "$FILES" -eq "$(wc -l <"$TMP/hash")" ] || { because 2 "incomplete read"; return; }
  paste "$TMP/hash" "$TMP/files" | awk '{ print "F\t" $0 }' >"$TMP/local" || { because 2 "comparison failed"; return; }
  while IFS= read -r l; do
    h=$(printf %s "$(readlink "$D/$l")" | GIT_DIR=$REF git hash-object --stdin) && printf 'L\t%s\t%s\n' "$h" "${l#./}" || break
  done <"$TMP/l" >>"$TMP/local"
  [ "$(wc -l <"$TMP/local")" -eq $((FILES + LINKS)) ] || { because 2 "comparison failed"; return; }

  awk -F '\t' -v p="$PREFIX" '
    NR == FNR { split($1, m, " "); mode[$2] = m[1]; sha[$2] = m[3]; next }
    { n++; f = p $3; link = (mode[f] == "120000") }
    !(f in sha) { print "not in repository: " $3; next }
    $1 == "L" && !link { print "replaced by a link: " $3; next }
    $1 == "F" && link { print "LINK\t" $2 "\t" $3; next }
    (sha[f] "") != ($2 "") { print "modified: " $3 }
    END { print "END " n + 0 }
  ' "$TMP/tree" "$TMP/local" >"$TMP/gaps" && [ "$(tail -n 1 "$TMP/gaps")" = "END $((FILES + LINKS))" ] ||
    { because 2 "comparison failed"; return; }
  GAPS=0; END=
  while IFS= read -r gap; do
    case $gap in
      "END "*) END=1; break ;;
      LINK*) f=$(printf '%s\n' "$gap" | cut -f 3)
        [ "$(resolve "$PREFIX$f")" = "$(printf '%s\n' "$gap" | cut -f 2)" ] && continue
        gap="modified: $f" ;;
    esac
    GAPS=$((GAPS + 1)); printf '%s\n' "$gap"
  done <"$TMP/gaps" >"$TMP/out"
  [ -n "$END" ] || { because 2 "comparison failed"; return; }

  # Bytecode cannot be compared, but it must at least belong to an existing source file
  while IFS= read -r c; do
    b=${c##*/}; s=${c%/__pycache__/*}/${b%%.*}.py
    case $c in
      */__pycache__/*/*) ;;
      *.pyc) [ -f "$D/$s" ] && { PYC=$((PYC + 1)); continue; } ;;
    esac
    GAPS=$((GAPS + 1)); printf 'unexpected in __pycache__: %s\n' "$c"
  done <"$TMP/p" >>"$TMP/out"
  NOTE="${URL#https://} @ $(printf %.12s "$COMMIT")"
  [ "$GAPS" -eq 0 ]
}

for r; do
  r=$(cd "$r" && pwd -P) || die "cannot enter $r"
  [ "$r" != / ] || r=
  find "$r/." \( -name .git -o -name node_modules -o -name .Trash -o -name __pycache__ -o -path "$r/./Library" \) -prune \
    -o \( -type d -o -type l \) \( -name ansible_collections -o -path '*/ansible_collections/*' \) -print 2>>"$TMP/unread" |
    awk -F / -v root="$r/./" '
      index($0, root) != 1 { print "?" $0; next }
      { path = substr(root, 1, length(root) - 2) substr($0, length(root) + 1) }
      $NF == "ansible_collections" { print "A" path; next }
      $(NF - 1) == "ansible_collections" { print "N" path; next }
      $(NF - 2) == "ansible_collections" { print "C" path }'
done >"$TMP/raw"
# Expand linked ansible_collections and namespace directories, which find does not follow
while IFS= read -r x; do
  p=${x#?}
  case $x in
    C* | \?*) printf '%s\n' "$x" ;;
    N*) [ ! -L "$p" ] || for c in "$p"/*; do [ ! -d "$c" ] || printf 'C%s\n' "$c"; done ;;
    A*) [ ! -L "$p" ] || for c in "$p"/*/*; do [ ! -d "$c" ] || printf 'C%s\n' "$c"; done ;;
  esac
done <"$TMP/raw" | sort -u >"$TMP/found"

TOTAL=0; OLD=0; SKIPPED=0; BAD=0; PYC=0
while IFS= read -r x <&3; do
  DIR=${x#?}; NOTE=; VERSION=
  case $x in
    \?*) BAD=$((BAD + 1)); say "[REVIEW] path with a line break: $DIR"; continue ;;
  esac
  n=${DIR##*/}; ns=${DIR%/*}; ns=${ns##*/}; NAME=$ns.$n
  # Ansible can only load collections whose names are plain identifiers
  case $ns$n in *[!A-Za-z0-9_]*) continue ;; esac
  [ -d "$DIR" ] || continue
  [ -n "$(find "$DIR/." ! -type d -print 2>/dev/null | head -n 1)" ] || [ ! -r "$DIR" ] || continue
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
  [ ! -r "$DIR/MANIFEST.json" ] || VERSION=$(field version "$DIR/MANIFEST.json")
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
[ "$PYC" -eq 0 ] || echo "Note: $PYC compiled Python file(s) in __pycache__ cannot be verified; deleting them is safe"
RC=0
[ "$BAD" -eq 0 ] || { echo "$BAD item(s) to review: do not delete or reinstall them yet"; RC=1; }
printf '%s\n' "$PINS" | sed '/^$/d' >"$TMP/pins"
while IFS= read -r p; do
  grep -qxF -e "$p" "$TMP/used" || { say "Pin never used: $p"; RC=1; }
done <"$TMP/pins"
[ ! -s "$TMP/unread" ] || { echo "Incomplete: $(wc -l <"$TMP/unread" | tr -d ' ') director(ies) could not be searched"; RC=1; }
[ $((TOTAL + OLD + SKIPPED)) -gt 0 ] || { echo "No collection found: nothing was verified"; RC=1; }
[ "$RC" -ne 0 ] || echo "No difference found"
exit "$RC"
