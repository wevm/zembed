#!/bin/sh
# tools/copy.sh DIR - copy the Blood workspace with its linked images to DIR, for a build that edits it.
set -eu
[ $# -eq 1 ] || { sed -n '2s/^# \{0,1\}//p' "$0" >&2; exit 1; }
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
mkdir "$1"
cp -R "$root/workspace.blood" "$root/package.lock" "$root/src" "$1"
