# Native handles approach copy speed

The [Wasm study](../../../../../bench/files-tools.md) found slower cold starts and positional
reads than Node. Test the same bytes through native hosts before changing the volume.
Prefer caller buffers for repeated reads. Keep the 48-page slab.

```text
Nine files, 478,076 bytes                  Fresh seed     64 KiB read
  Zig SDK    -> private pages -> buffer       261 us         1.84 us
  Linux ext4 -> page cache    -> buffer       475 us         2.75 us
  Copy       -> owned bytes   -> buffer       206 us         1.68 us

Wasm experiment: change who allocates the destination
  Owned result per call       -> 31.14 us
  One buffer per open         ->  7.31 us
```

## Evidence

### Native setup and reads beat the Linux file control

The [worker](../../../../../bench/files-tools-native.zig) uses the Zig SDK at `3ea5347`,
Zig 0.17.1 ReleaseSafe, Linux x86-64 and CPU 2 on an Intel Xeon at 2.60 GHz.
Each [round](../../../../../bench/files-tools-native.csv) rotates the backend order.
Run one process at a time. Keep each fleet live and serve its owners serially.

Setup starts after the corpus read and digest check. Each owner receives nine private files.
Linux creates directories and writes files without sync. Memory duplicates all nine buffers
without names or permissions. Neither control provides version checks.

Warm up with 500 reads and compare every byte. Time 500 more, including one open and close
per owner for files. Check lengths and edge bytes. Each offset follows the original study.
Forcing the SDK offset to zero failed with `BadRead`.

Times below use µs per owner or read. Wall columns show median / nearest-rank p95 across
24 batch means. CPU columns show median process time. RSS shows median growth at seed in
decimal MB, relative to the same process before setup.

| Owners | Backend | Seed wall | Seed CPU | Read wall | Read CPU | RSS |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | SDK | 261 / 324 | 261 | 1.84 / 2.19 | 1.84 | 0.62 |
| 1 | Linux | 475 / 641 | 475 | 2.75 / 3.58 | 2.74 | 0.004 |
| 1 | Copy | 206 / 272 | 206 | 1.68 / 2.19 | 1.68 | 0.50 |
| 10 | SDK | 266 / 365 | 265 | 2.02 / 2.59 | 2.02 | 6.11 |
| 10 | Linux | 447 / 622 | 441 | 2.96 / 3.72 | 2.94 | 0.004 |
| 10 | Copy | 220 / 302 | 215 | 1.76 / 2.18 | 1.75 | 4.96 |
| 50 | SDK | 280 / 299 | 279 | 2.61 / 3.17 | 2.61 | 30.52 |
| 50 | Linux | 452 / 479 | 447 | 4.36 / 4.81 | 4.29 | 0.004 |
| 50 | Copy | 225 / 251 | 222 | 2.28 / 3.00 | 2.26 | 24.78 |

One owner reaches 35.6 GB/s against 39.0 GB/s for a hot copy. This working set fits in
private L2. Neither number measures DRAM bandwidth. Linux keeps file data outside process
RSS. Compare resident data with the copy control, not Linux's 4 KiB process increase.

### Avoid the full slab fill, but check streaming writes

The corpus needs 121 pages. Changing `pages` from 48 to 31 in `src/files/blocks.zig`
cuts reserved slots from 144 to 124. At 50 owners `small` cut growth to 26.67 MB.
But 32 pages need two small slabs. RSS grew from 0.213 to 0.305 MB there.

The [boundary sweep](../../../../../bench/files-tools-boundaries.csv) found the same reversal
at 94 pages. Smaller slabs lost setup time in all 12 rounds there. Avoid a size tuned to
this corpus.

Zig's `Allocator.allocBytesAligned` fills undefined bytes in ReleaseSafe. `objdump -d`
shows `0xaa` and `0x30f40` after allocation: 200,512 bytes per slab. In a detached checkout,
`lazy` replaced `gpa.create(Slab)` in `Space.take` with `gpa.rawAlloc` at the same size
and alignment. It still initializes every header.

