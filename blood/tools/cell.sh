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
clang=${ZEMBED_CLANG:-clang-22}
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
    # Zig keeps musl as source and builds it for a link, whose command names the files.
    export BLOOD_MUSL_SYSROOT="$work/musl"
    headers=$BLOOD_MUSL_SYSROOT/usr/include/$1 libs=$BLOOD_MUSL_SYSROOT/usr/lib/$1
    mkdir -p "$headers" "$libs"
    for name in any-linux-any "$arch-linux-any" generic-musl "$1"; do cp -R "$lib/include/$name/." "$headers"; done
    echo 'int main(void) { return 0; }' >"$work/main.c"
    zig build-exe -target "$1" -lc --verbose-link "$work/main.c" -femit-bin="$work/main" 2>&1 | tr ' ' '\n' >"$work/files"
    cp "$(grep '/crt1\.o$' "$work/files")" "$libs/crt1.o"
    { echo "create $libs/libc.a"; grep -E '/lib(c|zigc|compiler_rt)\.a$' "$work/files" | sed 's/^/addlib /'; echo save; echo end; } |
      "${ZEMBED_AR:-llvm-ar-22}" -M
    # `libc.a` above holds all of musl and the compiler's functions, so the rest that Clang names is empty.
    for name in m pthread dl rt gcc gcc_eh; do "${ZEMBED_AR:-llvm-ar-22}" rcs "$libs/lib$name.a"; done
    for name in crti crtn crtbeginT crtend; do "$clang" --target="$1" -xc -c /dev/null -o "$libs/$name.o"; done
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
# Zig gives its cell the same 16 MiB stack.
"${ZEMBED_LD64:-ld64.lld-22}" -arch $apple -platform_version macos $version $version -dead_strip -S -x -stack_size 0x1000000 \
  -order_file "$work/order" -o "$out" "$work"/objects/* "$work/libSystem.tbd"
