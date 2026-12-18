#!/bin/bash
# Test scripts/release.sh of libnvme 1.x and nvme-cli 2.x, see
# nvmelab/release.py. Runs as root in a container; the trees are in
# /trees/libnvme and /trees/nvme-cli (optional), with their tags.

TREES=/trees
W=$(mktemp -d)
OUT=$W/out
FAILED=0

ok() { echo "ok    $*"; }
bad() {
	echo "FAIL  $*"
	FAILED=1
	[ -s "$OUT" ] && tail -n 15 "$OUT" | sed 's/^/      | /'
}
die() { echo "release-test: $*" >&2; exit 2; }

# ck TEXT COMMAND...: a check
ck() {
	local text=$1
	shift
	if "$@"; then ok "$text"; else bad "$text"; fi
}

# release ANSWER [OPTION...] VERSION: run release.sh, output in $OUT
release() {
	local answer=$1
	shift
	echo "$answer" | scripts/release.sh "$@" > "$OUT" 2>&1
}

setup_git() {
	export HOME=$W/home
	mkdir -p "$HOME"
	cat > "$W/gpg" <<-'GPG'
	#!/bin/sh
	cat > /dev/null
	echo "[GNUPG:] SIG_CREATED D 1 8 00 1 X" >&2
	echo "-----BEGIN PGP SIGNATURE-----"
	echo "-----END PGP SIGNATURE-----"
	GPG
	chmod +x "$W/gpg"
	git config --global gpg.program "$W/gpg"
	git config --global safe.directory '*'
	git config --global user.name 'Release Test'
	git config --global user.email release-test@example.com
	git config --global advice.detachedHead false
	git config --global init.defaultBranch none
	# the wrap file gets a path as its url
	git config --global protocol.file.allow always
}

# clone NAME BRANCH: the tree with its uncommitted changes, on BRANCH in
# $W/NAME, with the bare remote $W/NAME.git
clone() {
	local src=$TREES/$1 dst=$W/$1

	git clone -q "$src" "$dst" || die "can't clone $src"
	cd "$dst" || exit 2
	git checkout -q -B "$2"
	git -C "$src" diff --binary HEAD > "$W/diff"
	if [ -s "$W/diff" ]; then
		git apply --index "$W/diff" || die "can't apply the changes"
	fi
	(cd "$src" && git ls-files -z -o --exclude-standard \
		-x '.build*' | tar --null -T - -cf -) | tar -xf -
	git add -A
	git diff --cached --quiet || git commit -qm 'uncommitted changes'
	git clone -q --bare "$dst" "$dst.git"
	git remote set-url origin "$dst.git"
	git fetch -q origin
}

last_tag() { git describe --abbrev=0 --match 'v[0-9]*' 2> /dev/null; }

# the version after the last one: v1.16.2 -> v1.17
next_version() {
	local major minor

	IFS=. read -r major minor _ <<< "${1#v}"
	echo "v$major.$((minor + 1))"
}

unchanged() {
	[ "$(git rev-parse HEAD)" = "$HEAD" ] &&
		[ -z "$(git tag -l v88.8)" ] && [ -z "$(git status -s)" ]
}

# aborts TEXT COMMAND...: it fails and leaves the tree as it was
aborts() {
	local text=$1
	shift
	if "$@"; then
		bad "$text: release.sh succeeded"
	elif unchanged; then
		ok "$text"
	else
		bad "$text: the tree changed"
	fi
	git reset -q --hard "$HEAD"
	git clean -fdq
	git tag -d v88.8 > /dev/null 2>&1
}

# failure_cases NAME BRANCH DOCDIR
failure_cases() {
	local tag old rc

	HEAD=$(git rev-parse HEAD)

	echo x >> README.md
	release y -l -d v88.8
	rc=$?
	if [ $rc != 0 ] && ! git diff --quiet &&
	   [ "$(git rev-parse HEAD)" = "$HEAD" ]; then
		ok "$1: a dirty tree aborts and keeps the change"
	else
		bad "$1: a dirty tree aborts and keeps the change"
	fi
	git reset -q --hard "$HEAD"
	git tag -d v88.8 > /dev/null 2>&1

	aborts "$1: a bad version" release y v88.x
	aborts "$1: a bad option" release y -z

	git checkout -q -b other
	aborts "$1: another branch" release y -l -d v88.8
	git checkout -q "$2"
	git branch -qD other

	tag=$(last_tag)
	old=$(git rev-parse "$tag")
	aborts "$1: an existing tag" release y -l -d "$tag"
	ck "$1: the existing tag stays" \
		test "$(git rev-parse -q --verify "$tag")" = "$old"

	aborts "$1: an unreachable remote" \
		release y -l -d -r /nonexistent v88.8

	release n -l -d v88.8
	ck "$1: the answer 'n' takes the release back" unchanged
	git reset -q --hard "$HEAD"
	git tag -d v88.8 > /dev/null 2>&1

	printf '#!/bin/sh\ntouch %s/new-page\nexit 1\n' "$3" \
		> scripts/update-docs.sh
	git commit -qam 'failing update-docs.sh'
	HEAD=$(git rev-parse HEAD)
	aborts "$1: failing documentation" release y -l v88.8
	git reset -q --hard HEAD^
}