In the [paired rerun](../../../../../bench/files-tools-lazy.csv), 50 owners used 25.81 MB
above baseline against 30.52 MB. Cold time fell from 337 to 280 µs per owner in median,
with 20 wins in 24 rounds. Reads rose from 2.84 to 3.05 µs. Compare within runs only.

At 2 MiB `File.overwrite` switches to non-temporal stores on this CPU. The lazy variant
lost at 8 MiB. `touch` adds one volatile zero store to the first byte of each newly acquired
page before the streaming pass. It leaves the other paths alone.

| Pages | Stock seed µs | Lazy µs | Touch µs | Touch wins over lazy |
| ---: | ---: | ---: | ---: | ---: |
| 511 | 1,090 | 854 | 768 | 12/18 |
| 512 | 1,209 | 1,358 | 1,108 | 17/18 |
| 513 | 1,176 | 1,328 | 1,080 | 18/18 |
| 2,048 | 4,717 | 5,954 | 4,673 | 18/18 |

The [stream sweep](../../../../../bench/files-tools-stream.csv) shows recovery, not a clear
8 MiB win over stock (11/18). At 511 pages both prototypes skip the touch. Their spread
illustrates timing noise. Before adoption, check partial writes, page reuse and fork isolation
with nonzero recycled bytes. Never touch a page a retained root still owns.

### The Wasm host pays for loading and result allocation

The [host probe](../../../../../bench/files-tools-probe.csv) rotated six variants over twelve
rounds on Node 26.13.1. It used the original 31,609-byte Wasm in every SDK run.
The native allocation experiments above do not affect these results.

| Variant | Cold ms, 1 owner | Read µs, 1 owner | Read µs, 50 owners | Seed RSS MB, 50 owners |
| --- | ---: | ---: | ---: | ---: |
| Stock | 12.79 | 31.14 | 42.69 | 142.82 |
| Direct upload from 4 KiB | 12.81 | 31.73 | 46.11 | 141.96 |
| Upload and reuse | 12.09 | 7.31 | 15.67 | 141.47 |
| Both plus bundle | 7.45 | 7.18 | 15.99 | 133.73 |
| Node with reuse | 1.45 | 17.60 | 23.29 | 89.99 |
| Memory with reuse | n/a | 4.34 | 3.99 | 92.16 |

Reuse beat Node in all 36 paired batches. Keep the owned result as default. Consider a
separate caller-buffer operation after checking EOF, short destinations and cursor preservation.
The smaller upload threshold alone saved little. Keep the original threshold.

Bundling cut median first load from 7.38 to 3.26 ms. It did not close the cold gap or
fix peak memory. Peak RSS through the handle batch rose from 180.14 to 187.44 MB at
50 owners. Earlier whole-file reads also contribute to this peak.

### Reproduction

Follow the [commands](../../../../../bench/files-tools.md#run-the-native-controls). Rotate
stock, Linux, memory and small for 24 rounds. Alternate stock and each slab variant for
12 rounds per size. Rotate stock, lazy and touch for 18 rounds around the streaming boundary.

For the host experiment use `node bench/files-tools.ts sample BACKEND OWNERS ROUND` in a
separate checkout. Record `load_ns` after compilation, before owner creation. Keep the
seed and handle rows. The memory control copies only `run.zig`. RSS here includes Node.

For `upload` lower the direct upload threshold from 32 to 4 KiB. For `reuse` also pass one
64 KiB destination per open. Copy the reply view with `Uint8Array.set` before returning
the populated prefix. Give Node and the memory control one destination per batch too.

For `bundled` re-export only `Os` from the emitted lite entry and `fs` from programs.
Run Bun 1.4.4 `build --target=node` and import the resulting 56,835-byte module once.
All variants check bytes against the source. None measures durable storage or process startup.
