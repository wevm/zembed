# Replacements cost less even through the first line lookup

**Keep one private copy of each byte.** On Wasm, fill the reserved pages directly. On
native x86-64, bring the next source lines into cache while the current lines supply the
copy and index. Time the first text read too, since a byte write can defer indexing.

```text
8 MiB of ASCII, Node 26.13.1               Write only    Write + read

Host --> Wasm input --> private pages        1.564 ms       2.326 ms
Host -----------------> private pages        0.748 ms       1.265 ms
                              |
                              +--> one new revision in either case
```

The [samples](replacement-paths.csv) compare warm private files on one virtual Xeon core.
`prev` uses the packed build from the [first study](#the-first-study-compared-two-index-strategies).
`sdk` adds the native copy changes and direct Wasm uploads. Neither measures durable storage
or peak DRAM bandwidth. Compare within each row, since the drivers use different inputs.

## Rust beats Wasmer at both replacement sizes

The [native loop](https://github.com/wevm/zembed/blob/v0.46.1/src/files/blocks.zig) prefetches two cache lines per
128 bytes, up to 2 KiB ahead. It clamps the hints to the source. The same loads supply
the streaming stores, newline counts and ASCII checks. One fence precedes publication.

Below 2 MiB, the native path copies in 128-byte groups without prefetch. Both paths
require LLVM, x86-64 and AVX2. The Rust bridge also takes non-null slices and a required
result allocator. These trials measure the changes together.

| SDK | File | Previous, µs | Current, µs | Other library, µs | Wins vs previous | Wins vs other |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Rust | 64 KiB | 1.648 | 1.559 | Wasmer 1.632 | 41/42 | 39/42 |
| Rust | 8 MiB | 704 | 619 | Wasmer 896 | 38/42 | 41/42 |
| Zig | 64 KiB | 1.439 | 1.440 | LatticeDB 2.253 | 15/36 | 36/36 |
| Zig | 8 MiB | 620 | 553 | LatticeDB 956 | 31/36 | 36/36 |

The [Rust](../../../../../bench/storage/files.rs) and [Zig](https://github.com/wevm/zembed/blob/v0.46.1/bench/storage/workload.zig)
drivers alternate the original and reversed buffers. Check the final length and every byte.
Rotate and reverse the order of three fresh processes. Pool both series per SDK, 21 + 21
trials for Rust and 15 + 21 for Zig.

Zig's 64 KiB replacement time barely moved. On 8 MiB, a separate one-buffer workload
includes the first ASCII lookup. It took 489 µs against 517 µs before and won 31 of 36 pairs.

### Range reads show no consistent improvement

For aligned 64 KiB reads from 8 MiB, Rust took 2,858 ns against 2,826 ns before and
2,967 ns for Wasmer. Zig took 2,836 ns against 2,793 ns before and 3,390 ns for LatticeDB.
The respective raw copy controls took 2,606 and 2,575 ns.

The 95% intervals for median paired savings span −1.4% to +0.2% for Rust and −3.4% to
+0.6% for Zig. On a 64 KiB file, Zig's median read took 6.4% longer. Its raw copy also
slowed by 3.3%. Neither paired interval excludes zero.

Compute each saving as one minus the current time divided by its paired baseline.
Take the two central interval endpoints from the exact binomial sign test, with at most
2.5% per tail. These intervals describe this machine, without adjustment across workloads.

## Wasm avoids a whole-file staging copy

The [TypeScript host](../../../../../bindings/ts/src/internal/Files.ts) lends a fixed byte
view for a seed or whole byte write of at least 32 KiB. The [Wasm module](https://github.com/wevm/zembed/blob/9982db7f3c859ed4aaeee5db66c091e175e683f6/src/files/bridge.zig)
checks the path and reserves all growth before it calls `zfs.copy` for each run.

The module occupies 17,999 of 18,000 bytes. Creating an 8 MiB file required
[16 MiB less linear memory capacity](wasm-memory.md). Small inputs, appends and guarded
text writes still use the input buffer. The Rust Wasm example needs no imports.

Each pair runs both builds in fresh processes. Alternate the order across 21 pairs per host.
Each process changes the penultimate line in one buffer and replaces `log`. Report the
median of seven batch means after one warm-up. Check all bytes after each batch.

| Host | File | Write, µs | Write + ASCII read, µs | Faster pairs with read |
| --- | --- | ---: | ---: | ---: |
| Node 26.13.1 | 64 KiB | 4.79 → 3.22 | 12.10 → 10.83 | 20/21 |
| Bun 1.4.4 | 64 KiB | 6.76 → 5.86 | 10.97 → 8.47 | 21/21 |
| Node 26.13.1 | 8 MiB | 1,564 → 748 | 2,326 → 1,265 | 21/21 |
| Bun 1.4.4 | 8 MiB | 1,502 → 666 | 1,958 → 1,184 | 21/21 |

At 8 MiB, replacement through the first mixed UTF-8 lookup fell from 4.57 to 3.44 ms on
Node and 3.78 to 3.01 ms on Bun. The invalid variant must reject the read even when the
bad byte falls on the next line.

These runs isolate the four replacement workloads in [the TypeScript driver](../../../../../bindings/ts/scripts/files.ts).
Use a Node-compatible `Buffer` and compare the returned text with `line.toString()`.
Use 1,024 operations per batch at 64 KiB and 16 at 8 MiB.

### Short writes still use the input buffer

For 64-byte replacements on Bun, the first 13 pairs took 15.6% longer at the median.
In 29 more pairs the median fell by 3.7%. Across all 42 pairs, Bun took 1,051 ns against
1,060 ns but won only 18 pairs. The paired interval spans −16.7% to +5.5%.

On Node, 64-byte replacements took 606 ns against 646 ns and won 24 of 30 pairs.
At 4 KiB, Node took 693 ns against 689 ns. The 4 KiB line read took 5.3% longer at the
median and won 15 pairs. Neither 4 KiB interval excludes zero.

For these controls, reset `x` to 64 or 4,096 ASCII bytes before each batch. Repeat a
replacement, append, whole read or line read 4,096 times. Use 512 calls for the 4 KiB
append. Check the length after each batch. Discard three warm-ups and retain seven batches.

Pool 13 + 17 serial pairs on Node. A model check overlapped one repeat series, so the
samples use a full serial rerun of those 17 pairs. These controls test the shared bridge
below the threshold for direct writes.

### Compare path writes with two alternating buffers

The `alternate` rows use the absolute path `/work/log` and two independent buffers. One
holds 64-byte ASCII lines, the other only `0xfe`. Await each `writeFile` and compare the
entire file after each batch. Clear both inputs and check the file again.

| Host | File | Zembed, µs | Node VFS, µs | memfs 4.80.1, µs |
| --- | --- | ---: | ---: | ---: |
| Node | 64 KiB | 3.04 | 14.82 | 20.18 |
| Bun | 64 KiB | 5.43 | | 18.46 |
| Node | 8 MiB | 686 | 2,816 | 4,020 |
| Bun | 8 MiB | 899 | | 1,449 |

Zembed took less time in all seven trials against each [path API](host-controls.md).
Rotate the first backend between trials. Use the same batch sizes as above. These results
exclude open handles, text lookups and concurrent writers.

## The first study compared two index strategies

**Reuse exclusive pages and reserve only the growth.** Replacing 64 KiB took 55% less
time through both native SDKs. At 8 MiB the drop was 39% through Zig and 32% through Rust.
Each comparison uses the median time before and after the change.

The remaining tables use [seven trials of the earlier builds](native-storage.csv), before
prefetch and direct uploads. The `before` rows use the
packed prototype that indexed every replacement during the copy. The [base revision](https://github.com/wevm/zembed/commit/e0a8354ece51d3816152103cfb39a8a644ce1b12)
had no filesystem SDK. Neither build measures cold storage, durable commits or peak DRAM bandwidth.

### Include the first text operation

The [Zig driver](https://github.com/wevm/zembed/blob/v0.46.1/bench/files.zig) changes a byte on the penultimate line,
replaces the file and requests that line. It checks the bytes or the expected error on
every iteration. All six combinations took less time in seven of seven paired trials.

| Replace and read, µs | 64 KiB before | 64 KiB now | 8 MiB before | 8 MiB now |
| --- | ---: | ---: | ---: | ---: |
| ASCII | 3.38 | 2.53 | 714.08 | 499.55 |
| One four-byte scalar per line | 43.49 | 9.17 | 6,643.20 | 1,320.92 |
| Same text with an invalid final line | 43.42 | 9.34 | 6,417.10 | 1,328.94 |

The usual path copies adjacent pages in runs. It postpones indexing until the first text
operation. A later append can extend that index. A byte-only workload avoids a second pass.

At 2 MiB and above, LLVM x86-64 builds with AVX2 stream full pages past the cache.
The same loads count newlines and flag non-ASCII bytes. One store fence precedes publication.
The threshold exceeds this machine's 1,280 KiB L2. It does not predict another CPU's crossover.

The main run used AVX-512BW. A [second build](storage-controls.csv) targeted `x86_64_v3`
on the same CPU. The 8 MiB ASCII write and read took 649 µs before, 855 µs with deferred
indexing alone and 487 µs with 32-byte streaming stores. Deferral alone lost all seven
trials against both other builds.

The UTF-8 check skips ASCII around non-ASCII runs. If a vector ends inside a scalar, the
standard decoder resumes at the start of that vector. The mixed fixture keeps scalars
within vectors. Its speedup does not predict dense or arbitrarily aligned UTF-8.

The byte-only replacement below alternates two source buffers. The first-read workload
uses one. Compare each row with its own baseline, never subtract one from the other.

### Compare the same work within each language

Each call names `/work/log`. Zembed checks the view's grants on every call, even when the
last name matches. The other filesystems open and close a file per call. A workload with
a held handle needs a [different comparison](host-controls.md).

The tables report median nanoseconds per operation across seven trials. Lower is better.
Each trial starts a fresh process per backend and rotates which runs first. Each process
discards one warm-up batch, then reports the median of seven batch means.

### Zig reuses a caller buffer

| File | Operation | Before | Zembed | LatticeDB | Copy only |
| --- | --- | ---: | ---: | ---: | ---: |
| 64 KiB | Read 64 B | 94.5 | 68.5 | 185.8 | |
| 64 KiB | Read 64 KiB | 1,804.2 | 1,495.8 | 1,932.2 | 1,377.2 |
| 64 KiB | Append 64 B | 92.3 | 48.8 | 262.1 | |
| 64 KiB | Replace file | 3,152.0 | 1,424.4 | 2,195.1 | |
| 8 MiB | Read 64 B | 105.3 | 74.2 | 191.4 | |
| 8 MiB | Read 64 KiB | 2,942.9 | 2,747.0 | 3,380.6 | 2,544.5 |
| 8 MiB | Read 64 KiB, shift 1 B | 2,838.3 | 2,762.7 | 3,447.0 | |
| 8 MiB | Append 64 B | 107.7 | 71.4 | 382.0 | |
| 8 MiB | Replace file | 882,600.6 | 538,486.1 | 739,599.7 | |

Zembed took less time in all seven replacement trials at both sizes.
[LatticeDB MemoryVfs at 921f123](https://github.com/jeffhajewski/latticedb/blob/921f123783c2e75012d20a84a9f9cb635f3ef0b9/src/storage/memory_vfs.zig#L133-L178)
reuses owned 4 KiB chunks. The driver truncates only when the previous file was longer.

### Rust returns an owned vector

| File | Operation | Before | Zembed | Wasmer | `vfs` | Copy only |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 64 KiB | Read 64 B | 146.2 | 130.7 | 291.5 | 133.8 | |
| 64 KiB | Read 64 KiB | 1,625.0 | 1,573.9 | 1,712.6 | 2,932.3 | 1,414.3 |
| 64 KiB | Append 64 B | 145.5 | 106.7 | 226.3 | 11,696.9 | |
| 64 KiB | Replace file | 3,384.3 | 1,526.2 | 1,757.4 | 3,758.7 | |
| 8 MiB | Read 64 B | 153.6 | 134.9 | 294.6 | 135.8 | |
| 8 MiB | Read 64 KiB | 2,798.5 | 2,883.7 | 2,928.8 | 3,643.4 | 2,606.8 |
| 8 MiB | Read 64 KiB, shift 1 B | 2,937.4 | 2,869.2 | 2,923.4 | 3,650.1 | |
| 8 MiB | Append 64 B | 165.4 | 145.1 | 242.2 | 3,395,198.9 | |
| 8 MiB | Replace file | 928,418.8 | 631,172.0 | 679,241.0 | 6,995,306.6 | |

[Wasmer `virtual-fs` 0.705.0](https://docs.rs/crate/virtual-fs/0.705.0/source/src/mem_fs/file.rs)
uses asynchronous reads and writes. The driver uses `read_buf` to fill uninitialized capacity.
Zembed took less time in all seven 64 KiB replacements and five of seven 8 MiB replacements.
The larger result varies enough that it does not establish a consistent lead.

[`vfs` 0.13.0 MemoryFS](https://docs.rs/crate/vfs/0.13.0/source/src/impls/memory.rs)
effectively tied Zembed on short reads. Its writer clones the existing contents on append
and copies them on drop. Closing after each line makes that cost recur 128 times per batch.
This result does not predict streaming into one open writer.

### Range reads still pay for ownership and path checks

On 8 MiB, aligned 64 KiB reads reached 23.86 GB/s in Zig and 22.73 GB/s in Rust. The copy
controls reached 25.76 and 25.14 GB/s with the same offsets and result ownership.

The median Rust aligned read on 8 MiB took 3% longer than before in the main comparison.
In [21 more pairs](storage-controls.csv) with alternating order, it took 2,784.6 ns against
2,838.7 ns and won 18 pairs. The slowdown did not repeat.

Rust reserves the exact output size after the volume clamps the range at EOF. A split
read fills that vector directly. Zig uses caller memory. The [page layout](copy-costs.md)
keeps most 64 KiB windows contiguous and avoids updating the entire index on front edits.

ReleaseSafe filled a 4 KiB path buffer even on a cache hit. Absolute paths and repeated
relative paths now skip that buffer. The volume still checks grants and revisions.

### The staged build gained more on byte writes than on ASCII lookups

The earlier TypeScript SDK loaded a 17,815-byte filesystem module against an 18,000-byte budget.
It copied adjacent pages in runs and used SIMD128 on the first text access. The
[host samples](storage-controls.csv) compare it with the packed prototype (`prior`).

| Path replacement, 64 KiB, µs | Before | Zembed | Node VFS | memfs 4.80.1 |
| --- | ---: | ---: | ---: | ---: |
| Node 26.13.1 | 7.75 | 4.15 | 9.83 | 12.39 |
| Bun 1.4.4 | 7.00 | 4.31 | | 8.62 |

Run seven trials in fresh processes. Reverse the order on alternate trials. Await 4,096
writes per batch, alternating ASCII lines and `0xfe` bytes. Check the whole file after
each batch and again after clearing both inputs. The [host controls](host-controls.md)
describe the path APIs.

The [TypeScript driver](../../../../../bindings/ts/scripts/files.ts) also times the three
first-read workloads. With 8 MiB of mixed text, Node fell from 8.43 to 3.43 ms and Bun
from 11.37 to 3.16 ms. Both hosts improved in all seven pairs.

On 8 MiB of ASCII, Node took 1.76 ms against 1.70 ms before. Two operations per batch
leave little time to sample. A second experiment ran 21 pairs with 16 operations per batch
on one input. It checked all bytes after each batch.

| 8 MiB ASCII, ms | Node before | Node now | Bun before | Bun now |
| --- | ---: | ---: | ---: | ---: |
| `replace-ascii`, write alone | 2.14 | 1.38 | 2.36 | 1.52 |
| `replace-lookup`, write and read one line | 2.24 | 2.02 | 2.44 | 1.99 |

The write alone won all 21 pairs on each host. With the lookup it won 12 pairs on Node
and 17 on Bun. The Node result does not establish a consistent improvement through the read.

## Reproduce the comparison

Follow [Measure private files](../../../../../bench/METHOD.md#measure-private-files) for the
drivers, pinned dependencies, offsets, checks and batch sizes. The drivers compare every
warm-up range and each final file with independently constructed bytes outside timed batches.

Run serially on Linux x86-64, KVM, virtual Intel Xeon at 2.60 GHz, CPU 2. Use Zig 0.17.1
ReleaseSafe and Rust 1.97.1 with fat LTO. Both Zembed hosts use the same Zig storage code.
The timings include the SDK boundary and do not rank the languages themselves.

The [CSV](native-storage.csv) lists process medians in execution order. Group rows by
backend, file size and operation. Count a win only against the same trial number. For
throughput, divide 65,536 bytes by the median time in nanoseconds.
