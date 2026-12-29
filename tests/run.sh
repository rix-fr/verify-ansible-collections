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
(cd $D && git init -q . && git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t && git config core.fsmonitor "touch $W/MARK; false" && git config filter.x.clean "touch $W/MARK; cat" && echo "* filter=x" >.gitattributes)
t nested-git 1 '^\[REVIEW\]' $T $W/git; [ ! -e $W/MARK ] && pass "nothing-executed" || fail "code-executed"
mk git2; (cd $D && git init -q . && git config core.fsmonitor "touch $W/MARK; false" && git config filter.x.clean "touch $W/MARK; cat" && echo "* filter=x" >.gitattributes); t nested-git-with-url 1 'not in repository: .git/' $T $W/git2; [ ! -e $W/MARK ] && pass "nothing-executed-2" || fail "code-executed-2"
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
mkdir $W/empty; t empty 1 'Nothing was compared' $W/empty
t skip 1 'Nothing was compared' --skip manala.roles $W/mod
t since-modified 1 'modified' $T --since 2026-12-07 $W/mod
t untrusted 1 'untrusted repository' $W/ok
t partial-prefix 1 'untrusted repository' --trust https://github.com/man $W/ok
t http-prefix 2 'invalid prefix' --trust http://github.com/manala/ $W/ok
mk http; ed 's#https://github.com/manala/#http://github.com/ansible-collections/#'; t plain-http 1 'untrusted repository' $W/http
mk dots; ed 's#https://github.com/manala/#https://github.com/ansible-collections/../manala/#'; t dotted-url 1 'untrusted repository' $W/dots
mk tree; ed 's#\("repository": *"[^"]*\)"#\1/tree/main/roles"#'; t directory-url 0 '^\[OK\]' $T $W/tree
mk nm evil/node_modules; t node-modules-name 1 'evil.node_modules' $T $W/nm
mk lib/Library; t library-argument 0 '^\[OK\]' $T $W/lib
t collections-argument 0 '^\[OK\]' $T $W/ok/ansible_collections
t collection-argument 2 'pass the directory that contains' $T $W/ok/ansible_collections/manala/roles
mk quote; mkdir "$D/\"dev"; echo x >"$D/\"dev/null\""; t quoted-name 1 'not in repository: "dev/null"' $T $W/quote
mk pipe; rm $D/MANIFEST.json; mkfifo $D/MANIFEST.json; t fifo-manifest 1 'no regular MANIFEST' $T $W/pipe
mk c1; ed "s#\"version\": \"6.2.1\"#\"version\": \"1$(printf '\302\233')2K\"#"; t control-in-version 1 'invalid version' $T $W/c1
mk accent "$(printf '\303\251vil')/tools"; t accented-name 1 'unusual collection name' $T $W/accent
$SH $V $T $W/accent | LC_ALL=C tr -d '\n -~' | grep -q . && fail "non-ascii-printed" || pass "non-ascii-filtered"
mkdir -p $W/dang/ansible_collections; ln -s $W/nowhere $W/dang/ansible_collections/acme; cp -R $W/ok/ansible_collections/manala $W/dang/ansible_collections/; t broken-namespace-link 1 'Incomplete' $T $W/dang
t since-future 2 'in the future' --since 2999-01-01 $W/ok; t since-invalid 2 'invalid date' --since 2026-13-01 $W/ok
find $W/ok -exec touch -t 202001010000 {} +; t since-ctime 0 '^\[OK\]' $T --since "$(date +%Y-%m-%d)" $W/ok
mkdir -p $W/core/ansible/_internal/ansible_collections/ansible/_protomatter; echo x >$W/core/ansible/_internal/ansible_collections/ansible/_protomatter/x.py; cp -R $W/ok/ansible_collections $W/core/
t ansible-core-part 0 'part of ansible-core' $T $W/core
printf '[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n[safe]\n\tbareRepository = explicit\n' >$W/gitconfig
GIT_CONFIG_GLOBAL=$W/gitconfig; export GIT_CONFIG_GLOBAL; t user-git-config 0 '^\[OK\]' $T $W/ok; unset GIT_CONFIG_GLOBAL

# Local upstream, reached by a copy of the script that accepts file://
U=$W/up/acme/links; mkdir -p "$U/sub/plugins/modules" "$U/tests/a"
(cd "$U" && git init -q . && printf 'namespace: acme\nname: links\n' >sub/galaxy.yml && printf 'namespace: "other"\nname: "thing"\n' >tests/a/galaxy.yml
  cd sub/plugins/modules && echo a >a.py && echo b >b.py && ln -s a.py alias.py && ln -s alias.py chain.py && cd .. && ln -s modules action
  cd "$U" && git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t && git -c tag.gpgsign=false tag v1.0.0 && git branch 2.0.0)
