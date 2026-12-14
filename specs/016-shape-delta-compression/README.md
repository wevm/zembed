# 016. Shape-delta compression

**Shape-delta compression turns repeated heap layouts into repeated byte sequences without changing any restored offset.**

## Motivation

A heap cell is an allocation with a header and a payload. Cells of equal size and kind often
place offsets or counters at the same positions. Those numbers change together, so the
differences can repeat where the original bytes do not.

Grouping cells by layout would break heap order and require a permutation to undo the grouping.
Instead the writer predicts each payload from one earlier cell. A byte compressor can then
replace repeated differences with short references, including repetitions across cell boundaries.

## Design

### Two independent histories

The [snapshot](../015-snapshots/README.md) supplies `pinned`, the end of its initial realm,
and `top`, the first unused byte. Only the $N=\mathrm{top}-\mathrm{pinned}$ bytes above that boundary enter
this codec. Realm replacements below it use a separate format.

```text
write:   heap suffix -> subtract earlier payloads -> LZ77 -> u32 length + packed bytes
read:    heap suffix <- add earlier payloads      <- LZ77 <- packed bytes

history for subtraction: 1,024 offsets into original or reconstructed cells
history for LZ77:        last 65,535 bytes of the difference stream
```

LZ77 represents a repeated byte string by its distance and length. Its history must contain
differences, not restored payloads. The reader therefore expands the entire byte stream into
the heap before it adds any payloads in place.

### Shape prediction

Here a **shape** means the triple `(kind, flags, size)` from a 16-byte header, not the names
or order of JavaScript properties. Size includes the header and padding. The writer copies the
whole suffix, then walks cells from $\max(\mathrm{pinned},16)$ to skip the reserved null region.

```text
byte offset in cell
0      1      2     3    4       8         12     16                    size
| kind | flags| mark| pad| size  | forward | len  | payload and padding  |
|               unchanged header                | u32 differences      |
```

The low byte of the key holds `kind` and the next byte holds `flags`. For key $k$ and
cell size $s$, the bucket takes the high ten bits of a wrapped product. Here $\oplus$
means bitwise exclusive OR.

$$
\mathrm{bucket}=\left\lfloor\frac{((k\oplus s)\cdot2654435761)\bmod 2^{32}}{2^{22}}\right\rfloor.
$$

Each bucket starts at offset zero, meaning empty. A nonzero offset predicts the current cell
only if all three shape fields match. A collision replaces the earlier candidate even on a miss.
No search continues to older cells.

For each little-endian 32-bit payload word $x$, let $b$ denote the corresponding earlier
word on a hit, zero otherwise. The reader recovers $x$ from the stored difference $d$.
Each 16-byte block has four independent lanes.

$$
d=(x-b)\bmod 2^{32},\qquad x=(d+b)\bmod 2^{32}.
$$

```mermaid
flowchart TD
    H[Current header] --> B{Same shape in bucket?}
    B -->|Yes| P[Use earlier payload]
    B -->|No| Z[Use zero words]
    P --> D[Subtract on write or add on read]
    Z --> D
    D --> U[Replace bucket with current offset]
    U -->|Next cell| H
```

Both sides then place the current offset in its bucket. The writer reads predictors from the
original heap, not its output. The reader uses already reconstructed bytes. Neither side
needs a hit flag, a payload type or a list of predictor offsets on the wire.

### Byte encoding

A **literal** travels as itself. A **match** repeats bytes from earlier output. Each sequence
starts with a token split into two four-bit counts. Counts include no token or distance bytes.

```text
token bits      7             4 3                  0
                | literal count | match length - 4 |

ordinary        token  literal extension?  literals  distance:u16  match extension?
last            token  literal extension?  literals  end of packed input
```

A count below 15 stands alone. At 15 the reader adds extension bytes until a byte below 255,
including that last byte. An exact multiple of 255 extra bytes therefore requires a final zero.
The minimum match length is four bytes.

Let $p$ count output bytes after the literals. The little-endian distance must lie in
$[1,\min(65535,p)]$. The writer always ends with a literal-only sequence, even for an empty tail.
Input exhaustion after the literals identifies that sequence, not the low token bits.

### Match selection

The writer hashes each four-byte prefix into a table of recent positions. Each position links
to the previous position in the same bucket. The snapshot writer tries at most 68 candidates
within the distance limit, newest first.

The longest match wins, with the newest candidate winning ties. A mismatch just beyond the
current best length rules out improvement. Otherwise `matchLen` compares eight bytes at a time
and locates the first difference by counting low zero bits in the exclusive OR.

The writer commits immediately to a match of at least four bytes. It indexes every consumed
position with four bytes available, including positions inside the match. On a miss it advances
one byte and leaves that literal pending until the next match or the end.

### Expansion and failure

A match may exceed its distance. Its logical source advances one byte per output byte, so a
later part of the match can read an earlier part. Copying the original source range once would
not implement this recurrence.

