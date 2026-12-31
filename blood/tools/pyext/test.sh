#!/bin/sh
# blood/tools/pyext/test.sh [mutate [ID]] - run the tests of `pyext` on the extension of tests/python/capi/ext.
#
# The tests link C, so they run in a copy of `blood` that apply.sh prepared. `mutate` plants each bug of
# mutations.tsv in the copy, or the one named ID, and requires a test to fail. It needs what
# release.sh needs for this system.
set -eu
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$here/../../.." && pwd)
tree=$(mktemp -d "${TMPDIR:-/tmp}/zembed-pyext-test.XXXXXX")
trap 'rm -rf "$tree"' EXIT
trap 'exit 130' INT TERM
export ZEMBED_CAPI_CHECK=1

# The bridge's C is compiled from the root, so a bug in C goes there for one build.
prepare() {
  rm -rf "$tree/blood"
  cp -R "$root/blood" "$tree/blood"
  ZEMBED_PYEXT_C=${1:-$root/blood/pyext/c} "$here/apply.sh" "$tree/blood" "$root/tests/python/capi/ext" -Doptimize=ReleaseSafe
}
# Blood keeps a passing verdict without a look at the archive.
tests() { (cd "$tree/blood" && BLOOD_NO_VERDICT_CACHE=1 blood test pyext); }

if [ "${1:-}" != mutate ]; then
  prepare
  tests
  exit
fi

tab=$(printf '\t')
missed=
grep -v '^#' "$here/mutations.tsv" >"$tree/table"
while IFS=$tab read -r id law file edit <&3; do
  [ -z "${2:-}" ] || [ "$2" = "$id" ] || continue
  sed "$edit" "$root/blood/$file" >"$tree/planted"
  if cmp -s "$tree/planted" "$root/blood/$file"; then echo "pyext: $id changes nothing in $file" >&2; exit 1; fi
  case $file in
  *.c)
    rm -rf "$tree/c"
    cp -R "$root/blood/pyext/c" "$tree/c"
    cp "$tree/planted" "$tree/c/${file##*/}"
    prepare "$tree/c"
    ;;
  *)
    prepare
    cp "$tree/planted" "$tree/blood/$file"
    ;;
  esac
  (cd "$tree/blood" && blood check pyext) || { echo "pyext: $id does not compile" >&2; exit 1; }
  if tests >"$tree/log" 2>&1; then missed="$missed $id"; else echo "pyext: $id is caught ($law)"; fi
done 3<"$tree/table"
[ -z "$missed" ] || { echo "pyext: missed$missed" >&2; exit 1; }
