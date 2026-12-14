# Measure private file tools

The [native follow-up](../specs/core/003-files/research/evidence/native-tools.md) separates
volume costs from the cost of the Wasm host. It also tests three allocation strategies.

## Searches and edits win, setup and peak RSS lose

At `ff7c136`, twelve rounds on CPU 1 produced 648 checked batches on Linux x86-64
(Intel Xeon at 2.60 GHz, ext4). Other work shared the machine. The p95 equals the slowest
batch mean of twelve, so it includes scheduling noise.

The [samples](files-tools-samples.jsonl) and [metrics](files-tools-metrics.txt) cover all
fleet sizes. The table shows one session in microseconds per operation. The filesystem module
occupies 40,933 bytes. The [historical grep](files-tools-before.jsonl) used a different corpus
and module, so it cannot establish a speedup here.

| Workload | Wasm median | Wasm p95 | Wasm CPU median | Node median | Node CPU median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Seed | 13,015.02 | 14,916.58 | 13,018.00 | 1,500.80 | 1,532.00 |
| Whole file | 62.64 | 115.19 | 62.59 | 76.05 | 75.01 |
| Handle | 40.94 | 60.38 | 40.16 | 27.98 | 28.02 |
| Glob | 70.98 | 98.54 | 71.20 | 214.96 | 215.18 |
| Literal grep | 255.75 | 459.78 | 247.61 | 1,051.79 | 993.98 |
| Edit and undo | 29.41 | 47.36 | 29.33 | 900.28 | 786.78 |
| Two-file patch and undo | 124.33 | 133.96 | 124.75 | 1,412.31 | 1,323.41 |
| Temporary file | 43.15 | 59.95 | 43.30 | 220.35 | 220.39 |

At 50 owners, setup still cost 1.78 ms per owner against Node's 0.78 ms.
Median peak process RSS reached 200.38 MB against 143.94 MB. Node's files also use kernel
cache outside this measure. These results exclude resume and persistent storage.

Both read workloads lost to owned memory copies at every fleet size. The table shows
median wall time per operation in microseconds. Node beat Wasm on whole files at ten owners
and on 64 KiB handles at one and 50 owners.

| Owners | Wasm file | Node file | Copy file | Wasm handle | Node handle | Copy range |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 62.64 | 76.05 | 59.40 | 40.94 | 27.98 | 28.78 |
| 10 | 79.25 | 77.64 | 45.12 | 45.92 | 46.21 | 22.61 |
| 50 | 55.54 | 66.09 | 51.83 | 44.20 | 30.75 | 21.49 |

## Reproduce the comparison

Run from the repository root on Linux with CPU 1 available and `taskset` from util-linux.
Use Zig 0.17.1, Binaryen 133 (`wasm-opt` on `PATH`), Node 26.13.1 and pnpm 12.18.0.
The lockfile supplies TypeScript 7.0.2 and Node types. Only the throughput query needs `jq`.

```sh
# Build the private filesystem and emit the SDK without Node's source loader.
set -eu
pnpm --dir bindings/ts install --frozen-lockfile
zig build wasm-fs
pnpm --dir bindings/ts exec tsc --noEmit false --outDir dist --rootDir src --ignoreConfig \
  --target esnext --module nodenext --skipLibCheck --strict --exactOptionalPropertyTypes \
  --types node src/lite/index.ts src/programs/index.ts

# Run one CI round with both controls. Use a writable parent on the same disk.
export TMPDIR="$PWD/.."
export UPHILL_METRICS="$TMPDIR/files-tools-quick.txt"
: > "$UPHILL_METRICS"
taskset -c 1 node bench/files-tools.ts 1 > "$TMPDIR/files-tools-quick.jsonl"
test "$(wc -l < "$TMPDIR/files-tools-quick.jsonl")" -eq 54
test "$(wc -l < "$UPHILL_METRICS")" -eq 252
```

When Uphill supplies `UPHILL_METRICS`, keep that path and skip the truncation and line count.
The driver appends metrics to that file or writes them to stderr without it.
Append `controls` after the round count to omit the SDK and its build steps.