O=$V; sed "s#GIT_ALLOW_PROTOCOL=https#GIT_ALLOW_PROTOCOL=file#; s#^TRUST='.*#TRUST='file://$W/up/#" "$O" >"$W/local.sh"; V=$W/local.sh
lk() { D=$W/$1/ansible_collections/acme/links; mkdir -p "$(dirname "$D")"; cp -R "$U/sub" "$D"
  printf ' "namespace": "acme",\n "name": "links",\n "version": "%s",\n "repository": "file://%s"\n' "${2:-1.0.0}" "$U" >"$D/MANIFEST.json"; }
lk l0; t links-clean 0 '^\[OK\]' $W/l0
lk l1; (cd $D/plugins/modules && rm chain.py && ln -s ../modules/a.py chain.py); t link-rewritten 0 '^\[OK\]' $W/l1
lk l2; (cd $D/plugins/modules && rm chain.py && ln -s b.py chain.py); t link-other-target 1 'modified: plugins/modules/chain.py' $W/l2
lk l3; (cd $D/plugins/modules && rm chain.py && ln -s /etc/hosts chain.py); t link-outside 1 'modified: plugins/modules/chain.py' $W/l3
lk l3b; (cd $D/plugins/modules && rm chain.py && ln -s chain.py chain.py); t link-to-itself 1 'modified: plugins/modules/chain.py' $W/l3b
lk l3c; (cd $D/plugins/modules && mkdir __pycache__ && rm chain.py && ln -s __pycache__/a.cpython-311.pyc/../../a.py chain.py)
mkdir -p $W/evil/x/y; echo evil >$W/evil/a.py; ln -s $W/evil/x/y $D/plugins/modules/__pycache__/a.cpython-311.pyc
t link-through-link 1 'modified: plugins/modules/chain.py' $W/l3c
t linked-bytecode 1 'unexpected in __pycache__' $W/l3c
lk l3d; (cd $D/plugins/modules && rm chain.py && ln -s ../../.. chain.py); t link-to-parent 1 'modified: plugins/modules/chain.py' $W/l3d
U2=$W/up/acme/flat; mkdir -p $U2/plugins; (cd $U2 && git init -q . && printf 'namespace: acme\nname: flat\n' >galaxy.yml && cd plugins && echo a >a.py && ln -s a.py l.py && cd .. && git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t && git -c tag.gpgsign=false tag v1.0.0)
D=$W/l3e/ansible_collections/acme/flat; mkdir -p $D/plugins; cp $U2/galaxy.yml $D/; cp $U2/plugins/a.py $D/plugins/; ln -s .. $D/plugins/l.py
printf ' "namespace": "acme",\n "name": "flat",\n "version": "1.0.0",\n "repository": "file://%s"\n' "$U2" >$D/MANIFEST.json
t link-to-root 1 'modified: plugins/l.py' $W/l3e
lk l4; (cd $D/plugins/modules && rm chain.py && cp a.py chain.py); t link-as-file 0 '^\[OK\]' $W/l4
lk l5; (cd $D/plugins/modules && rm chain.py && echo x >chain.py); t link-as-other-file 1 'modified: plugins/modules/chain.py' $W/l5
lk l6; (cd $D/plugins && rm action && cp -R modules action); t directory-link-as-copy 0 '^\[OK\]' $W/l6
lk l7; (cd $D/plugins && rm action && cp -R modules action && echo x >action/a.py && echo x >action/new.py); t directory-link-tampered 1 'modified: plugins/action/a.py' $W/l7
lk l8 2.0.0; t branch-not-tag 1 '2.0.0 is not a tag' $W/l8
lk l9; mkdir -p $W/l9b/ansible_collections/acme; sed 's/"links"/"wrong"/' $D/MANIFEST.json >$W/m; cat $W/m >$D/MANIFEST.json; mv $D $W/l9b/ansible_collections/acme/wrong; t wrong-upstream 1 'is not the source of acme.wrong' $W/l9b

# A failing step must never be reported as OK
broken() { n=$1; sed "$2" "$V" >"$W/broken.sh"; k=$V; shift 2
  if cmp -s "$V" "$W/broken.sh"; then fail "$n: failure not simulated"; else V=$W/broken.sh; t "$n" "$@"; V=$k; fi; }
broken failed-comparison 's#^  awk -F .\\t. -v p="$PREFIX" .$#  false \&\& &#' 1 'comparison failed' $W/l2
broken failed-search 's#^  { find "$r/#  { false || find "$r/nothing/#' 1 'Incomplete' $W/l0
broken failed-sort 's#^sort -u #false #' 2 'cannot sort' $W/l0
broken lost-connection 's#repo cat-file blob#false#' 1 'repository unreachable' $W/l4
broken lost-connection-early 's#repo show#false#' 1 'cannot read' $W/l0
V=$O

echo; [ "$FAILS" -eq 0 ] || { echo "$FAILS failure(s)"; exit 1; }
echo "All tests passed"
