# Measure private file tools

The [native follow-up](../specs/core/003-files/research/evidence/native-tools.md) separates
volume costs from the cost of the Wasm host. It also tests three allocation strategies.

## Searches and edits win, cold starts and handle reads lose

On Linux x86-64 (Intel Xeon at 2.60 GHz), twelve rounds produced 648 checked batches.
The [samples](files-tools-samples.jsonl) and [Uphill inputs](files-tools-metrics.txt) include
all fleet sizes. Each row below shows one session in microseconds per operation.

| Workload | Wasm median | Wasm p95 | Wasm CPU median | Node median | Node CPU median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Literal grep | 256 | 507 | 257 | 1,010 | 1,010 |
| Two-file patch and undo | 108 | 178 | 108 | 1,166 | 1,163 |

The [first grep](files-tools-before.jsonl) took 2,397 µs. Vector filters on the first and
last bytes and page indexes for line numbers reduced this to 256 µs. The optional module
fell from 33,307 to 31,609 bytes. The stripped ReleaseSafe native bridge object occupies
461,880 bytes before linking, including 248,842 bytes of text.

Cold setup took 12.17 ms against Node's 1.36 ms. At 50 owners it cost 1.48 ms per owner
against 0.75 ms. Peak process RSS reached a median 186.35 MB against 143.69 MB. Node's
files also use kernel cache outside this measure.

One 64 KiB handle read took 29.09 µs against 26.08 µs for Node and 26.24 µs for an owned
memory copy (2.25 versus 2.50 GB/s for Wasm and memory). At 50 owners the respective times
were 37.73, 33.45 and 20.24 µs. These results exclude resume and persistent storage.

## Reproduce the comparison

Run from the repository root on Linux with Node 26.13.1. Use an idle CPU for reported runs.

```sh
# Build the private filesystem and emit the SDK without Node's source loader.
zig build wasm-fs
pnpm --dir bindings/ts exec tsc --noEmit false --outDir dist --rootDir src --ignoreConfig \
  --target esnext --module nodenext --skipLibCheck --strict --exactOptionalPropertyTypes \
  --types node src/lite/index.ts src/programs/index.ts

# Rotate three backends for twelve rounds. Uphill appends, so start with an empty file.
: > bench/files-tools-metrics.txt
UPHILL_METRICS=bench/files-tools-metrics.txt taskset -c 2 \
  node bench/files-tools.ts 12 > bench/files-tools-samples.jsonl

# Compute decimal GB/s for each read batch, including allocation and the host boundary.
jq -r 'select(.workload == "read" or .workload == "handle") |
  [.backend,.sessions,.workload,.round,.bytes/.wall_ns] | @tsv' bench/files-tools-samples.jsonl
```

Pass `1` instead of `12` when Uphill repeats the command. Append `controls` to omit the SDK.
Without `UPHILL_METRICS`, stderr reports median and nearest-rank p95 for wall and CPU nanoseconds
per operation and RSS bytes. Percentiles cover batch means, not individual requests.

Each round runs each backend and fleet size in a fresh process. One worker holds 1, 10 or 50
independent sessions alive, then drives them serially. Each workload splits a fixed batch evenly
between sessions. One full warm-up precedes each timed batch. No worker forces collection.

The SDK shares one compiled module among distinct `Os` owners. Node uses `fs/promises` on separate
directories under `bench/files-tools-*` and removes them on exit. Both start with the same nine
source files, 478,076 bytes at `c36c110`. The digest covers each virtual path followed by its bytes.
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

Warm-up checks every read byte, path and match against the source. Timed batches check read lengths,
edge bytes, scan counts, truncation, mutation results and temporary contents. Workers compare both
edited files with their original bytes before reporting.

`seed` includes the first SDK import and Wasm load and compile once per fleet.
It excludes Node startup, the shared fixture read and creation of the Node scratch parent.
The memory control covers only reads, since it stores just one file.

`wall_ns` and `cpu_us` cover the timed batch only. CPU sums user and system time across process
threads. `seeded_bytes` records RSS after setup, `rss_bytes` after the batch and `peak_bytes`
the process high-water mark through that batch. RSS includes Node, setup and earlier workloads.

## Run the native controls

Use Zig 0.17.1 on Linux x86-64 and the nine sources from `3ea5347`. The worker checks
their digest. Use the build's generated realm module for the SDK import graph. This
files-only program never opens an interpreter.

```sh
# Find the image module from the stock benchmark's own compile command.
image=$(zig build bench-files --verbose 2>&1 |
  sed -n 's/.*-Mroot=bench\/files.zig .* -Mrealm_image=\([^ ]*\).*/\1/p' | head -1)
test -f "$image"
mkdir -p zig-out/bin
zig build-exe -OReleaseSafe -fstrip --dep sdk -Mroot=bench/files-tools-native.zig \
  -OReleaseSafe -fstrip --dep backend --dep files -Msdk=src/sdk/root.zig \
  -OReleaseSafe -fstrip --dep js --dep realm_image --dep cellrun -Mbackend=src/cell/cell.zig \
  -OReleaseSafe -fstrip -Mfiles=src/files/volume.zig -OReleaseSafe -fstrip -Mjs=src/zembed.zig \
  -OReleaseSafe -fstrip -Mrealm_image="$image" -OReleaseSafe -fstrip -Mcellrun=src/cell/cellrun.zig \
  -femit-bin=zig-out/bin/files-tools-native

# Rotate the order each round. Each command runs a new process.
for owners in 1 10 50; do
  for backend in zembed linux memory; do
    taskset -c 2 zig-out/bin/files-tools-native "$backend" "$owners"
  done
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
