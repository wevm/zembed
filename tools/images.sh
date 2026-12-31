#!/bin/sh
# tools/images.sh realm IMAGE | python | empty - record the startup images that Blood programs link, with
# Blood programs alone.
#
#   realm IMAGE [english]          IMAGE is esnext, web or node, and `-intl` after it adds Intl and
#                                  Temporal. Writes src/realm/image.blood and src/realm/*.inc.
#                                  `english` links the locale files of English and its regions alone.
#   python                         Writes src/pylib/lib.blood and image.blood.
#   empty                          Writes stand-ins for missing files, so a fresh checkout builds the
#                                  programs that start no cell, such as src/apps/repo.
#
# Git ignores these files. The realm comes from src/apps/jsimage, and the Python image from
# src/apps/pyimage. ZEMBED_REALM_DIR names a directory that keeps the recorded files. ZEMBED_CONTRACT and
# ZEMBED_SCRIPTS (paths without spaces) add a host's own contract and setup scripts.
set -eu
usage() { sed -n '2,17s/^# \{0,1\}//p' "$0" >&2; exit 1; }
[ $# -ge 1 ] || usage
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-images.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
build() { (cd "$root" && blood build "src/apps/$1" --release -o "$work/$1"); }

# Blood loads every package of the workspace, so a fresh checkout starts with an empty realm image and
# with the Python sources. jsimage and pyimage link neither.
[ -f "$root/src/pylib/lib.blood" ] || python3 "$root/tools/pylib/pylib.py"
[ -f "$root/src/realm/image.blood" ] || cat >"$root/src/realm/image.blood" <<'END'
// Written by tools/images.sh for a checkout without an image. No cell starts from it.
namespace realm

pub const ENGINE: u64 = 0
pub const PRELUDE: u32 = 0
pub const PACKED_PRELUDE: u32 = 0
pub const LIB: u32 = 0
pub const INTL: bool = false
pub const HAS_SCRIPTS: bool = false
pub const SCRIPTS: [u8; 1] = b"\0"
const LOCALES: [Place; 3] = [Place { from: 0, to: 0 }, Place { from: 0, to: 0 }, Place { from: 0, to: 0 }]
pub const LOCALE_SUMS: [u8; 0] = b""
END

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
  python3 "$root/tools/pylib/pylib.py"
  build pyimage
  "$work/pyimage" "$work/python.img"
  python3 "$root/tools/pylib/pylib.py" "$work/python.img"
  ;;
empty) [ $# -eq 1 ] || usage ;;
*) usage ;;
esac
