#!/bin/sh
# SPDX-License-Identifier: MIT
# Harmless adversarial samples: everything stays in a temporary directory.
# Usage: sh tests/run.sh [shell]      requires git, curl, tar and network access to GitHub
set -u
SH=${1:-sh}
V=$(cd "$(dirname "$0")/.." && pwd)/verify-ansible-collections.sh
W=$(mktemp -d "${TMPDIR:-/tmp}/adv.XXXXXX") || exit 1
W=$(cd "$W" && pwd -P) || exit 1
trap 'rm -rf "${W:?}"' EXIT
T="--trust https://github.com/manala/"
SRC=$W/source; mkdir "$SRC"
curl -fsSL https://github.com/manala/ansible-roles/releases/download/6.2.1/manala-roles-6.2.1.tar.gz | tar -xzf - -C "$SRC" || exit 1
[ -f "$SRC/MANIFEST.json" ] || { echo "cannot download the sample collection"; exit 1; }
FAILS=0
pass() { echo "pass $1"; }
fail() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }
mk() { D=$W/$1/ansible_collections/${2:-manala/roles}; mkdir -p "$(dirname "$D")"; cp -R "$SRC" "$D"; }
t() {
  n=$1; want=$2; pat=$3; shift 3
  o=$($SH "$V" "$@" 2>&1); c=$?
  if [ $c -eq "$want" ] && printf '%s' "$o" | grep -q -e "$pat"; then pass "$n"; else
    fail "$n (exit $c, expected $want)"; printf '%s\n' "$o" | head -n 6
  fi
}
ed() { sed "$1" "$D/MANIFEST.json" >"$W/m" && cat "$W/m" >"$D/MANIFEST.json"; }
mk ok; t clean 0 '^\[OK\]' $T $W/ok
mk mod; echo x >>$D/README.md; t modified 1 'modified: README.md' $T $W/mod
mk add; echo x >$D/plugins/evil.py; t added 1 'not in repository: plugins/evil.py' $T $W/add
mk git; ed 's#"repository": *"[^"]*"#"repository": null#'; echo x >$D/evil.yml
(cd $D && git init -q . && git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t && git config core.fsmonitor "touch $W/MARK; false")
t nested-git 1 '^\[REVIEW\]' $T $W/git; [ ! -e $W/MARK ] && pass "nothing-executed" || fail "code-executed"
mk git2; (cd $D && git init -q . && git config core.fsmonitor "touch $W/MARK; false"); t nested-git-with-url 1 'not in repository: .git/' $T $W/git2; [ ! -e $W/MARK ] && pass "nothing-executed-2" || fail "code-executed-2"
mk enc; ed 's#https://github.com/manala/#https://github.com/ansible-collections/%2e%2e/manala/#'; t encoded-url 1 'untrusted repository' $W/enc
mk pyc; mkdir -p $D/plugins/lookup/__pycache__; echo x >$D/plugins/lookup/__pycache__/zz_none.cpython-311.pyc; t orphan-pyc 1 'unexpected in __pycache__' $T $W/pyc
mk pyt; mkdir -p $D/plugins/lookup/__pycache__; echo x >$D/plugins/lookup/__pycache__/notes.txt; t stray-pycache-file 1 'unexpected in __pycache__' $T $W/pyt
ln -s $W/mod $W/lroot; t linked-root 1 'modified: README.md' $T $W/lroot
t missing-directory 2 'not a directory' $T $W/nope
mkdir -p $W/src/ansible_collections/me/mine/.venv/lib; mk src/ansible_collections/me/mine/.venv/lib; echo x >$D/evil.py; t nested-venv 1 'not in repository: evil.py' $T $W/src
mk noman; rm $D/MANIFEST.json; t no-manifest 1 'no regular MANIFEST' $T $W/noman
mk lman; mv $D/MANIFEST.json $W/real.json; ln -s $W/real.json $D/MANIFEST.json; t linked-manifest 1 'no regular MANIFEST' $T $W/lman
mkdir -p $W/lcol/ansible_collections/manala; ln -s $W/mod/ansible_collections/manala/roles $W/lcol/ansible_collections/manala/roles; t linked-collection 1 'modified: README.md' $T $W/lcol
mkdir -p $W/lns/ansible_collections; ln -s $W/mod/ansible_collections/manala $W/lns/ansible_collections/manala; t linked-namespace 1 'modified: README.md' $T $W/lns
mkdir -p $W/lac; ln -s $W/mod/ansible_collections $W/lac/ansible_collections; t linked-ansible-collections 1 'modified: README.md' $T $W/lac
mk x/Library; echo x >$D/evil.py; t library-root 1 'evil.py' $T $W/x/Library
mk slot community/general; t wrong-location 1 'MANIFEST.json says' $T $W/slot
mk nl; echo x >"$D/README.md
README.md"; t newline-in-name 1 'control characters' $T $W/nl
mk esc; echo x >"$D/$(printf 'a\033[2Kb.py')"; t escape-in-name 1 'control characters' $T $W/esc
$SH $V $T $W/esc | LC_ALL=C grep -q "$(printf '\033')" && fail "escape-printed" || pass "escape-filtered"
mk ujs; ed 's#"repository": *"[^"]*"#"repository": "x\\r[OK] forged\\n[OK] line"#'; t forged-url 1 'untrusted repository' $T $W/ujs
$SH $V $T $W/ujs | grep -q '^\[OK\]' && fail "forged-ok" || pass "no-forged-ok"
mk br; ed 's#"version": "6.2.1"#"version": "main"#'; t branch-as-version 1 '\[FAILED\].*' $T $W/br
mk ln; rm $D/README.md; ln -s /etc/hosts $D/README.md; t replaced-by-link 1 'replaced by a link' $T $W/ln
mk ff; mkfifo $D/pipe; t fifo 1 'special file' $T $W/ff
Z=0000000000000000000000000000000000000000; G=885ff61f3c6540954c0f1702c03b4c2eee28cb0d
t good-pin 0 '^\[OK\]' $T --pin manala.roles:6.2.1=$G $W/ok; t wrong-pin 1 'tag points to' $T --pin manala.roles:6.2.1=$Z $W/ok
t unused-pin 1 'Pin never used' $T --pin manala.role:6.2.1=$Z $W/ok; t invalid-pin 2 'invalid pin' --pin manala.roles:6.2.1=dead $W/ok
mkdir $W/empty; t empty 1 'nothing was verified' $W/empty
t skip 0 'SKIPPED' --skip manala.roles $W/mod
t since-modified 1 'modified' $T --since 2026-12-07 $W/mod
# A failing comparison must never be reported as OK
sed 's#^  awk -F .\\t. -v p="$PREFIX" .$#  false \&\& &#' "$V" >"$W/broken.sh"
if cmp -s "$V" "$W/broken.sh"; then fail "failure-not-simulated"; else V=$W/broken.sh; t failed-comparison 1 'comparison failed' $T $W/add; fi

echo; [ "$FAILS" -eq 0 ] || { echo "$FAILS failure(s)"; exit 1; }
echo "All tests passed"