# pushed NAME BRANCH VERSION, called through ck
# shellcheck disable=SC2317,SC2329
pushed() {
	[ "$(git -C "$W/$1.git" rev-parse "refs/heads/$2")" = \
	  "$(git -C "$W/$1.git" rev-parse "refs/tags/$3^{}")" ]
}

# do_release NAME BRANCH VERSION
do_release() {
	local opts=()

	[ -n "$NO_DOCS" ] && opts=(-d)
	if release y "${opts[@]}" "$3"; then
		ok "$1: release $3"
	else
		bad "$1: release $3"
		return 1
	fi
	: > "$OUT"
	ck "$1: branch $2 and tag pushed" pushed "$1" "$2" "$3"
	ck "$1: the tree is clean" test -z "$(git status -s)"
	ck "$1: meson.build has the version" \
		grep -q "^ *version: '${3#v}'," meson.build
}

unreleased_symbols() {
	awk '/_UNRELEASED/ { u = 1; next } u && /}/ { u = 0 }
	     u && /;/ { print $1 }' src/*.map | tr -d ';'
}

test_libnvme() {
	local tag symbols missing node s

	clone libnvme master
	tag=$(last_tag) || die 'libnvme: no version tag (lab sync brings them)'
	LIB_VERSION=$(next_version "$tag")
	echo "libnvme: $tag, next $LIB_VERSION"
	failure_cases libnvme master doc

	symbols=$(unreleased_symbols)
	HEAD=$(git rev-parse HEAD)
	git clone -q --bare . "$W/rc.git"
	if release y -d -r "$W/rc.git" "$LIB_VERSION-rc1" &&
	   [ "$(unreleased_symbols)" = "$symbols" ]; then
		ok 'libnvme: the symbols of a release candidate stay unreleased'
	else
		bad 'libnvme: the symbols of a release candidate stay unreleased'
	fi
	git reset -q --hard "$HEAD"
	git tag -d "$LIB_VERSION-rc1" > /dev/null 2>&1

	do_release libnvme master "$LIB_VERSION" || return
	ck 'libnvme: no unreleased symbols left' \
		test -z "$(unreleased_symbols)"
	if ! { meson setup "$W/build" && meson compile -C "$W/build"; } \
	   > "$OUT" 2>&1; then
		bad 'libnvme: the release builds'
		return
	fi
	ck 'libnvme: the release builds' true
	objdump -T "$W"/build/src/libnvme*.so > "$W/dynsym"
	missing=
	node=${LIB_VERSION#v}
	node="LIBNVME(_MI)?_${node//./_}"
	for s in $symbols; do
		grep -Eq " $node +$s\$" "$W/dynsym" || missing="$missing $s"
	done
	ck "libnvme: new symbols have the version of the release$missing" \
		test -z "$missing"
}

test_cli() {
	local tag version wrap=subprojects/libnvme.wrap branch=nvme-cli-2.x

	clone nvme-cli $branch
	tag=$(last_tag) || die 'nvme-cli: no version tag (lab sync brings them)'
	version=$(next_version "$tag")
	echo "nvme-cli: $tag, next $version"
	failure_cases nvme-cli $branch Documentation

	if ! git -C "$W/libnvme.git" rev-parse -q --verify \
	   "refs/tags/$LIB_VERSION" > /dev/null; then
		bad 'nvme-cli: no libnvme release to use'
		return
	fi
	sed -i "s|^url = .*|url = $W/libnvme.git|
		s|^revision = .*|revision = $(git -C "$W/libnvme.git" \
			rev-parse "$LIB_VERSION~1")|" $wrap
	git commit -qam 'wrap: an untagged libnvme'
	HEAD=$(git rev-parse HEAD)
	aborts 'nvme-cli: an untagged libnvme in the wrap' release y -d v88.8

	sed -i "s|^revision = .*|revision = $(git -C "$W/libnvme.git" \
		rev-parse "$LIB_VERSION^{}")|" $wrap
	git commit -qam 'wrap: the new libnvme'
	rm -rf subprojects/libnvme
	do_release nvme-cli $branch "$version" || return
	ck 'nvme-cli: requires the new libnvme' \
		grep -q "dependency('libnvme', version: '>=${LIB_VERSION#v}'" \
		meson.build

	scripts/build.sh static > "$OUT" 2>&1
	ck 'nvme-cli: the static binary has the version' \
		grep -q "nvme version ${version#v} " \
		<(.build-ci/nvme version 2>&1)
}

trap 'rm -rf "$W"' EXIT
setup_git
test_libnvme
[ -d $TREES/nvme-cli ] && test_cli
exit $FAILED
