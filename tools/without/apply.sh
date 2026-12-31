#!/bin/sh
# blood/tools/without/apply.sh TREE none|sh|py - leave interpreters out of a copy of `blood`.
#
# A library holds the shell with `sh`, the shell and Python with `py`, or neither with `none`, as
# `-Dcore-interpreters` selects for the Zig library. The files here stand in for the packages that
# the library lacks. Their `AVAILABLE` is false, so the runtime refuses the tool, and none of the
# package's code links.
set -eu
[ $# -eq 2 ] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 1; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
tree=$1
case $2 in py) exit 0 ;; none | sh) ;; *) echo "without: no interpreters named $2" >&2; exit 1 ;; esac
[ "$tree" != "$(dirname "$(dirname "$here")")" ] || { echo "without: $tree is not a copy" >&2; exit 1; }

# Leaves out the programs that depend on package $1. Blood loads each member of the workspace.
programs() {
  grep -l "\"$1\"" "$tree"/apps/*/package.blood | while read -r file; do
    app=$(basename "$(dirname "$file")")
    rm -rf "$tree/apps/$app"
    sed -i.all "s#\"apps/$app\", ##; s#, \"apps/$app\"\]#]#" "$tree/workspace.blood"
  done
  rm -f "$tree/workspace.blood.all"
}

# The shell calls Python's DEFLATE codec, so its files stay.
programs python
mkdir "$tree/python.new"
mv "$tree/python/package.blood" "$tree/python/deflate" "$tree/python.new"
rm -rf "$tree/python"
mv "$tree/python.new" "$tree/python"
cp "$here/python.blood" "$tree/python/core.blood"
cp "$here/python_host.blood" "$tree/python/host.blood"
[ "$2" = none ] || exit 0
programs shell
mv "$tree/shell/package.blood" "$tree/shell.package"
rm -rf "$tree/shell"
mkdir "$tree/shell"
mv "$tree/shell.package" "$tree/shell/package.blood"
cp "$here/shell.blood" "$tree/shell/shell.blood"
