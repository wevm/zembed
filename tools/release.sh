#!/bin/sh
# tools/release.sh TARGET OUT - build the runtime core as the library one SDK links.
#
# TARGET is a Rust target, whose library `bindings/rust` links, or a Swift one, whose library goes
# into the xcframework with SQLite:
#
#   x86_64-unknown-linux-gnu    x86_64-apple-darwin     x86_64-pc-windows-msvc     macos-arm64
#   aarch64-unknown-linux-gnu   aarch64-apple-darwin    aarch64-pc-windows-msvc    macos-x86_64
#   x86_64-unknown-linux-musl   ios-arm64               wasm32-unknown-unknown
#   aarch64-unknown-linux-musl  ios-arm64-simulator
#
# Run it from anywhere, on Linux or a Mac, after `tools/images.sh realm IMAGE`, which selects the
# image the library holds, and `tools/images.sh python`. It needs the pinned `blood`
# (tools/toolchain.sh) and `zig` on PATH, whose C headers stand in for Apple's and Microsoft's
# SDKs, and LLVM 22's tools.
# ZEMBED_SQLITE=1 or 0 overrides whether the library opens SQLite stores. ZEMBED_INTERPRETERS=none or
# sh leaves the shell and Python, or Python alone, out of the library (tools/without/apply.sh).
# ZEMBED_PY_EXT names a directory of C extensions that a Linux library links into
# Python (tools/pyext/apply.sh). ZEMBED_SYMBOLS=1 keeps the line tables of an
# ELF library, for tools/coverage.sh.
set -eu
[ $# -eq 2 ] || { sed -n '2,20s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
clang=${ZEMBED_CLANG:-clang-22}
nm=${ZEMBED_NM:-llvm-nm-22}
readelf=${ZEMBED_READELF:-llvm-readelf-22}
ar=${ZEMBED_AR:-llvm-ar-22}
objcopy=${ZEMBED_OBJCOPY:-llvm-objcopy-22}
ld=${ZEMBED_LD:-ld.lld-22}

# `target` is Blood's name, `format` the object format, and `triple` Clang's for `abi.c`.
sqlite=0
case $1 in
x86_64-unknown-linux-gnu | x86_64-unknown-linux-musl) format=elf target=$1 triple=x86_64-linux-${1##*-} ;;
aarch64-unknown-linux-gnu | aarch64-unknown-linux-musl) format=elf target=$1 triple=aarch64-linux-${1##*-} ;;
x86_64-apple-darwin) format=macho target=macos-x64 triple=x86_64-apple-macosx11.0.0 ;;
aarch64-apple-darwin) format=macho target=macos-arm64 triple=arm64-apple-macosx11.0.0 ;;
macos-x86_64) format=macho target=macos-x64 triple=x86_64-apple-macosx14.0.0 sqlite=1 ;;
macos-arm64) format=macho target=macos-arm64 triple=arm64-apple-macosx14.0.0 sqlite=1 ;;
ios-arm64) format=macho target=ios-arm64 triple=arm64-apple-ios17.0.0 sqlite=1 ;;
ios-arm64-simulator) format=macho target=ios-sim-arm64 triple=arm64-apple-ios17.0.0-simulator sqlite=1 ;;
x86_64-pc-windows-msvc) format=coff target=windows-x64 triple=x86_64-w64-windows-gnu ;;
aarch64-pc-windows-msvc) format=coff target=windows-arm64 triple=aarch64-w64-windows-gnu ;;
wasm32-unknown-unknown)
  [ -z "${ZEMBED_PY_EXT:-}" ] || { echo "release: C extensions link into Linux libraries alone" >&2; exit 1; }
  case ${ZEMBED_INTERPRETERS:-py} in none) kind=lib ;; *) kind=lib-${ZEMBED_INTERPRETERS:-py} ;; esac
  exec "$tools/wasm/build.sh" "$kind" "$out"
  ;;
*) echo "release: no library for target $1" >&2; exit 1 ;;
esac
sqlite=${ZEMBED_SQLITE:-$sqlite}

work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
mkdir "$work/objects"
tree=$root
if [ "${ZEMBED_INTERPRETERS:-py}" != py ]; then
  tree=$work/tree
  "$tools/copy.sh" "$tree"
  "$tools/without/apply.sh" "$tree" "$ZEMBED_INTERPRETERS"
