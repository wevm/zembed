# JS-024. Binary data

**An `ArrayBuffer` owns bytes that typed arrays interpret as fixed-width elements and `DataView` interprets at byte offsets.**

## Motivation

Several views can overlap the same bytes without agreeing on a number format, alignment or
byte order. A write must affect every alias. Resizing can invalidate one view while leaving
another usable. Transferring the bytes must invalidate all views of the original buffer.

The engine must preserve these relationships when the collector moves storage and when a
different host restores a snapshot. A pointer into host memory would capture neither the
buffer's identity nor its current bounds.

## Design

### Storage and units

A **view** records how to locate bytes in a buffer, not a copy of those bytes. A **kind**
selects an element width and conversion rules. The buffer points by heap offset to one raw
cell, an allocation whose byte payload contains no references for the collector to follow.

```text
object          value          a             b                 c          d
typed array     buffer  ----+  byte offset   element count     kind       tracking bit
DataView        buffer  ----+  byte offset   byte count        -          tracking bit
                            |
                            v
ArrayBuffer     -              bytes offset  current bytes B   maximum M  flags
                               |
                               v
                               [0, B) visible | [B, M) reserved
```

The flags distinguish resizable, detached and immutable buffers. A fixed buffer reserves its
initial length. A resizable buffer reserves its maximum at construction. The initial length
cannot exceed that maximum. `newBuffer` rejects capacities above $2^{31} - 1$ bytes with
`RangeError`. The host heap can exhaust its space below that limit.

### Buffer transitions

| Operation | Preconditions and effect |
| --- | --- |
| Resize to $N$ bytes | Require an attached, mutable, resizable buffer and $0 \le N \le M$. On growth zero $[B, N)$ before publishing $B=N$. |
| Slice | Copy the selected interval. Keep the source attached. `sliceToImmutable` permits an immutable source. |
| Transfer to $N$ bytes | Allocate the destination and copy $\min(B,N)$ bytes. Leave any extension zero. Detach the source last. |
| Detach | Clear the bytes offset and current length, then set the detached flag. Keep the buffer object. |

Shrinkage changes the visible bound, not the allocation. Growth cannot reveal the truncated
suffix. `resize` throws `TypeError` for the wrong buffer state and `RangeError` for a size
outside the permitted interval.

Ordinary `transfer` preserves a resizable source's maximum and rejects a larger request with
`TypeError`. `transferToFixedLength` and `transferToImmutable` create fixed storage, the latter
without write permission. Transfer rejects detached and immutable sources. Allocation failure
before the copy leaves the source attached.

### Deriving the visible range

Let $O$ denote the byte offset, $W$ the width in bytes and $L$ the requested element count.
For `DataView` use $W=1$ and count bytes. An explicit length fixes the extent. Omitting it
on a resizable buffer selects **tracking**, which derives the extent from the current $B$.

Typed array construction requires $O$ divisible by $W$. Without an explicit length on a fixed
buffer, the remaining bytes must form whole elements. `DataView` needs no alignment. A detached
buffer causes `TypeError`. Misalignment or an initial range outside the buffer causes `RangeError`.

`span` computes a typed array's current range with wide arithmetic. `viewLength` performs the
corresponding byte calculation for `DataView`. Both distinguish an invalid view from a valid
empty one.

A detached buffer or $O>B$ invalidates either view. A fixed view also requires $O+LW\le B$.
For a valid view the element count is

$$
n=\begin{cases}
L & \text{fixed} \\
\lfloor(B-O)/W\rfloor & \text{tracking.}
\end{cases}
$$

Element $i$ occupies bytes $[O+iW,O+(i+1)W)$ for $0\le i < n$.

A tracking view ignores an incomplete final element. A fixed view loses its entire range if
the end no longer fits. Regrowth can restore the original range. Detachment cannot.

| Observation | Invalid view |
| --- | --- |
| Typed array `length`, `byteLength`, `byteOffset` | Return zero. |
| Typed array numeric read | Return `undefined`. |
| Method requiring `validate` | Throw `TypeError`. |
| `DataView.byteLength` or `byteOffset` | Throw `TypeError`. |
| Either view's `buffer` | Return the original buffer object. |

A resize changes the buffer once. Every view derives its own range from the new byte
count on the next access.

```mermaid
flowchart TD
    B[Buffer after resize] --> O{Offset still fits?}
    O -->|No| I[Out of bounds]
    O -->|Yes| T{Length mode}
    T -->|Tracking| N[Count remaining whole elements]
    T -->|Fixed| F{Entire range fits?}
    F -->|No| I
    F -->|Yes| L[Keep requested count]
```

### Element access

A **canonical numeric key** is a string that survives conversion to a number and back unchanged,
plus the special spelling `-0`. `numericKey` tests at most 32 ASCII units. Other strings and
symbols take the [ordinary property path](../009-objects/README.md).

A numeric key selects an element only for an integer in $[0, n)$ other than negative zero.
`setNumeric` converts the input before checking the current index. Invalid indices take no
write, even though conversion can throw. A valid index on immutable storage throws `TypeError`.

Descriptor definition instead requires a valid index up front. `defineTyped` rejects accessors
and explicit false settings for writable, enumerable or configurable. An element has no
independent property slot to hold a replacement descriptor.

