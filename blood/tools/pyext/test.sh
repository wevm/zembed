#!/bin/sh
# blood/tools/pyext/test.sh [-k TEXT] - run the tests of `pyext` on the extension of tests/python/capi/ext, or
# those whose name holds TEXT.
#
# The tests link C, so they run in a copy of `blood` that apply.sh prepared. An exit code of 3 means that the
# copy does not build, so a planted bug (specs/python/001-c-api/tla/blood.mutations.json) shows nothing. It
# needs what release.sh needs for this system.
set -eu
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$here/../../.." && pwd)
tree=$(mktemp -d "${TMPDIR:-/tmp}/zembed-pyext-test.XXXXXX")
trap 'rm -rf "$tree"' EXIT
trap 'exit 130' INT TERM
# The copy's cache goes with it. The compiler keeps one for each path, and the path is new each time.
export ZEMBED_CAPI_CHECK=1 BLOOD_CACHE_DIR="$tree/cache"

cp -R "$root/blood" "$tree/blood"
"$here/apply.sh" "$tree/blood" "$root/tests/python/capi/ext" -Doptimize=ReleaseSafe || exit 3
cd "$tree/blood"
blood check pyext || exit 3
# Blood keeps a passing verdict without a look at the archive.
BLOOD_NO_VERDICT_CACHE=1 blood test pyext "$@"
