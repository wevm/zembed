# Move a reduction to the pages

**An 8 MiB count needs a four-byte answer.** Scanning the file in place avoided a full
scratch write and reread. Across a 96 MiB input set, it reached about 95% of the throughput
of the same Wasm loop over contiguous input on Node and Bun.

This standalone experiment uses the original flat pages. The scan returns only a count.
The host supplies the seed bytes through Wasm memory. The [packed layout](copy-costs.md)
uses a different prototype. Do not multiply the two speedups.

```text
# One Wasm call counts one target byte in 8 MiB.
raw       contiguous input ----------------------------> scan
checked   grant -> path -> revision -> 2,048 pages
  |
  +-- pages  --> scan logical bytes in place
  +-- chunks --> gather 16 pages -> scan 64 KiB  (128 times)
  +-- whole  --> gather all pages -> scan 8 MiB  (once)

Each path -> 4-byte count == JavaScript histogram[target]
Hot: revisit one file.   Rotation: 12 files x 8 MiB = 96 MiB.
```

## Compare the same calculation four ways

Count occurrences of a varying byte. Call Wasm once per file. The raw control scans one
contiguous input without filesystem checks. The three file paths check read authority,
resolve the path and compare the revision before accessing the same bytes.

1. **Pages.** Walk logical page lengths directly. Ignore spare capacity in the last page.
2. **Chunks.** Gather up to 64 KiB into reusable scratch and scan each chunk.
3. **Whole.** Gather the entire file into reusable scratch and scan it once.

The timer includes no copy to JavaScript in any variant. Times are microseconds per 8 MiB
file. The first schedule revisits one file. The second rotates twelve independent files,
larger together than the virtual machine's reported 54 MiB last-level cache.

| Host and active input | Raw | Pages | Chunks | Whole | Whole / pages |
| --- | ---: | ---: | ---: | ---: | ---: |
| Node, 8 MiB | 339 | 317 | 561 | 979 | 3.09× |
| Node, 96 MiB | 979 | 1,033 | 1,138 | 2,587 | 2.50× |
| Bun, 8 MiB | 344 | 304 | 564 | 967 | 3.19× |
| Bun, 96 MiB | 1,024 | 1,073 | 1,186 | 2,606 | 2.43× |

Use the larger working set to size the opportunity. Its direct page rates were 8.12 and
7.82 GB/s. With one hot file the page loop even beat the raw loop. The loops have different
call boundaries and alignment. Neither control establishes a hardware maximum.

## Reduce once per page

The first loop formed a mask and counted its set bits every 16 bytes. The second compared
64 bytes at a time in four independent 16-byte vectors. Subtract an all-ones match mask to
increment each matching lane. Widen before the final sum.

One full page gives each lane at most 64 increments. Combining all four in eight bits would
wrap at 256 for a repeated byte. Sum pairs first, widen to 16 bits, then add the pairs.
Use the mask loop and a scalar tail for the remaining bytes.

In a separate single-file run, page time fell from 570 to 327 µs on Node and 588 to 332 µs
on Bun. Alternating page allocations between two files raised the latter times to 405 and
397 µs. One 64 KiB file still cost 2.00 µs on Node versus 1.57 µs raw.

## Reproduce the controls

Build Zig 0.17.1 for `wasm32-freestanding` with SIMD128, ReleaseSmall and Binaryen 133
`wasm-opt -Oz`. Pin Node 26.13.1 or Bun 1.4.4 to one Linux x86-64 virtual Xeon CPU.
Exclude compilation, input generation and seeding from the timer.

Start at 273. For each byte, update `s = (1664525 * s + 1013904223) mod 2^32` and use
`32 + ((s >> 16) % 95)`. Append 4 KiB at a time. Build an independent histogram in JavaScript.
Compare every timed sum against that histogram.

Rotate the four paths each batch. Run 24 scans per path, discard the first batch and take
the median of 15. Alternate the two schedules twice in each of three processes. Report the
median of six batch medians per schedule.

For the separate loop comparison, use 12 rotating batches and three processes. Run 16 scans
at 8 MiB and 2,048 at 64 KiB. Compare all 256 target values before timing. Reject a stale
revision and a denied read. Check all-match inputs around 16, 64, 4,096 and 65,536 bytes.

## Keep the scan inside the volume

Try the same pattern on literal search. Carry partial matches across pages. Pin the version
across yields and charge by bytes visited, even for zero matches. Return bounded offsets.
Test a match split by a page, a concurrent edit and a cancellation before the final byte.

Use a direct copy when the caller needs every byte. A reduction helps only when it replaces
data movement. The experiment measures no regex engine, concurrent writers, fuel or storage I/O.