| Width | Typed array kinds | Conversion |
| --- | --- | --- |
| 1 byte | `Int8`, `Uint8`, `Uint8Clamped` | Keep low bits for integers. Clamping maps NaN to zero, saturates to $[0, 255]$ and rounds ties to even. |
| 2 bytes | `Int16`, `Uint16`, `Float16` | Store integer bits or round to half precision. |
| 4 bytes | `Int32`, `Uint32`, `Float32` | Store integer bits or round to single precision. |
| 8 bytes | `Float64`, `BigInt64`, `BigUint64` | Store double precision or the low 64 bits of a BigInt. |

Only the two BigInt kinds use `ToBigInt`. The others use `ToNumber`. Number values use the
engine's canonical NaN, so a floating-point read followed by a numeric write need not preserve
a NaN payload. Typed elements use little-endian byte order, least significant byte first.

`DataView` chooses the kind per operation and defaults to big-endian. It uses an eight-byte
temporary to reverse byte order when necessary.

`viewBytes` checks detachment first, then rejects a field past the candidate length with
`RangeError`. Before it returns the field bytes, it checks the whole view. If the fixed extent
no longer fits, it throws `TypeError`.

### Copies and user code

With default constructors, `slice` copies elements and `subarray` shares the source buffer.
The native `subarray` path preserves tracking when the source tracks length and the end is
absent. A custom result constructor can run JavaScript, so `typedSpecies` validates its result
and checks the minimum length on a single length argument.

`set` checks the destination range before copying a typed source. Equal kinds take a forward
byte copy. Different kinds first load all source values into a temporary array because the
destination may overlap unread source elements. `storeList` converts each value in turn.
If conversion throws, earlier stores remain visible.

JavaScript handles callbacks and conversions that can run user code. A native operation must
not carry a borrowed span through such a call. `typedSet` gathers primitive inputs from an
array-like source before calling the native operation with the list.

`Uint8Array` also encodes and decodes hexadecimal and Base64 text. The in-place decoders
limit output to the current span and report input units read and bytes written. A syntax
error can follow writes to the prefix. It does not roll back those bytes.

## Laws and invariants

- **Ownership.** Views share bytes through the buffer, never through a persistent address into a host allocation.
- **Bounds.** Every successful field or element access lies wholly within the visible buffer and its view.
- **Zero extension.** Growth exposes zeros even when it reuses space that once held data.
- **Transfer.** Successful transfer invalidates every old view. No old view follows the bytes into the destination.
- **Progress.** Native copies have finite byte or element counts. Callback methods also require fuel, space and user code that returns or throws.

## Alternatives

| Design | Benefit | Cost |
| --- | --- | --- |
| Allocate only the current length | Small initial footprint for a large declared maximum. | Growth can allocate and copy the full prefix or fail after construction. |
| Reserve the maximum | Shrink changes one bound. Growth clears only the new interval. | The heap pays for $M$ bytes even when $B$ is small. |
| Move ownership on transfer | Compatible sizes can avoid a copy. | Changes of capacity or mutability need separate handling and a copy fallback. |

The current transfer can hold both allocations at once. The source and destination maxima
bound their combined payload by their sum. These are derived storage costs, not timing results.

## Verification

The [differential runner](../../../tools/jsdiff.zig) compares the [binary cases](../../../tests/js/typed.js)
with [recorded replies](../../../tests/js/typed.out). Migration checks a separate property across hosts.

| Claim | Evidence | Scope |
| --- | --- | --- |
| Range transitions | `typed-buffer`, `typed-resizable` | Compare fixed and tracking views across growth, shrinkage, regrowth and transfer. |
| Conversion and refusal | `typed-construct`, `typed-elements`, `typed-errors` | Cover all twelve constructors, negative zero keys, BigInt truncation, misalignment, detachment and immutable fill. |
| Byte interpretation | `typed-dataview`, `typed-base64` | Exercise both byte orders, alternate alphabets, partial input and malformed text. |
| User code | `typed-slow-paths`, `typed-species` | Exercise object conversions and result constructors. |
| Live bytes across hosts | [Migration workload](../../../tests/migration/main.zig) and [comparison](../../../tests/migration/check.mjs) | `roots` keeps one of two 65,536-element `Uint32Array` buffers live. The runner requires a snapshot below 384 KiB and checks both ends after restore in both directions. |

Migration checks selected elements, not every byte. The cases do not establish overlap safety
for every displacement of equal-kind `set` or tracking through every custom constructor.
No model proof of the byte operations follows from these comparisons.

```sh
# Replay buffer transitions and conversions, then exchange snapshots across hosts.
zig build jsdiff -Djscase=typed-resizable
zig build jsdiff -Djscase=typed-elements
zig build jsdiff -Djscase=typed-dataview
zig build migration
```

## References

- [Buffer and view operations](../../../src/typed.zig): `newBuffer`, `transferOf`, `viewOn`, `span`, `viewBytes`, `set`
- [Indexed descriptors](../../../src/object.zig) and [JavaScript methods](../../../src/builtins.js): `defineTyped`, `typedSpecies`, `typedSet`
- [Heap cells](../../../src/heap.zig), [reference tracing](../../../src/gc.zig) and [snapshot storage](../../../src/snapshot.zig)
- [Arrays and collections](../023-arrays-and-collections/README.md) for arrays of JavaScript values

### Research

[Fuel stops in strided byte loops](research/README.md)

[Specs](../../README.md)
