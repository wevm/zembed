#!/bin/sh
# blood/tools/cell.sh TARGET OUT - build the standalone cell that a release ships.
#
# TARGET is x86_64-linux-musl, aarch64-linux-musl, x86_64-macos or aarch64-macos, as the release
# workflow names them. Every function follows `order/functions.txt`: its place in the text, and
# whether it compiles for speed or for size.
#
# Run it from anywhere, on Linux, after `blood/tools/images.sh realm esnext`. It needs the pinned
# `blood` (blood/tools/toolchain.sh) and `zig` on PATH, LLVM 22's tools, and musl-dev for this
# system's processor. Zig supplies musl for the other processor, and the headers and the symbol list
# of macOS.
set -eu
[ $# -eq 2 ] || { sed -n '2,11s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
blood=$(CDPATH='' cd "$tools/.." && pwd)
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-cell.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

# The macOS version is that of the Zig cell. A release runs on every processor of its architecture.
export BLOOD_CPU=generic BLOOD_CC="$tools/order/clang"
arch=${1%%-*}
case $1 in
x86_64-linux-musl | aarch64-linux-musl) target=$arch-unknown-linux-musl ;;
x86_64-macos) target=macos-x64 apple=x86_64 ;;
aarch64-macos) target=macos-arm64 apple=arm64 ;;
*) echo "cell: no cell for target $1" >&2; exit 1 ;;
esac
version=15.0
lib=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')/libc

if [ -z "${apple:-}" ]; then
  if [ "$(uname -m)" != "$arch" ] && [ -z "${BLOOD_MUSL_SYSROOT:-}" ]; then
    "$tools/link/musl" "$1" "$work/musl"
    export BLOOD_MUSL_SYSROOT="$work/musl"
  fi
  (cd "$blood" && blood build apps/zembed_cell --release --strip-blame --target "$target" -o "$out")
  exit
fi

# Blood links for macOS with the programs of a Mac. Each object is complete before that link, so
# `link/clang` keeps them, compiles through `order/clang`, and names Zig's headers.
printf '#!/bin/sh\nunset ZEMBED_CLANG\nexec "%s" "$@"\n' "$tools/order/clang" >"$work/clang"
chmod +x "$work/clang"
mkdir "$work/objects"
(cd "$blood" && BLOOD_CC="$tools/link/clang" ZEMBED_CLANG="$work/clang" ZEMBED_OBJECTS="$work/objects" \
  ZEMBED_TRIPLE="$apple-apple-macosx$version.0" ZEMBED_HEADERS="$lib/include/any-darwin-any" \
  BLOOD_CACHE_DIR="$work/cache" \
  blood build apps/zembed_cell --release --strip-blame --target "$target" -o "$work/linked") >"$work/log" 2>&1 ||
  grep -Eq 'native link failed|codesign' "$work/log" || { cat "$work/log" >&2; exit 1; }

# `order/clang` orders the functions of a Linux link the same way. A macOS symbol starts with `_`.
"${ZEMBED_NM:-llvm-nm-22}" --defined-only --just-symbol-name "$work"/objects/* 2>/dev/null |
  awk 'NR == FNR {
      if ($0 !~ /^_(__)?blood/) next
      stem = substr($0, 2); sub(/[_$][0-9a-f]+$/, "", stem); sub(/_[0-9a-f]+$/, "", stem)
      names[stem] = names[stem] $0 "\n"; next }
    { printf "%s", ($1 in names) ? names[$1] : "_" $1 "\n" }' - "$tools/order/functions.txt" >"$work/order"
sed -E "s/, *arm64e.x1-[a-z]+//g; s/arm64e.x1-[a-z]+,? *//g; s/arm64e-macos/arm64-macos/g" \
  "$lib/darwin/libSystem.tbd" >"$work/libSystem.tbd"
"${ZEMBED_LD64:-ld64.lld-22}" -arch $apple -platform_version macos $version $version -dead_strip -S -x \
  -order_file "$work/order" -o "$out" "$work"/objects/* "$work/libSystem.tbd"