```sh
# Refresh the checked-in comparison after the build above. Rotate all three backends.
set -eu
export TMPDIR="$PWD/.."
export UPHILL_METRICS=bench/files-tools-metrics.txt
: > "$UPHILL_METRICS"
taskset -c 1 node bench/files-tools.ts 12 > bench/files-tools-samples.jsonl

# Compute decimal GB/s for each read batch, including allocation and the host boundary.
jq -r 'select(.workload == "read" or .workload == "handle") |
  [.backend,.sessions,.workload,.round,.bytes/.wall_ns] | @tsv' bench/files-tools-samples.jsonl
```

Stdout contains one JSON object per batch. Metrics start with `zembed:`, `node:` or `memory:`.
`files-<workload>-<sessions>-wall` and `-cpu` measure nanoseconds per operation (`ns`).
`files-<sessions>-rss` and `files-<sessions>-seeded-rss` report peak and initial RSS in bytes (`B`).

Each name reports the rounded median. The `-p95` suffix selects the nearest-rank 95th percentile.
Time percentiles cover batch means, not individual requests. With one round, median equals p95.

Each round runs each backend and fleet size in a fresh process. One worker holds 1, 10 or 50
independent sessions alive, then drives them serially. Each workload splits a fixed batch evenly
between sessions. One full warm-up precedes each timed batch. No worker forces collection.

The driver loads `zembed/lite` and `zembed/programs` from `bindings/ts/dist`.
It passes one compiled `zig-out/bin/zembed-fs.wasm` to `fs({ module })` across distinct `Os` owners.
Node uses `fs/promises` under `$TMPDIR/files-tools-*` and removes the directories on exit.

Both start with the same nine source files, 485,703 bytes at `ff7c136`.
The digest covers each virtual path followed by its bytes.
The driver rejects a change to the corpus or Wasm digest between samples.

| Workload | Operations per batch | One operation | Logical bytes |
| --- | ---: | --- | --- |
| `seed` | Fleet size | Create a fresh workspace with nine files. | Entire corpus |
| `read` | 500 | Read all of `run.zig`. | File length |
| `handle` | 500 | Read 64 KiB at `(7919*i) % (size-65536+1)` on one handle per session. | 65,536 |
| `glob` | 50 | Find `**/*.zig` under `src`. | No file contents |
| `grep` | 50 | Find every `pub fn ` with path, line and byte offsets. | Entire corpus |
| `edit` | 50 | Change one assertion alias in `run.zig` and undo it. | Old and new text both ways |
| `patch` | 50 | Change the alias in `run.zig` and `vm.zig` and undo both. | Twice the edit bytes |
| `temporary` | 50 | Create, append, rename, read and unlink a `run.zig` copy. | Twice its length |

Node checks and rewrites the text directly. The SDK reads a line for its version and invokes
`edit` or `applyPatch`. Node offers neither a version guard nor an atomic two-file commit here.
These operations compare outcomes for one writer, not identical guarantees or durable writes.

The memory control copies from one `Uint8Array` per session with `slice` at the same sizes and
offsets. It measures owned copies of this working set, not peak DRAM bandwidth. Logical bytes
exclude metadata, wire overhead, internal copies and write amplification.

Warm-up checks every read byte, path and match against the source. Before undo, it checks both
target files against the expected lines, including the untouched file for a single edit.

Timed batches check read lengths, edge bytes, scan counts, truncation, mutation results and
temporary contents. Workers compare both edited files with their original bytes before reporting.

`seed` includes the first SDK import and Wasm load and compile once per fleet.
It excludes Node startup, the shared fixture read and creation of the Node scratch parent.
The memory control covers only reads, since it stores just one file.

`wall_ns` and `cpu_us` cover the timed batch only. CPU sums user and system time across process
threads. `seeded_bytes` records RSS after setup, `rss_bytes` after the batch and `peak_bytes`
the process high-water mark through that batch. RSS includes Node, setup and earlier workloads.

## Reuse removes one result allocation per read

On `7e0d00c` plus the SDK change, caller buffers beat owned Wasm results in all 72 paired
batches. The [576 samples](files-read-into.csv) cover 12 rounds on CPU 2, Linux x86-64,
Node 26.13.1 and Zig 0.17.1 ReleaseSafe. The nine sources total 485,703 bytes.

Each process keeps 1, 10 or 50 owners live. Each batch opens one handle per owner and reads
500 ranges in total, 32,768,000 bytes. A full comparison warms each offset before timing.
Each row below reports median wall µs / CPU µs per read and process peak RSS in decimal MB.