| Condition | Copy rule |
| --- | --- |
| Distance one | Fill with the preceding byte. |
| Distance at least 16 and at least 15 bytes free after the match | Copy successive 16-byte blocks. Each source block ends before its destination starts. |
| Other matches | Copy at most the available repeated prefix, doubling that prefix after each full copy. |

Short literal copies may also use 16 bytes when both buffers have room. Only the logical count
advances the output position. Later output overwrites any extra bytes before success.

The decoder checks literal spans, distance, match room and exact final size. Missing extension
bytes, truncated distances and size mismatches return `BadImage`, which snapshots map to
`BadSnapshot`. Expansion alone establishes no cell boundaries.

The [heap walk](../030-restore-validation/README.md) checks each header's extent before adding
differences and checking payload structure. The writer needs temporary storage for the difference
stream and packed output. Allocation failure there reports `OutOfMemory`.

## Laws and invariants

- **Predictor agreement.** Equal reconstructed prefixes imply equal bucket offsets and equal predictor words at the next cell. Collisions affect compression, not reversibility.
- **Word identity.** Addition cancels subtraction independently in each lane. No carry crosses a word boundary.
- **History discipline.** A match reads only the logical output prefix. Speculative copy bytes never extend that prefix.
- **Progress.** With representable lengths and sufficient buffers, each cell advances at least 16 bytes. Each token and extension consumes input. Every match copy advances output.

## Alternatives

| Strategy | Time | Space |
| --- | --- | --- |
| LZ77 alone | Omits the cell walk but must find identical bytes | No predictor table. Changing offsets can interrupt matches. |
| One predictor per distinct shape | Avoids collision misses at the cost of dictionary lookup | Grows with the number of distinct triples. |
| One predictor per bucket | One lookup per cell plus linear word work | Fixed 4 KiB of offsets on each side. |
| Best parse across match choices | Compares future costs instead of committing immediately | A full cost table needs space proportional to input length. |

The encoder rounds the head count up to a power of two between 256 and 65,536. Its link ring
holds $\max(1,\min(N,65536))$ positions. A full ring exceeds the distance limit, so reuse cannot
overwrite an eligible link.

At four bytes per entry these two tables cost at most 512 KiB together, excluding the streams.
The reader needs neither search table. These are layout bounds, not measured memory peaks.
The transform preserves length and the packed result need not shrink.

## Verification

- **Model proof.** [Lean `Delta.undo` and `Delta.roundtrip`](../018-cells/lean/Execution.lean)
  prove cancellation and reconstruction for arbitrary lists, initial tables and hash functions.
  [The stale-base mutation](../018-cells/lean/execution.mutations.json) retains encoded words.
  The proof excludes Zig layout, vector loads and LZ77.
- **Simulation.** The [shared runner](../../tests/sim/zembed.zig) checks immediate byte identity
  after thaw and compares continued execution with an unsliced run. The
  [`delta_sign` mutation](../../tests/sim/zembed.mutations.json) subtracts during expansion.
- **Malformed records.** The [snapshot fuzzer](../../src/snapshot_fuzz.zig) edits records and
  refreshes the checksum. This exercises the integrated decoder, not every possible distance,
  extension count or overlap boundary.
- **Measurement.** [The lifecycle runner](../../bench/cells.zig) uses [the snapshot driver](../../bench/cell_snap.zig)
  to save 20,000 objects at a host wait and check the resumed answer `20001`. `snapshot-size`
  covers the full record. `thaw` includes process startup, settlement and exit. Neither isolates
  the predictor's contribution.

```sh
# Check the word model and integrated reader, then measure the whole cell.
zig build proofs -Dlean="$(command -v lean)"
zig build sim
zig build mutate -Dpackets=sim-zembed
zig build fuzz-snapshot --fuzz=10K
zig build cell-metrics
```

### Example: find pending orders that never shipped

```js
// Keep only the fields needed to check fulfillment.
const orders = await tools.pendingOrders({ warehouse: 'SEA' })
const rows = orders.map(order => ({ id: order.id, due: order.shipBy }))
const shipped = new Set(await tools.shippedIds({ ids: rows.map(row => row.id) }))
text(rows.filter(row => !shipped.has(row.id)))
```

At `shippedIds`, the snapshot holds `{ id, due }` pairs. Consecutive order IDs and repeated ship dates produce small or zero differences.

## References

- [Shape transform](../../src/snapshot.zig): `slot`, `earlier`, `deltaEncode`, `Decoder.expand`
- [Heap header](../../src/heap.zig): `Header`
- [Byte codec](../../src/lz.zig): `compress`, `writeSequence`, `decompress`, `copyMatch`
- [Realm image filter](../../src/zembed.zig): `filterImage` uses different predictors and a 512-candidate compression search for images.

[Specs](../README.md)
