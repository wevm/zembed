# Keep the revision check and remove a copy

**Separate page ownership from physical placement.** A file can own 4 KiB pages individually
while a large read copies long runs of adjacent bytes. For a caller that only needs a count,
[scan the pages directly](page-scans.md) instead.

```text
# One 64 KiB window spans 16 logical pages in the 8 MiB input.
window (i * 7919) mod 128                             destination
  |
  +-- raw copy ---- [64 KiB at the same offset] ----> caller
  +-- flat read --- [4 KiB][64 B][4 KiB] ... -------> caller
  +-- packed read - [4 KiB][4 KiB][4 KiB] ... ------> caller
                    ^ headers live outside the run

Packed file: 42 full slabs x 48 pages + 32 pages in the last slab
             2,005 touching pairs + 42 breaks = 2,047 pairs
```

These are warm, in-memory prototype measurements. No SDK release, host disk, persistence,
snapshot or guest interpreter participates. The results compare complete designs. They do
not isolate the gain from any single optimization.

## Pack data together and move the origin

The [first layout](wasm-memory.md) put a directory between neighboring payloads. The next
layout grouped 48 payloads per slab and kept their headers separately. Freeing in reverse
order preserved adjacency on reuse. Coalesce only consecutive addresses within the same slab.

With 64 KiB input chunks, 2,005 of 2,047 consecutive page pairs in an 8 MiB file touched.
Wasm capacity after range reads fell from 17 to 11.6875 MiB. A whole-file read still
raised it to 27.6875 MiB. A mostly empty slab can cost more for a small workspace.

Store cumulative byte and line counts relative to one origin. For a two-byte insertion near
the front, subtract two from the origin and preceding stops. The suffix now reads two bytes
later without a single write to its counters. Compare distances after subtracting the origin.

Update the shorter side. A middle edit still touches half the index. Keep the
[tree](file-index.md) as a candidate for shared versions. Size alone no longer justifies
promotion on this workload.

## Compare with the same memory copy

Run Zig 0.17.1 ReleaseSafe on Linux x86-64, pinned to one virtual Xeon core. Rotate the
first executable. Seed 8 MiB of 64-byte lines. After one warm-up, take the median of seven
batches of 4,096 operations, then the median over 18 matched processes per layout.

| Native operation, ns | Flat | Tree, 32 entries | Packed flat | Wins over both |
| --- | ---: | ---: | ---: | ---: |
| Read 64 bytes | 229 | 254 | 119.5 | 18/18 |
| Read and resize first line | 3,523.5 | 1,411 | 746 | 18/18 |
| Append 64 bytes | 170.5 | 185.5 | 143 | 18/18 |
| Read 64 KiB | 2,986.5 | 3,042.5 | 2,859.5 | 12/18 |
| Copy 64 KiB without a filesystem | 2,586.5 | 2,615 | 2,556 | 7/18 |

For range length `n` and file size `s`, read offset `((i * 7919) % (s / n)) * n`.
Copy the same window into caller memory for the control. Compare **22.92 GB/s with 25.64 GB/s**
in the packed executable. This is a copy reference for that working set, not peak DRAM bandwidth.

The median paired read advantage over flat was 111 ns. The fifth and fourteenth of 18
differences were −31 and 209 ns. The sample does not settle that comparison. In six separate
[scattered edit](file-index.md) trials, packed flat took 1,366.5 ns against 2,289.5 ns for the tree.

## Preserve ownership at the Wasm boundary

Count newlines during the SIMD payload copy. Skip ASCII runs during UTF-8 validation but
retain incomplete scalars across writes. Reuse encoded paths only for the same access scope
and a live memory view. A caller may mutate any returned byte without changing the file.

Use Node 26.13.1 and Bun 1.4.4. Await each path operation. Repeat the native batch schedule
in three fresh processes per variant. Read from 8 MiB into a fresh array. For replacement,
alternate 64 KiB of ASCII with `0xfe` bytes in a 64 KiB file.

| Operation, µs | Node flat | Node packed | Bun flat | Bun packed |
| --- | ---: | ---: | ---: | ---: |
| Read 64 bytes | 1.329 | 0.717 | 1.491 | 0.803 |
| Read 64 KiB | 16.046 | 10.033 | 11.957 | 9.688 |
| Replace 64 KiB | 75.493 | 7.124 | 90.512 | 7.101 |

The packed Wasm prototype required SIMD128 and occupied 16,596 bytes. The original flat and
tree modules occupied 16,607 and 20,597 bytes. Running `wasm-opt -Oz` to convergence on scalar
flat alone yielded 16,542 bytes. Build settings reverse the size comparison.

Compare every file with an independent string after 5,000 random splices. Check 70,536
split inputs against `node:buffer.isUtf8`. Removing the origin adjustment lost the last
line after a front deletion. Changing scopes and splitting four-byte scalars caught two
more incorrect shortcuts. Repeat with [pinned pages](copy-on-write.md) before combining layouts.

## Separate the allocation from the copy

In a separate experiment, cycle through 128 disjoint 64 KiB windows of an 8 MiB file in
stride-7,919 order. Compare a fresh result with a reusable destination and a raw copy of
the same spans. Native fresh results include an external `smp_allocator` allocation and free.

| Warm contiguous window, µs | Raw copy | Checked, reusable | Checked, fresh |
| --- | ---: | ---: | ---: |
| Node | 3.334 | 3.325 | 10.335 |
| Bun | 3.061 | 3.488 | 11.062 |
| Native | 3.150 | 2.922 | 26.536 |

Use the [six-process schedule](vector-reads.md) and check all bytes outside timing. The
native allocator result depends on the size class. The raw control still handles descriptors
and cache effects. A lower checked median does not establish a hardware limit.

Alternate 4 KiB appends to two files to force 16 spans per window. Touch a separate 128 MiB
array before each timed pass. Direct host copies then lost to a Wasm gather in all six
trials on Node and Bun. A smaller copy count alone cannot predict elapsed time.
