#!/bin/sh
# blood/tools/images.sh realm IMAGE | python - record the startup images that Blood programs link, with
# Blood programs alone.
#
#   realm IMAGE [english]          IMAGE is esnext, web or node, and `-intl` after it adds Intl and
#                                  Temporal. Writes blood/realm/image.blood and blood/realm/*.inc.
#                                  `english` links the locale files of English and its regions alone.
#   python                         Writes blood/pylib/lib.blood and image.blood.
#
# Git ignores these files. The realm comes from blood/apps/jsimage, which records the files that
# `zig build realm` installs, and the Python image from blood/apps/pyimage. ZEMBED_REALM_DIR names a
# directory that keeps the recorded files. ZEMBED_CONTRACT and ZEMBED_SCRIPTS (paths without spaces)
# add a host's own contract and setup scripts, as `-Dimage-contract` and `-Dimage-script` do.
set -eu
usage() { sed -n '2,15s/^# \{0,1\}//p' "$0" >&2; exit 1; }
[ $# -ge 1 ] || usage
root=$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-images.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
build() { (cd "$root/blood" && blood build "apps/$1" --release -o "$work/$1"); }

case $1 in
realm)
  [ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$3" = english ]; } || usage
  dir=${ZEMBED_REALM_DIR:-$work/realm}
  mkdir -p "$dir"
  build jsimage
  # shellcheck disable=SC2086
  "$work/jsimage" record "$root" "$2" "$dir" "${ZEMBED_CONTRACT:-}" ${ZEMBED_SCRIPTS:-}
  "$work/jsimage" link "$root" "$2" "$dir" ${3+"$3"}
  ;;
python)
  [ $# -eq 1 ] || usage
  # A machine that boots needs the sources but no image, so `pyimage` links an empty one.
  python3 "$root/blood/tools/pylib/pylib.py"
  build pyimage
  "$work/pyimage" "$work/python.img"
  python3 "$root/blood/tools/pylib/pylib.py" "$work/python.img"
  ;;
*) usage ;;
esac
