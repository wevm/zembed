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

## Direct calls isolate utility work

`direct.zig` and `psh.rs` reuse the same shuffled 1,024 records and caller buffers.
The former calls `utils.run`. One untimed shell dispatch lends the Rust driver a `UtilCtx`.
Each timed Rust call resets its streams, invokes the pinned registry function and flushes.

Both drivers check exact output before the batch, then check status and stderr on every call.
Neither driver starts a child command. Neither measures a kernel job, shell parsing or durable I/O.
The Rust driver excludes registry lookup. Zig includes name dispatch and argument validation.

```bash
# Use Zig 0.17.1, Rust 1.100.1, GNU time and Python 3.13 on Linux x86-64.
set -eo pipefail
out=$(mktemp -d ../direct.XXXXXX)
git archive e470039 src | tar -x -C "$out"
for side in before after; do
  source=src
  if [ "$side" = before ]; then source="$out/src"; fi
  zig build-exe -O ReleaseSafe -fstrip --dep utils -Mroot=bench/utils/direct.zig \
    -O ReleaseSafe -Mutils="$source/utils/root.zig" -femit-bin="$out/$side"
done

# Use the pinned Nanocode checkout without edits or extra dependencies.
test "$(git -C ../nano rev-parse HEAD)" = 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
CARGO_TARGET_DIR="$PWD/$out/target" cargo +1.100.1 build --offline --release --locked \
  -p psh --manifest-path ../nano/crates/patches/psh/Cargo.toml
flags=()
for path in "$out"/target/release/build/*/*/out; do flags+=(-L "$path"); done
rustc +1.100.1 "${flags[@]}" --edition=2024 -O -Cstrip=symbols \
  --extern psh_engine --extern psh_utils --extern nanocode_sys bench/utils/psh.rs -o "$out/psh"
taskset -c 2 python3 bench/utils/compare.py "$out/before" "$out/after" "$out/psh" > "$out/raw.csv"
```

Each row reports mean wall and thread CPU nanoseconds per call, peak process KiB and executable bytes.
Twenty batches alternate order. Each utility batch runs 500 calls. A control runs 100,000 iterations.
RSS includes startup and the untimed output check.

The control copies the expected output between hot buffers. For `wc -l` and `grep -c 0000`,
it counts LF bytes instead. These controls measure movement or scanning alone, without parsing,
selection or ordering. They do not measure sustained memory bandwidth.

## Four filters used less CPU

The table reports median thread CPU in ns per call on Linux x86-64, Intel Xeon 2.60 GHz.
The last two columns show nearest-rank p95 across batch means, rather than individual requests.

| Stdin | e470039 | Candidate | psh | Control | Candidate p95 | psh p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `sort` | 178290 | 23620.5 | 66681 | 88 | 25641 | 69340 |
| `head` | 677.5 | 235.5 | 1503 | 2 | 304 | 1629 |
| `tail` | 11067.5 | 184 | 610.5 | 2 | 233 | 668 |
| `wc -l` | 33782 | 575 | 7154 | 419 | 649 | 7488 |
| `grep -c 0000` | 13805 | 13884 | 48274.5 | 418 | 14522 | 51191 |
| `uniq` | 11928 | 11976.5 | 27199 | 87.5 | 12636 | 28225 |
| `cat` | 116 | 117 | 2180 | 88 | 128 | 2316 |

All seven calls lost to the controls. The three unchanged commands cost 0.4–0.9% more CPU than
the baseline. Median peak RSS rose 36–40 KiB except for sort, which fell 28 KiB.
The stripped Zig driver grew from 765,416 to 766,824 bytes. The Rust driver occupied 12,649,744 bytes.

The sort input favors radix passes: every record has the same width and only four columns vary.
Short lists, variable widths, custom ordering and missing final separators still use comparison sort.
The results do not predict those workloads or the cost of a shell, job or Wasm host.