elif [ -n "${ZEMBED_PY_EXT:-}" ]; then
  [ $format = elf ] || { echo "release: C extensions link into Linux libraries alone" >&2; exit 1; }
  tree=$work/tree
  "$tools/copy.sh" "$tree"
  "$tools/pyext/apply.sh" "$tree" "$ZEMBED_PY_EXT" -Dtarget="$triple" -Dcpu=baseline -Doptimize=ReleaseSafe
  # Blood refuses a static library of a package that names one, so its objects join the rest below.
  sed '/common: Link/d' "$tree/src/pyext/package.blood" >"$work/package.blood"
  mv "$work/package.blood" "$tree/src/pyext/package.blood"
fi

# `--trap brief` keeps each check and leaves out the source location that a trap prints, as in the
# cell and the Wasm modules: 1.1 MB of a static program, whose linker cannot drop them.
# A library runs on every processor of its architecture.
export BLOOD_CPU=generic
set -- -std=gnu23 -O2 -fdata-sections -Wall -I"$root/include"
# For Windows, Clang would put the unwind table of each such section in a COMDAT without a symbol, which
# Microsoft's linker refuses (LNK1143).
[ $format = coff ] || set -- "$@" -ffunction-sections
[ "$sqlite" = 0 ] || set -- "$@" -DZEMBED_SQLITE
# The functions that no profile enters compile for size (`order/library.txt`).
compiler=$clang
sized() {
  printf '#!/bin/sh\nexec "%s" "%s" keep "%s" "$@"\n' "$tools/order/size" "$tools/order/library.txt" "$compiler" >"$work/clang"
  chmod +x "$work/clang"
}
headers=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')/libc/include

if [ $format = elf ]; then
  arch=${target%%-*}
  if [ "${target##*-}" = gnu ] && [ "$(uname -sm)" != "Linux $arch" ]; then
    # Blood compiles the C of its packages with this system's headers, which serve one processor.
    mkdir "$work/cc"
    {
      echo '#!/bin/sh'
      echo "exec $clang -Wno-unused-command-line-argument -D__GLIBC_MINOR__=17 \\"
      for name in "$arch-linux-gnu" generic-glibc "$arch-linux-any" any-linux-any; do
        echo "  -isystem '$headers/$name' \\"
      done
      echo '  "$@"'
    } >"$work/cc/clang"
    chmod +x "$work/cc/clang"
    compiler=$work/cc/clang
  elif [ "${target##*-}" = musl ] && [ -z "${BLOOD_MUSL_SYSROOT:-}" ]; then
    # No system holds musl's headers for every processor.
    "$tools/link/musl" "$triple" "$work/musl"
    export BLOOD_MUSL_SYSROOT="$work/musl"
  fi
  # A library with extensions skips that: Clang would run twice over one file, for minutes each.
  if [ -z "${ZEMBED_PY_EXT:-}" ]; then
    sized
    compiler=$work/clang
  fi
  export BLOOD_CC="$compiler"
  # A traced library keeps its lines, and any other drops them.
  lines="--trap brief"
  [ -z "${ZEMBED_SYMBOLS:-}" ] || lines=--symbols
  (cd "$tree" && blood build src/capi --release $lines --emit staticlib --rt-prefix zembed --target "$target" -o "$work/blood.a")
  zig cc -target "$triple" -mcpu=baseline -fPIC -fno-sanitize=all "$@" -c "$root/src/capi/abi.c" -o "$work/objects/abi.o"
