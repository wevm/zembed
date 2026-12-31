#!/bin/sh
# blood/tools/host.sh KIND ... - build what a host links, once per version of the sources, and print
# its path.
#
#   lib TARGET IMAGE         the C library, `libzembedcore.a` or `zembedcore.lib`. TARGET is one of
#                            blood/tools/release.sh, or `host` for this machine.
#   core KIND IMAGE          a core module for JavaScript hosts. KIND is core, core-sh or core-py.
#   cell TARGET IMAGE        the cell program of blood/tools/cell.sh, or `host`, `wasm` or `wasm-ts`
#   swift [TARGET...]        the package that bindings/swift links, in blood-out/swift: the
#                            xcframework on a Mac, and the C library with its module map on Linux.
#                            ZEMBED_IMAGE names its image, by default esnext.
#
# IMAGE is esnext, web or node, and `-intl` after it adds Intl and Temporal. ZEMBED_SQLITE,
# ZEMBED_INTERPRETERS, ZEMBED_SCRIPTS and ZEMBED_CONTRACT change the output as in the scripts it runs.
# It needs their tools (blood/tools/release.sh, blood/tools/wasm/build.sh) and git.
#
# Results lie in blood-out/KEY, and KEY is a hash of every source file and the compiler. A changed
# source therefore never finds an older library, and the newest KEY alone stays on disk. The build
# reads a copy of the sources, so it leaves the images of the checkout alone. A second call waits for
# the first.
set -eu
usage() { sed -n '2,15s/^# \{0,1\}//p' "$0" >&2; exit 1; }
[ $# -ge 1 ] || usage
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
out=$root/blood-out
mkdir -p "$out"
if [ -z "${ZEMBED_HOST_LOCK:-}" ]; then
  export ZEMBED_HOST_LOCK=1
  if command -v flock >/dev/null; then exec flock "$out/lock" "$0" "$@"; fi
  exec lockf -k "$out/lock" "$0" "$@"
fi
log() { echo "host: $*" >&2; }

# Neither the Zig engine, which shares `src` with the data, nor a test is a source of these outputs.
# Blood loads the other programs of the workspace too, so the copy holds them and KEY does not.
cd "$root"
git ls-files -co --exclude-standard blood include src | grep -v -e '^src/.*\.zig$' -e '_tests\.blood$' | sort -u |
  while read -r file; do [ ! -f "$file" ] || echo "$file"; done >"$out/files"
others='bench|cell_snap|conform|corpus|js_sim|py_ext|py_probe|repo|shell_probe'
grep -vE "^blood/apps/($others)/" "$out/files" >"$out/sources"
key=$({ blood --version; zig version; cat "$out/sources"; git hash-object --stdin-paths <"$out/sources"; } |
  git hash-object --stdin | cut -c1-16)
store=$out/$key
tree=$out/tree
if [ ! -d "$store" ]; then
  find "$out" -mindepth 1 -maxdepth 1 -type d ! -name tree -exec rm -rf {} +
  rm -rf "$tree"
  mkdir "$tree"
  tar -cf - -T "$out/files" | tar -xf - -C "$tree"
  mkdir "$store"
fi
export ZEMBED_WASM_TREE="$out/wasm-tree"

# An image is recorded once, and copied into the tree when it is not the one there.
images() {
  name=$1${2+-$2}
  custom=
  if [ -n "${ZEMBED_SCRIPTS:-}${ZEMBED_CONTRACT:-}" ]; then
    custom=$({ echo "${ZEMBED_CONTRACT:-}"; for file in ${ZEMBED_SCRIPTS:-}; do cat "$file"; done; } |
      git hash-object --stdin | cut -c1-16)
    name=$name-$custom
  fi
  if [ ! -d "$store/python" ]; then
    log "record the Python image"
    "$tree/blood/tools/images.sh" python >&2
    mkdir "$store/python.part"
    cp "$tree/blood/pylib/image.blood" "$tree/blood/pylib/lib.blood" "$store/python.part"
    mv "$store/python.part" "$store/python"
  fi
  if [ ! -d "$store/realm-$name" ]; then
    log "record the image $name"
    "$tree/blood/tools/images.sh" realm "$@" >&2
    rm -rf "$store/realm.part"
    mkdir "$store/realm.part"
    cp "$tree/blood/realm/image.blood" "$tree"/blood/realm/*.inc "$store/realm.part"
    mv "$store/realm.part" "$store/realm-$name"
  fi
  cp "$store/python"/* "$tree/blood/pylib"
  cp "$store/realm-$name"/* "$tree/blood/realm"
}

# Builds `$store/NAME/FILE` with a script and its arguments, unless it is there.
build() {
  made=$store/$1/$2
  shift 2
  if [ ! -f "$made" ]; then
    log "build ${made#"$store/"}"
    mkdir -p "${made%/*}"
    "$@" "$made.part" >&2
    mv "$made.part" "$made"
  fi
  echo "$made"
}

library() {
  case $1 in *-msvc) file=zembedcore.lib ;; *) file=libzembedcore.a ;; esac
  images "$2"
  build "lib-$1-$name${ZEMBED_SQLITE:+-sqlite$ZEMBED_SQLITE}${ZEMBED_INTERPRETERS:+-$ZEMBED_INTERPRETERS}" $file \
    "$tree/blood/tools/release.sh" "$1"
}

machine=$(uname -sm)
arch=$(case $machine in *arm64 | *aarch64) echo aarch64 ;; *) echo x86_64 ;; esac)
case $1 in
lib)
  [ $# -eq 3 ] || usage
  target=$2
  if [ "$target" = host ]; then
    case $machine in Darwin*) target=$arch-apple-darwin ;; *) target=$arch-unknown-linux-gnu ;; esac
  fi
  library "$target" "$3"
  ;;
core)
  [ $# -eq 3 ] || usage
  # A JavaScript host supplies the other locales.
  case $3 in *-intl) images "$3" english ;; *) images "$3" ;; esac
  image=${3#esnext}
  image=${image#-}
  # A custom image has a folder of its own.
  build "core${custom:+-$custom}" "zembed-core${image:+-$image}${2#core}.wasm" "$tree/blood/tools/wasm/build.sh" "$2"
  ;;
cell)
  [ $# -eq 3 ] || usage
  images "$3"
  case $2 in
  wasm) build "cell-$name" zembed-cell.wasm "$tree/blood/tools/wasm/build.sh" cell ;;
  wasm-ts) build "cell-$name" zembed-cell-ts.wasm "$tree/blood/tools/wasm/build.sh" cell-ts ;;
  *)
    target=$2
    if [ "$target" = host ]; then
      case $machine in Darwin*) target=$arch-macos ;; *) target=$arch-linux-musl ;; esac
    fi
    build "cell-$target-$name" zembed-cell "$tree/blood/tools/cell.sh" "$target"
    ;;
  esac
  ;;
swift)
  shift
  image=${ZEMBED_IMAGE:-esnext}
  rm -rf "$out/swift"
  mkdir -p "$out/swift/headers/CZembed"
  cp include/zembed.h "$out/swift/headers/CZembed"
  printf 'module CZembed {\n  header "zembed.h"\n  link "zembedcore"\n  link "sqlite3"\n  export *\n}\n' \
    >"$out/swift/headers/CZembed/module.modulemap"
  case $machine in
  Darwin*)
    [ $# -gt 0 ] || set -- macos-arm64 macos-x86_64 ios-arm64 ios-arm64-simulator
    macs=
    parts=
    for target; do
      made=$(library "$target" "$image")
      case $target in
      macos-*) macs="$macs $made" ;;
      *) parts="$parts -library $made -headers $out/swift/headers" ;;
      esac
    done
    if [ -n "$macs" ]; then
      # An xcframework holds one library per platform, so both macOS architectures share one.
      # shellcheck disable=SC2086
      lipo -create -output "$out/swift/libzembedcore.a" $macs
      parts="$parts -library $out/swift/libzembedcore.a -headers $out/swift/headers"
    fi
    # shellcheck disable=SC2086
    xcodebuild -create-xcframework $parts -output "$out/swift/Zembed.xcframework" >&2
    echo "$out/swift/Zembed.xcframework"
    ;;
  *)
    export ZEMBED_SQLITE=1
    made=$(library "$arch-unknown-linux-gnu" "$image")
    ln -s "$made" "$out/swift/libzembedcore.a"
    echo "$out/swift"
    ;;
  esac
  ;;
*) usage ;;
esac
