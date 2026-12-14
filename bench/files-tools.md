# Measure private file tools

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
