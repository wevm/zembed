#!/bin/sh
# tools/reference.sh [STEP] [ZIG_ARGUMENT...] - build the frozen Zig engine, release v0.46.1, and
# print the folder of its programs.
#
#   reference     every program (the default)
#   recorders     only the programs that `conform --replay` reads
#
# The Blood engine is compared with these programs. The release and its builds lie in
# ZEMBED_REFERENCE (default ~/.cache/zembed-reference/v0.46.1), never in this checkout. The files of
# tools/reference are laid over the release (tools/reference/reference.zig). A second run with the same
# overlay builds nothing.
#
# ZIG and WASM_OPT name the compiler and Binaryen's wasm-opt. Without either, tools/ci/install.sh
# fetches its pinned ones into the same folder. `sdk-store` links the system's SQLite.
set -eu
tag=v0.46.1
commit=397ee94141ec9ec62891925c5469ec8798361dab
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
home=${ZEMBED_REFERENCE:-$HOME/.cache/zembed-reference/$tag}
case $home in
"$root" | "$root"/*) echo "reference: $home lies in the checkout" >&2; exit 1 ;;
/*) ;;
*) echo "reference: ZEMBED_REFERENCE must be an absolute path" >&2; exit 1 ;;
esac
step=reference
case ${1:-} in
reference | recorders) step=$1; shift ;;
-* | '') ;;
*) sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 1 ;;
esac
sum() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

overlay=$(cd "$root/tools" && cat reference.sh reference/*.zig | sum)
stamp="$commit $overlay"
if [ "$(cat "$home/$step.stamp" 2>/dev/null)" = "$stamp" ]; then
  echo "$home/out/bin"
  exit 0
fi

source=$home/source
mkdir -p "$source"
if ! git -C "$source" cat-file -e "$commit" 2>/dev/null; then
  [ -d "$source/.git" ] || git init -q "$source"
  url=$(git -C "$root" remote get-url origin 2>/dev/null) || url=https://github.com/wevm/zembed.git
  git -C "$source" fetch -q --depth 1 "$url" "refs/tags/$tag"
  got=$(git -C "$source" rev-parse 'FETCH_HEAD^{commit}')
  [ "$got" = "$commit" ] || { echo "reference: $tag is $got, not $commit" >&2; exit 1; }
fi
git -C "$source" -c advice.detachedHead=false checkout -q -f "$commit"

if [ -z "${ZIG:-}" ] || [ -z "${WASM_OPT:-}" ]; then
  [ -f "$home/tools.env" ] || {
    "$root/tools/ci/install.sh" "$home/tools" >"$home/tools.new"
    mv "$home/tools.new" "$home/tools.env"
  }
  zig=$(sed -n 's/^ZIG=//p' "$home/tools.env")
  wasm_opt=$(sed -n 's/^WASM_OPT=//p' "$home/tools.env")
  ZIG=${ZIG:-$zig} WASM_OPT=${WASM_OPT:-$wasm_opt}
fi
[ "$("$ZIG" version)" = 0.17.1 ] || { echo "reference: $tag builds with Zig 0.17.1" >&2; exit 1; }

mkdir -p "$source/reference"
cp "$root"/tools/reference/*.zig "$source/reference/"
mv "$source/reference/reference.zig" "$source/reference.zig"
mv "$source/reference/natives.zig" "$source/src/python/reference_natives.zig"
# The runner of the release drives no other engine, so its successor takes its place.
mv "$source/reference/pyregr.zig" "$source/tools/pyregr.zig"
(cd "$source" && "$ZIG" build --build-file reference.zig "$step" -Doptimize=safe \
  "-Dwasm-opt=$WASM_OPT" --prefix "$home/out" "$@") >&2
echo "$stamp" >"$home/$step.stamp"
echo "$home/out/bin"
