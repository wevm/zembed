#!/bin/sh
# blood/tools/oracle.sh NAME... - fetch the pinned sources of oracle.lock, and print the folder that holds one
# checkout for each name.
#
# The folder is ZEMBED_ORACLES (default ~/.cache/zembed-oracles), outside the checkout. A second run fetches
# nothing while the pins stay the same.
set -eu
[ $# -ge 1 ] || { sed -n '2,6s/^# \{0,1\}//p' "$0" >&2; exit 2; }
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
out=${ZEMBED_ORACLES:-$HOME/.cache/zembed-oracles}
for name; do
  pin=$(awk -v name="$name" '$1 == name { print $2, $3 }' "$root/oracle.lock")
  [ -n "$pin" ] || { echo "oracle: oracle.lock has no $name" >&2; exit 1; }
  url=${pin% *} commit=${pin#* } dir=$out/$name
  [ "$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null)" != "$commit" ] || continue
  mkdir -p "$dir"
  [ -d "$dir/.git" ] || git init -q "$dir"
  git -C "$dir" fetch -q --depth 1 "$url" "$commit" >&2
  git -C "$dir" -c advice.detachedHead=false checkout -q -f "$commit" >&2
done
echo "$out"
