#!/bin/sh
# tools/pyext/apply.sh TREE DIR [ZIG_OPTION...] - link the C extension directories in DIR into a copy
# of the workspace (tools/copy.sh).
#
# build.zig beside this file compiles the objects, with the C half of the bridge in src/pyext/c as one
# more directory, into an archive that the package `pyext` links. The tree then names the extensions
# (src/python/features.blood), and its C library serves them. Set ZEMBED_CAPI_CHECK=1 for the red zones of a
# test build.
set -eu
[ $# -ge 2 ] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 1; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
tree=$(CDPATH='' cd "$1" && pwd)
dir=$(CDPATH='' cd "$2" && pwd)
shift 2
[ "$tree" != "$root" ] || { echo "pyext: $tree is not a copy" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-pyext.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

# Zig's cache knows a source by its path, so a later build of the same directory finds its sources where the
# last one did.
sources=$root/.zig-cache/pyext-$(echo "$dir $*" | cksum | cut -d' ' -f1)
rm -rf "$sources"
mkdir -p "$sources"
names=
count=0
for name in $(cd "$dir" && ls -d ./*/ | sed 's#^\./##; s#/$##' | LC_ALL=C sort); do
  ln -s "$dir/$name" "$sources/$name"
  # A name with a `-` is a library that no registry entry names.
  case $name in *-*) continue ;; esac
  names="$names\"$name\", "
  count=$((count + 1))
done
[ $count -gt 0 ] || { echo "pyext: $dir holds no extension" >&2; exit 1; }
cp -r "$root/src/pyext/c" "$sources/zembed-bridge"
ln -s "$root/src/python/capi" "$sources/zembed-bridge/capi"
# Zig's compiler writes no dependency file for a source with `#embed`, so the bytes are a C text.
od -An -v -tu1 "$root/src/python/capi/helpers.py" | sed 's/  */,/g; s/^,//; s/$/,/' >"$sources/zembed-bridge/helpers.inc"
echo "ZEMBED_CAPI_CHECK=${ZEMBED_CAPI_CHECK:-0}" >"$sources/zembed-bridge/defines"
zig build --build-file "$here/build.zig" --cache-dir "$root/.zig-cache" -Droot="$root" -Dpy-ext="$sources" \
  --prefix "$work/out" "$@"
mkdir -p "$tree/src/pyext/lib"
# On wasm the C runtime is an archive of its own.
{
  echo "create $work/libpyext.a"
  for archive in "$work"/out/lib/*; do echo "addlib $archive"; done
  printf 'save\nend\n'
} | zig ar -M
mv "$work/libpyext.a" "$tree/src/pyext/lib"

edit() {
  sed "$2" "$tree/$1" >"$work/edited"
  ! cmp -s "$work/edited" "$tree/$1" || { echo "pyext: $1 has no line to edit" >&2; exit 1; }
  cp "$work/edited" "$tree/$1"
}
# Only this tree has the packages that need the archive.
edit workspace.blood 's#"src/python", #"src/pyext", &#; s#"src/apps/py_probe", #"src/apps/py_ext", &#'
edit src/python/features.blood "s/EXTENSION_NAMES: \[str; 0\] = \[\]/EXTENSION_NAMES: [str; $count] = [${names%, }]/"
edit src/python/vm.blood 's/^    ext: \[Ext; 0\] = \[\]$/    ext: [Ext; 1] = [Ext {}]/'
# The library's exports provide the bridge wherever they provide the pages, and its host runs the calls.
edit src/capi/package.blood 's/^\( *\)Dep { name: "realm"/\1Dep { name: "pyext", allow_ffi: true },\n&/; s/^    deps: \[$/&\n        Dep { name: "python" },/'
for file in "$tree"/src/capi/*.blood; do
  case $file in */package.blood) continue ;; esac
  sed 's/\bpages\.Sys\([ ,]\)/pages.Sys, pyext.Bridge\1/' "$file" >"$work/edited"
  cp "$work/edited" "$file"
done
edit src/capi/host.blood 's/^    fn now() -> i64 { Shim.now() }$/    fn extension(mut machine: python.Machine, serve: (python.Ask) -> python.Reply) { pyext.serve(mut machine, serve) }\n&/'
