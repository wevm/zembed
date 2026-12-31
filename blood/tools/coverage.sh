#!/bin/sh
# Line coverage of the Blood sources under kcov 43, from programs built with `--release --symbols`.
#
# coverage.sh workers DIR PROGRAM ARGS...  a run of `corpus` or `conform suite`, each worker under kcov
# coverage.sh trace DIR PROGRAM ARGS...    one program without workers, such as `js_sim sim 0 400`
# coverage.sh merge OUT DIR...             the reports of those runs as one, for `corpus coverage OUT ...`
#
# A run adds its reports to DIR as one directory for each process, so several runs may share a DIR. The exit
# code is the program's. kcov follows no exec, so a runner starts its workers through this script:
# `--under` names it, and COVERAGE_DIR holds DIR.
set -eu
root=$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)

traced() {
  mkdir -p "$COVERAGE_DIR"
  exec kcov --include-path="$root/blood" --exclude-pattern=_tests.blood \
    "$COVERAGE_DIR/$(basename "$1")-$$" "$@"
}

if [ -n "${COVERAGE_DIR:-}" ]; then traced "$@"; fi
[ $# -ge 3 ] || { sed -n '2,/^set/s/^# \{0,1\}//p' "$0" >&2; exit 2; }
command=$1 dir=$2
shift 2
case $command in
workers)
  mkdir -p "$dir"
  COVERAGE_DIR=$(CDPATH='' cd "$dir" && pwd) exec "$@" --under "$root/blood/tools/coverage.sh"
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
  mkdir -p "$dir"
  kcov --merge "$dir" "$@"
  mv "$dir/kcov-merged/coverage.json" "$dir/coverage.json"
  ;;
*) echo "coverage.sh: no command $command" >&2; exit 2 ;;
esac
