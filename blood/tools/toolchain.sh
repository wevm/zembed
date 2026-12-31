#!/bin/sh
# blood/tools/toolchain.sh [DIST] - install the Blood compiler Zembed pins: the wevm/blood fork.
#
# DIST is a folder with the archive and SHA256SUMS.txt of an earlier build of the pinned commit.
# Without it the script builds the commit, about 17 minutes on 4 cores, and needs clang and lld 22
# ($BLOOD_CC). It replaces the 0.0.28 release in ~/.blood, since the fork keeps that version number.
set -eu
commit=b6d9ae1c3b8419cce15c15df02f9bf55a72cfb2a
version=0.0.28
home=$HOME/.blood/toolchains/v$version
stamp=$home/zembed-commit

if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$commit" ]; then exit 0; fi

work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-blood.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
git init -q "$work/blood"
git -C "$work/blood" fetch -q --depth 1 https://github.com/wevm/blood "$commit"
git -C "$work/blood" checkout -q FETCH_HEAD

dist=${1:-}
if [ -z "$dist" ]; then
    dist=$work/dist
    # The fork's branch and script had the name `zembed` until its rename to `dev-wevm`.
    build=$work/blood/tools/build-wevm-toolchain.sh
    [ -f "$build" ] || build=$work/blood/tools/build-zembed-toolchain.sh
    sh "$build" "$dist"
fi
set -- "$dist"/blood-"$version"-*.tar.gz
[ $# -eq 1 ] && [ -f "$1" ] || { echo "toolchain: no single archive in $dist" >&2; exit 1; }

rm -rf "$home"
sh "$work/blood/tools/install/install.sh" --version "$version" --repo wevm/blood \
    --archive "$1" --checksums "$dist/SHA256SUMS.txt"
case "$("$HOME/.blood/bin/blood" --version)" in
    *"wevm/blood "*) echo "$commit" >"$stamp" ;;
    *) echo "toolchain: the installed compiler is not the fork" >&2; exit 1 ;;
esac