else
  # `--lto` would leave bitcode of LLVM 22 in a library for Apple systems, whose linker does not
  # read it.
  log=$work/log
  sized
  export BLOOD_CC="$tools/link/clang" ZEMBED_CLANG="$work/clang"
  if [ $format = coff ]; then
    (cd "$tree" && blood build src/capi --release --trap brief --lto off --emit cdylib --rt-prefix zembed --target "$target" -o "$work/blood.a")
  else
    # Blood links for Apple systems with the programs of a Mac, and the iOS SDK it asks for
    # supplies no file. Each object is complete before that link, so the wrapper keeps them. It also
    # changes the versions of the target, which Blood's cache does not see, and names Zig's headers,
    # in whose place Clang would read those of this system.
    export ZEMBED_OBJECTS="$work/apple" ZEMBED_TRIPLE="$triple" BLOOD_CACHE_DIR="$work/cache"
    export BLOOD_IOS_SDK="$work/sdk" BLOOD_IOS_SIMULATOR_SDK="$work/sdk"
    export ZEMBED_HEADERS="$headers/any-darwin-any"
    mkdir -p "$work/apple" "$work/sdk/usr/include"
    # Blood refuses a static library for an Intel Mac and a shared one for iOS. For an arm64 Mac, a
    # shared one stops at the missing `/usr/bin/clang`.
    case $target in macos-x64) emit=cdylib ;; *) emit=staticlib ;; esac
    echo '{"CanonicalName":"iphoneos17.4","Version":"17.4","MaximumDeploymentTarget":"17.4.99"}' >"$work/sdk/SDKSettings.json"
    (cd "$tree" && blood build src/capi --release --trap brief --lto off --emit $emit --rt-prefix zembed --target "$target" -o "$work/linked") >"$log" 2>&1 ||
      grep -Eq 'native link failed|codesign' "$log" || { cat "$log" >&2; exit 1; }
    "$ar" rcsD "$work/blood.a" "$work"/apple/*
  fi
  # Blood renames its runtime for `--rt-prefix` in the link that the archive replaces.
  set -- "$@" -Dzembed_last_trap_code=blood_last_trap_code -Dzembed_last_trap_msg=blood_last_trap_msg
  if [ $format = coff ]; then
    # Zig's headers are MinGW's, which Clang reads for that target alone. The calls and the names
    # of its C functions match MSVC's.
    set -- "$@" -D_UCRT -fms-extensions -isystem "$headers/any-windows-any"
  else
    set -- "$@" -isystem "$headers/any-darwin-any"
  fi
  "$clang" --target="$triple" "$@" -c "$root/src/capi/abi.c" -o "$work/objects/abi.o"
  [ $format = coff ] || "$clang" --target="$triple" "$@" -c "$root/src/capi/wait.c" -o "$work/objects/wait.o"
fi

ls "$work/objects" >"$work/own"
count=$("$ar" t "$work/blood.a" | cat - "$work/own" | wc -l)
(cd "$work/objects" && "$ar" x "$work/blood.a")
[ "$(ls "$work/objects" | wc -l)" -eq "$count" ] || { echo "release: two objects share a name" >&2; exit 1; }
if [ -f "$tree/src/pyext/lib/libpyext.a" ]; then
  # Blood keeps the exports of `capi` alone, and the C of the extensions calls those of `pyext`.
  for object in "$work"/objects/*; do "$objcopy" --wildcard --globalize-symbol='px_*' --globalize-symbol='pxn_*' "$object"; done
  mkdir "$work/pyext"
  (cd "$work/pyext" && "$ar" x "$tree/src/pyext/lib/libpyext.a")
  for object in "$work"/pyext/*; do mv "$object" "$work/objects/pyext-${object##*/}"; done
fi

prefix=
[ $format != macho ] || prefix=_
grep -ohE '\bzembed_[a-z_]+\(' "$root/include/zembed.h" | sed "s/^/$prefix/; s/($//" | sort -u >"$work/kept"

if [ $format != elf ]; then
  # The compressed image, which the library never reads: 9 MB with every locale.
  for object in "$work"/objects/*; do
    "$nm" --defined-only --just-symbol-name "$object" 2>/dev/null | grep -qx "${prefix}zembed_realm_packed" || continue
    "$clang" --target="$triple" -std=c23 -O2 -DZEMBED_STORED -c "$root/src/realm/packed.c" -o "$object"
    swapped=1
  done
  [ -n "${swapped:-}" ] || { echo "release: no object holds the compressed image" >&2; exit 1; }
fi

if [ $format = elf ]; then
  # A linker keeps the order of an object's sections, so the functions that a call enters lie
  # together. A process reads its text in windows of 64 KiB, each for one page fault. Each function
  # keeps a section of its own, which a linker can drop. A name that the list lacks, or that no longer
  # exists, changes only its place.
  "$nm" --defined-only --just-symbol-name "$work/objects/prelink.o" >"$work/symbols"
  awk -f "$tools/order/names.awk" "$work/symbols" "$tools/order/library.txt" | sed 's/^/.text./' >"$work/ordered"
  "$readelf" --sections --wide "$work/objects/prelink.o" | sed -n 's/^ *\[ *[0-9]*\] \(\.[^ ]*\) .*/\1/p' >"$work/sections"
  awk -f "$tools/link/sections.awk" "$work/ordered" "$work/sections" >"$work/order.ld"
  if [ -z "${ZEMBED_SYMBOLS:-}${ZEMBED_PY_EXT:-}" ]; then
    # What no call of zembed.h reaches stays out: 850 KB, which each linker would drop again.
    sed 's/^/--undefined=/' "$work/kept" >"$work/roots"
    "$ld" -r --gc-sections "@$work/roots" -T "$work/order.ld" -o "$work/ordered.o" "$work/objects/prelink.o" "$work/objects/abi.o"
    rm "$work/objects/abi.o"
  else
    "$ld" -r -T "$work/order.ld" -o "$work/ordered.o" "$work/objects/prelink.o"
  fi
  mv "$work/ordered.o" "$work/objects/prelink.o"
