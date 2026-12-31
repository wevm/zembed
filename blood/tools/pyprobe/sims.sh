#!/bin/sh
# blood/tools/pyprobe/sims.sh durability|budget FIRST COUNT [--trace] - run the schedules of sims.py on the C
# library of this tree, built without optimization.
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
cp -R "$root/blood" "$work/blood"
# What an image is recorded from: the prelude, the library and the engine that runs them.
sum=$(find "$root/src/cell/prelude.js" "$root/src/lib" "$root/blood/js" "$root/blood/apps/jsimage" -type f \
  | LC_ALL=C sort | xargs cat | sha256sum | cut -c1-16)
kept=${TMPDIR:-/tmp}/zembed-sims-realm-$sum
if [ ! -d "$kept" ]; then
  ln -s "$root/src" "$work/src"
  mkdir "$work/realm"
  (cd "$work/blood" && blood build apps/jsimage --release -o "$work/jsimage") >&2 || exit 3
  "$work/jsimage" record "$work" node "$work/realm" "" >&2 || exit 3
  "$work/jsimage" link "$work" node "$work/realm" >&2 || exit 3
  rm -rf "${TMPDIR:-/tmp}"/zembed-sims-realm-*
  cp -R "$work/blood/realm" "$kept"
fi
cp "$kept"/image.blood "$kept"/*.inc "$work/blood/realm/"
(cd "$work/blood" && blood build capi --dev --emit staticlib --rt-prefix zembed -o "$work/blood.a") >&2 || exit 3
cc -std=gnu2x -O1 -fPIC -I"$root/include" -shared -o "$work/zembed.so" "$root/blood/capi/abi.c" \
  -Wl,--whole-archive "$work/blood.a" -Wl,--no-whole-archive -lm -lpthread || exit 3
python3 "$root/blood/tools/pyprobe/sims.py" "$work/zembed.so" "$@"
