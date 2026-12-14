# A second index level helps some edits and slows others

**Treat 4 MiB as a crossover in one experiment, not a promotion rule.** It was the first
sample where the 32-entry tree beat the original flat index on both resize patterns.
The prototypes used Zig 0.17.1 on Linux x86-64, outside the SDK release.

```text
# Each pair grows and shrinks the same 64-byte seed line.
first: line one ----+
                    +--> A -> BB -> A   (read and guard each edit)
scattered: hash(i) -+

First line grows by one byte. Track a later, untouched group of pages.
flat    [earlier pages] ... [page end +1][page end +1] ...
tree    [earlier leaves] .. [leaf end +1]
                             |
                             +-- local page ends stay fixed (up to 32)
```

## Count metadata changes separately from payload copies

Both layouts store up to 4 KiB per payload. Each page has 32 cumulative newline counts
of two bytes each. After a binary search, a line boundary needs a scan of at most 128 bytes.
Both layouts leave later payloads in place when an earlier line grows.

The flat layout keeps a pointer and cumulative byte and line totals per page. Growing the
first line adjusts every following entry. The tree keeps local totals in each leaf and
adjusts the following leaf totals at the root. It still scans part of the root.

| Initial file | First line, flat | First, tree | Scattered, flat | Scattered, tree |
| --- | ---: | ---: | ---: | ---: |
| 64 KiB | 1,077.5 | 1,165 | 1,270.5 | 1,427.5 |
| 2 MiB | 1,595.5 | 1,283 | 1,883.5 | 1,956 |
| 4 MiB | 2,223.5 | 1,348.5 | 2,216.5 | 2,087.5 |
| 8 MiB | 3,486.5 | 1,422.5 | 2,930 | 2,254 |

Values are ns per native read and guarded edit. Each process ran one warm-up and seven
batches of 4,096 operations. Take each process's median, then the median across four processes.
These are batch times per operation, not latency percentiles.

Seed 64-byte lines with one `A` and a final newline. Alternate `A` to `BB` and back at
the same line. For pair `i`, wrap `i * 2654435769` to 32 bits, shift right ten and reduce
modulo the initial line count. The first-line control always uses line one.

## Reads and size can reverse the choice

In a separate 8 MiB run, 64-byte reads cost 217 ns flat and 230 ns with the tree.
Equal-width read and edit cost 509 and 536 ns. `wasm-opt -Oz` produced 16,607 and 20,597
bytes respectively. The larger module exceeded the experiment's 18,000-byte target.

The tree helps [retained versions](copy-on-write.md). For an exclusive file, moving the
origin of the cumulative counts can instead update the shorter side. Compare both against
fragmented files and many retained roots before accepting a size increase.
