# Utility jobs

Run from the repository root on Linux with Zig 0.17.1. Use an idle CPU for both binaries.
The baseline lacks `wc -l FILE`, so only the candidate measures it.

```bash
# Build the same driver against both source trees in a fresh sibling directory.
set -eo pipefail
out=$(mktemp -d ../utils.XXXXXX)
git archive e989094 src | tar -x -C "$out"
build() {
  zig build-exe -O ReleaseSafe -fstrip --dep kernel --dep utility_jobs -Mroot=bench/utils/main.zig \
    -O ReleaseSafe --dep kernel --dep utils -Mutility_jobs="$1/utils/jobs.zig" \
    -O ReleaseSafe -Mkernel="$1/kernel/root.zig" -O ReleaseSafe -Mutils="$1/utils/root.zig" \
    -femit-bin="$out/$2"
}
build "$out/src" before
build src after
wc -c "$out/before" "$out/after"

# Alternate which binary runs first in each pair. Keep the raw samples.
before() { taskset -c 2 "$out/before" 2>>"$out/before.txt"; }
after() { taskset -c 2 "$out/after" --wc 2>>"$out/after.txt"; }
for i in {1..5}; do before; after; after; before; done
for side in before after; do
  echo "$side median ns/job"
  sort -k1,1 -k2,2n "$out/$side.txt" | awk '++n[$1]==5 {a[$1]=$2} n[$1]==6 {print $1,(a[$1]+$2)/2}'
done
```

Each process checks exact stdout before timing 1,000 fresh jobs per case on the same 16 KiB input.
Each job reuses warm storage. Wall time includes admission, input transfer, execution, status and
stream checks, and teardown. The host answers one kernel read from memory, without filesystem I/O.
Sizes count the whole stripped benchmark executable, not a production binary.
