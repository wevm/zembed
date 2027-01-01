#!/bin/sh
# Line coverage of the Blood sources under kcov 43.
#
# coverage.sh build APP OUT                `src/apps/APP` with line tables, at a fixed address
# coverage.sh sdk IMAGE OUT                the suite of bindings/zig on a library with line tables, whose image
#                                          is `esnext` or `node-intl`, as `images.sh realm` leaves it
# coverage.sh workers DIR PROGRAM ARGS...  a run of `corpus` or `conform suite`, each worker under kcov
# coverage.sh trace DIR PROGRAM ARGS...    one program without workers, such as `js_sim sim 0 400`
# coverage.sh merge OUT DIR...             the reports of those runs as one, for `corpus coverage OUT ...`
#
# The programs of src/apps do not count. The suite of bindings/zig
# reaches the lines of src/sdk, and runs from that directory. It links the system's SQLite.
#
# A run adds its reports to DIR as one directory for each process, so several runs may share a DIR. The exit
# code is the program's. kcov follows no exec, so a runner starts its workers through this script:
# `--under` names it, and COVERAGE_DIR holds DIR.
#
# kcov 43 can resume a program before it read where a position-independent one lies, and then records no line
# (fixed after 43 in SimonKagstrom/kcov 5670392). So `build` links at a fixed address, and `merge` refuses a
# report without a covered line.
set -eu
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done

traced() {
  mkdir -p "$COVERAGE_DIR"
  exec kcov --include-path="$root/src" --exclude-path="$root/src/apps" --exclude-pattern=_tests.blood \
    "$COVERAGE_DIR/$(basename "$1")-$$" "$@"
}

if [ -n "${COVERAGE_DIR:-}" ]; then traced "$@"; fi
[ $# -ge 3 ] || { sed -n '2,/^set/s/^# \{0,1\}//p' "$0" >&2; exit 2; }
command=$1 dir=$2
shift 2
case $command in
build)
  case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac
  work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-coverage.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  printf '#!/bin/sh\nexec %s -Wno-unused-command-line-argument -no-pie "$@"\n' "${BLOOD_CC:-clang-22}" >"$work/clang"
  chmod +x "$work/clang"
  cd "$root"
  BLOOD_CC="$work/clang" blood build "src/apps/$dir" --release --symbols -o "$out"
  ;;
sdk)
  case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac
  work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-coverage.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  # A host without Zig's cache first compiles `zig build` itself, for up to 3 minutes. It does so
  # beside the library.
  (cd "$root/bindings/zig" && zig build --list-steps >/dev/null) &
  warm=$!
  "$root/tools/images.sh" realm "$dir"
  ZEMBED_SQLITE=1 ZEMBED_SYMBOLS=1 "$root/tools/release.sh" "$(uname -m)-unknown-linux-gnu" "$work/library.a"
  wait $warm
  cd "$root/bindings/zig"
  intl=false
  case $dir in *-intl) intl=true ;; esac
  # The traced library has over 65,279 sections. LLD reads such an object, and the linker of a Debug
  # build finds no symbol in it.
  zig build install-test -Doptimize=ReleaseSafe -Dlibrary="$work/library.a" -Dsqlite "-Dlib=${dir%-intl}" -Dintl=$intl --prefix "$work"
  mv "$work/bin/sdk" "$out"
  ;;
workers)
  mkdir -p "$dir"
  COVERAGE_DIR=$(CDPATH='' cd "$dir" && pwd) exec "$@" --under "$root/tools/coverage.sh"
  ;;
trace)
  COVERAGE_DIR=$dir
  traced "$@"
  ;;
merge)
  # Each argument holds the reports of its processes. kcov takes them all at once.
  for from; do
    shift
    set -- "$@" "$from"/*-[0-9]*
  done
  for report; do
    if grep -q '"covered_lines": 0,' "$report"/*/coverage.json; then
      echo "coverage.sh: kcov missed the start of $report" >&2
      exit 1
    fi
  done
  mkdir -p "$dir"
  kcov --merge "$dir" "$@"
  mv "$dir/kcov-merged/coverage.json" "$dir/coverage.json"
  ;;
*) echo "coverage.sh: no command $command" >&2; exit 2 ;;
esac