fi

# Only the symbols of include/zembed.h keep their names, so a program can link a second library
# that Blood built.
"$nm" --defined-only --extern-only --just-symbol-name "$work"/objects/* 2>/dev/null |
  sed '/:$/d; /^$/d' | sort -u >"$work/defined"
[ -z "$(comm -13 "$work/defined" "$work/kept")" ] || { echo "release: the library lacks a symbol of zembed.h" >&2; exit 1; }
"$nm" --undefined-only --just-symbol-name "$work"/objects/* 2>/dev/null | sed '/:$/d; /^$/d' | sort -u >"$work/undefined"
if comm -23 "$work/undefined" "$work/defined" | grep -E '^_*(\.|blood[$_]|qconst|zbs?_|pxn?_|zembed)' | grep -vE '^blood_(rt_scope_unwind|restore_abnormal_exit(_async)?)$' >"$work/missing"; then
  echo "release: the library lacks symbols of its own:" >&2
  head "$work/missing" >&2
  exit 1
fi
if [ -n "${ZEMBED_SYMBOLS:-}" ]; then
  # tools/order/order.zig reads Blood's own names.
  comm -23 "$work/defined" "$work/kept" | sed 's/.*/& zembedcore.&/' >"$work/names"
else
  comm -23 "$work/undefined" "$work/defined" | sort -u - "$work/kept" >"$work/foreign"
  "$nm" --defined-only --just-symbol-name "$work"/objects/* 2>/dev/null | sed '/:$/d; /^$/d' | sort -u >"$work/local"
  strings=
  if [ $format = macho ]; then
    strings=$work/strings
    "$nm" --defined-only --extern-only --format=darwin "$work"/objects/* 2>/dev/null | sed -n 's/^[0-9a-f]* (__TEXT,__cstring) .* //p' >"$strings"
    [ -s "$strings" ] || { echo "release: no object shares a C string" >&2; exit 1; }
  fi
  awk -v lead="$prefix" -v strings="$strings" -f "$tools/link/names.awk" "$work/foreign" "$work/defined" "$work/local" >"$work/names"
fi
# Blood's crash report finds the program at the start of its `__TEXT`. For that symbol, Zig 0.17.1's
# linker adds a second `__TEXT` segment, and no Mac starts the program. Both linkers place this one
# at the same address.
[ $format != macho ] || echo 'segment$start$__TEXT ___dso_handle' >>"$work/names"
set -- --strip-debug
[ -z "${ZEMBED_SYMBOLS:-}" ] || set --
if [ $format = coff ]; then
  # Directives in Blood's objects export each symbol by its old name, ask for one build of the C
  # library, and name the default of each hook that a host may replace. The hooks take their
  # defaults here.
  awk 'NR == FNR { own[$1]; next } sub(/^__blood_default_/, "") && !($1 in own)' "$work/defined" "$work/names" >"$work/hooks"
  cat "$work/hooks" >>"$work/names"
  set -- "$@" --remove-section=.drectve
  "$objcopy" --redefine-syms="$work/names" "$work/objects/abi.o" "$work/abi.o"
fi
for object in "$work"/objects/*; do "$objcopy" "$@" --redefine-syms="$work/names" "$object"; done
[ $format != coff ] || mv "$work/abi.o" "$work/objects/abi.o"

rm -f "$out"
if [ $format = coff ]; then
  # The library names each object by its path here.
  (cd "$work/objects" && "${ZEMBED_LIB:-llvm-lib-22}" /nologo "/out:$out" *)
else
  "$ar" rcsD "$out" "$work"/objects/*
fi
