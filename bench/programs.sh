#!/bin/sh
# bench/programs.sh DIR PART... - build the programs that `bench` measures, as a release ships them.
#
#   cells    bench, zembed-cell and cell-snap
#   wasm     zembed-cell.wasm and zembed-cell-ts.wasm
#   shells   bench and bench-shell-host, on the C library
#   python   bench and bench-python-host, on the C library
#
# DIR receives each program under its name. It needs the pinned `blood` (tools/toolchain.sh), zig
# and the tools of tools/host.sh, which builds each output once per version of the sources.
set -eu
[ $# -ge 2 ] || { sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 2; }
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"
dir=$(CDPATH='' cd "$1" && pwd)
shift
cd "$root"
host() { tools/host.sh "$@"; }

# A static program for the processors of a release, as the cell beside it.
program() {
  [ -s src/realm/image.inc ] || tools/images.sh realm esnext >&2
  app=$1 out=$dir/$2
  set --
  [ "$(uname -s)" != Linux ] || set -- --target "$(uname -m)-unknown-linux-musl"
  BLOOD_CPU=generic blood build "src/apps/$app" --release "$@" -o "$out" >&2
}
# Metrics run it on another machine than the one that built it, so it names no processor either.
library_host() {
  (cd bindings/zig && zig build "$1" -Dcpu=baseline -Doptimize=ReleaseSafe -Dlibrary="$(cd "$root" && host lib host esnext)" --prefix "$dir/zig")
  mv "$dir/zig/bin/$1" "$dir/$1"
  rm -r "$dir/zig"
}

for part; do
  case $part in
  cells)
    program bench bench
    program cell_snap cell-snap
    cp "$(host cell host esnext)" "$dir/zembed-cell"
    ;;
  wasm)
    cp "$(host cell wasm esnext)" "$dir/zembed-cell.wasm"
    cp "$(host cell wasm-ts esnext)" "$dir/zembed-cell-ts.wasm"
    ;;
  shells) program bench bench && library_host bench-shell-host ;;
  python) program bench bench && library_host bench-python-host ;;
  *) echo "programs: no part $part" >&2; exit 2 ;;
  esac
done
