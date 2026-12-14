# A single lookup can serve many short ranges

**Gather small excerpts from one file at one revision.** Repeating a path operation for
each excerpt costs more than copying the result. For page-sized excerpts an extra gather
can instead cost more than it saves.

```text
# One prepared Wasm query: 64 offsets into 8 MiB, 64 bytes each.
                         work per result             caller memory
raw        offsets ---> copy without lookup -------> [0][1] ... [63]
separate   offsets ---> 64 checked reads ----------> [0][1] ... [63]
scatter    offsets ---> copy individual spans -----> [0][1] ... [63]
fused      offsets ---> one lookup -> gather -+      [0][1] ... [63]
                                              |       ^
                                              +-------+ one 4 KiB copy
Slots follow input order, not file order.
```

## Keep result ownership fixed

Prepare the offsets and destination before timing. Read 64 ranges of 64 bytes each into
caller memory under a restricted grant. Times are microseconds per 4 KiB result, not per range.

| Host | Raw copies | Separate reads | Scatter | Fused read |
| --- | ---: | ---: | ---: | ---: |
| Native | 0.445 | 9.275 | 1.383 | 0.941 |
| Node | 2.226 | 22.482 | 6.520 | 2.247 |
| Bun | 2.159 | 49.035 | 8.831 | 2.363 |

Raw copies use the offsets without filesystem work. Separate reads repeat the checked call.
Scatter copies individual spans. The fused operation combines lookup and gathering. On Wasm
it copies the gathered result to the caller once. That path still moves the bytes twice.

Prepare 128 offset lists in an 8 MiB file. Vary alignment within a page. Vary the count
over 4, 16 and 64 and the range length over 16, 64, 256, 1,024 and 4,096 bytes. Grant
read access to that file alone.

Run the [packed prototype](copy-costs.md) on one Linux x86-64 CPU. Rotate the order in six
serial process trials per host. Discard two warm-ups per case and take the median of seven
samples, then the median across processes. Check every result byte outside timing.

Across all 45 host and range combinations, fused reads beat separate calls in all six trials.
At 64 ranges of 4 KiB each, scatter took 17.72 µs on Node against 19.38 µs fused. Native
and Bun also favored scatter at that size. Do not fix a universal threshold from these samples.

## Limit the conclusion to prepared queries

The Wasm instrument occupied 18,355 bytes with the alternatives and 17,399 bytes with the
fused path alone. Only the latter fit the experiment's 18,000-byte target. Neither number
includes a JavaScript API for building the query.

An explicit SIMD128 loop raised the smaller build to 17,510 bytes. At 64 ranges of 64 bytes
it helped Node by 12% and Bun by 3%. At 128 bytes per range it slowed Bun by about 9%.
Keep bulk copy unless the workload justifies a specialized loop.

The probe clips each range at EOF and concatenates results in input order. Separate checks
cover overlapping, duplicate, reordered and cross-page ranges. The run excludes concurrent
edits and input preparation. Measure both before selecting a public API. Separate calls can
observe intervening writes, whereas a grouped read promises one revision.
