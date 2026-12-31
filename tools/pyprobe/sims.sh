#!/bin/sh
# tools/pyprobe/sims.sh durability|budget FIRST COUNT... [--trace] - run the schedules of sims.py on the C
# library of this tree, built without optimization. Several triples share one build.
#
# The schedules of synchronous calls need the `node` image, and most programs another, so this builds a copy of
# the tree and records the image there. It keeps the recorded image in /tmp for its next run. It needs Python 3
# and a C compiler. An exit code of 3 means that the library does not build.
set -eu
[ $# -ge 3 ] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 3; }
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-sims.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
# The copy's cache goes with it. The compiler keeps one for each path, and the path is new each time.
export BLOOD_CACHE_DIR="$work/cache"
"$root/tools/copy.sh" "$work/tree"
# What an image is recorded from: the prelude, the library and the engine that runs them.
sum=$(find "$root/src/cell/prelude.js" "$root/src/lib" "$root/src/js" "$root/src/apps/jsimage" -type f \
  | LC_ALL=C sort | xargs cat | sha256sum | cut -c1-16)
kept=${TMPDIR:-/tmp}/zembed-sims-realm-$sum
if [ ! -d "$kept" ]; then
  mkdir "$work/realm"
  (cd "$work/tree" && blood build src/apps/jsimage --release -o "$work/jsimage") >&2 || exit 3
  "$work/jsimage" record "$work/tree" node "$work/realm" "" >&2 || exit 3
  "$work/jsimage" link "$work/tree" node "$work/realm" >&2 || exit 3
  rm -rf "${TMPDIR:-/tmp}"/zembed-sims-realm-*
  cp -R "$work/tree/src/realm" "$kept"
fi
cp "$kept"/image.blood "$kept"/*.inc "$work/tree/src/realm/"
(cd "$work/tree" && blood build src/capi --dev --emit staticlib --rt-prefix zembed -o "$work/blood.a") >&2 || exit 3
# The library takes every object of the archive, which a Mac's linker asks for by another name.
all=-Wl,--whole-archive none=-Wl,--no-whole-archive
[ "$(uname -s)" != Darwin ] || all=-Wl,-all_load none=
# shellcheck disable=SC2086
cc -std=gnu2x -O1 -fPIC -I"$root/include" -shared -o "$work/zembed.so" "$root/src/capi/abi.c" \
  $all "$work/blood.a" $none -lm -lpthread || exit 3
while [ $# -ge 3 ]; do
  trace=
  [ "${4:-}" != --trace ] || trace=--trace
  python3 "$root/tools/pyprobe/sims.py" "$work/zembed.so" "$1" "$2" "$3" $trace
  shift 3
done