| Isolated handle | 1 owner | 10 owners | 50 owners |
| --- | --- | --- | --- |
| Wasm owned | 46.19 / 46.23 / 158.55 | 52.98 / 53.02 / 164.43 | 36.81 / 36.85 / 195.51 |
| Wasm reuse | 19.43 / 19.44 / 94.65 | 18.34 / 18.38 / 103.28 | 19.28 / 19.32 / 157.20 |
| Node reuse | 16.88 / 16.89 / 89.68 | 20.61 / 20.64 / 90.00 | 26.91 / 26.99 / 90.49 |
| JS copy | 2.34 / 2.37 / 89.52 | 4.36 / 4.39 / 89.58 | 8.10 / 8.13 / 96.85 |
| Zig slice | 1.87 / 1.87 / 1.72 | 2.05 / 2.05 / 7.23 | 2.80 / 2.73 / 31.88 |
| Zig count | 1.84 / 1.84 / 1.72 | 2.01 / 2.00 / 7.23 | 2.61 / 2.61 / 31.88 |
| Linux | 2.75 / 2.75 / 1.30 | 3.01 / 3.01 / 1.30 | 4.50 / 4.46 / 1.31 |
| Native copy | 1.68 / 1.68 / 1.79 | 1.76 / 1.76 / 6.25 | 2.27 / 2.27 / 26.24 |

The copy controls estimate the cost of moving these bytes through cache. Linux RSS excludes
the page cache. Native peak comes from GNU time and live RSS from smaps. Their accounting
differs on small processes. Both Zig APIs already use caller memory.

Node wins at one isolated owner. Using the typed array intrinsic instead of constructing a
second destination view cut the observed Wasm median from 22.09 to 19.43 µs. That leaves
a gap. Wasm won 25 of 36 isolated pairs against Node and 31 of 36 after whole-file reads.

With the earlier study's whole-file workload first, one-owner Wasm fell from 41.86 to
12.64 µs against Node reuse at 16.48 µs. At 50 owners the earlier allocations dominated
peak RSS, 216.52 MB owned and 217.07 MB with reuse. Do not infer a general RSS win.

The filesystem image stayed byte-identical at 40,933 bytes. TypeScript's unminified internal
Files.js grew from 27,269 to 28,263 bytes with the same compiler. No allocator change.

```sh
# After the SDK build, run each mode in a fresh process. Rotate the order each round.
for mode in owned reuse warm-owned warm-reuse; do
  for backend in zembed node memory; do
    taskset -c 2 node bench/files-tools.ts sample "$backend" 1 1 "$mode"
  done
done
```

## Run the native controls

Use Zig 0.17.1 on Linux x86-64 and the nine sources from `7e0d00c`. The worker checks
their digest. Use the build's generated realm module for the SDK import graph. This
files-only program never opens an interpreter.

```sh
# Reuse the SDK graph from the stock benchmark's compile command.
mkdir -p zig-out/bin
zig build bench-files -Doptimize=ReleaseSafe --verbose 2>&1 |
  grep 'Mroot=bench/files.zig' | head -1 |
  sed -E 's/^info\(verbose\): //;s@-Mroot=bench/files.zig@-Mroot=bench/files-tools-native.zig@;
    s/-Osafe/-Osafe -fstrip/g;s@ --listen=-@ -femit-bin=zig-out/bin/files-tools-native@' | sh

# Rotate the order each round. Each command runs a new process.
for owners in 1 10 50; do
  for backend in zembed linux memory; do
    taskset -c 2 zig-out/bin/files-tools-native "$backend" "$owners"
  done
  taskset -c 2 zig-out/bin/files-tools-native zembed "$owners" into
done
```

Each row contains backend, owners, setup wall and CPU ns, read wall and CPU ns, then three
RSS samples in bytes: before setup, after setup and after reads. Prefix the round number.
Divide setup by owners and reads by 500. The worker reads RSS from `/proc/self/smaps_rollup`.

For the size sweep append a page count from 25 through 2,048. This repeats the bytes of
`run.zig` to fill that many 4 KiB pages and empties the other files. Prefix the page count
before the round. Zero in a CSV means the original corpus, with no extra argument.

Build each prototype in a separate checkout at `3ea5347`. Point `-Mfiles` at its
`src/files/volume.zig` and use a distinct output path. Run that binary with `zembed`
and label the CSV row with its variant. The study lists each change and round count.
