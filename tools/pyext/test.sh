#!/bin/sh
# tools/pyext/test.sh [-k TEXT] - run the tests of `pyext` on the extension of tests/python/capi/ext
# and on the one in src/pyext/model, whose functions are the steps of the protocol model. With -k, run
# those whose name holds TEXT, without the ones that follow the model.
#
# The tests link C, so they run in a copy of the workspace that apply.sh prepared. An exit code of 3 means that the
# copy does not build, so a planted bug (specs/python/001-c-api/tla/mutations.json) shows nothing. It
# needs what release.sh needs for this system.
set -eu
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
tree=$(mktemp -d "${TMPDIR:-/tmp}/zembed-pyext-test.XXXXXX")
trap 'rm -rf "$tree"' EXIT
trap 'exit 130' INT TERM
# The copy's cache goes with it. The compiler keeps one for each path, and the path is new each time.
export ZEMBED_CAPI_CHECK=1 BLOOD_CACHE_DIR="$tree/cache"

"$root/tools/copy.sh" "$tree/copy"
# fuzz_tests.blood reads its corpus.
ln -s "$root/tests" "$tree/copy/tests"
mkdir "$tree/ext"
ln -s "$root"/tests/python/capi/ext/* "$root"/src/pyext/model/* "$tree/ext"
"$here/apply.sh" "$tree/copy" "$tree/ext" -Doptimize=ReleaseSafe || exit 3
cd "$tree/copy"
blood check pyext || exit 3
# Blood keeps a passing verdict without a look at the archive.
export BLOOD_NO_VERDICT_CACHE=1
# A search (--fuzz, --seeds) refuses a time limit for every test.
case " $*" in *" --fuzz"* | *" --seed"*) limit= ;; *) limit='--timeout 300' ;; esac
# shellcheck disable=SC2086
blood test pyext --skip-tag conform $limit "$@"
# The conformance follows 32,691 paths, in 1 minute with `--release` and 4 without it.
[ $# -gt 0 ] || blood test pyext --tag conform --release --timeout 600
