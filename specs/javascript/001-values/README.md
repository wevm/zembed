# JS-001. Values

**A value is one 64-bit word that carries a JavaScript number, a tagged constant or a reference into the current heap.**

## Motivation

The same stack slot can hold a number, a function or a string at different instructions.
The interpreter must copy that slot without consulting its producer. The collector must
distinguish a reference from a number without knowing which path reached the instruction.

A number already needs 64 bits. IEEE 754 assigns many bit patterns to NaN, the result
that denotes “not a number”. JavaScript arithmetic needs only one NaN representation.
Reserving part of the remaining space for other values avoids a second word per slot.

## Design

### Word layout

`Value` has a `u64` backing integer. **NaN boxing** means that a reserved group of NaN
patterns carries nonnumeric data. The high 16 bits select the interpretation before any
floating-point operation. Bit zero is the least significant bit.

```text
63                 48 47                32 31                              0
+--------------------+--------------------+--------------------------------+
|       0xFFF9       |       tag          |            payload             |
+--------------------+--------------------+--------------------------------+
| any other prefix   |        remaining bits of an IEEE 754 binary64       |
+--------------------+--------------------+--------------------------------+
```

The prefix fixes the sign bit, all eleven exponent bits and four high fraction bits.
The exponent is all ones and the fraction cannot be zero. Neither infinity nor any finite
number can collide with the prefix.

`Value.number` maps every NaN to `0x7FF8_0000_0000_0000` and copies every other bit pattern,
including both signs of zero. Floating-point loads from binary buffers also cross this
boundary. Constructing a number changes neither the buffer nor its underlying bytes.

`isNumber` tests only the prefix. For a number, `tag()` returns Zig `null`, not the
JavaScript null tag. `asNumber()` requires a number and `payload()` requires a tagged word.
Neither operation converts between JavaScript types.

### Tags and referents

Only a reference tag makes the payload a heap offset. A collector that followed every low
word as an offset could mistake part of a number for a live object.

```mermaid
flowchart TD
    V[Value slot] --> P{Prefix 0xFFF9?}
    P -->|No| N[Read all 64 bits as a Number]
    P -->|Yes| T{Tag kind}
    T -->|Immediate| I[Read the constant in place]
    T -->|Reference| O[Use payload as a heap offset]
    O --> C[Read the cell for that tag]
```

A **heap cell** is a block in the [heap](../002-heap/README.md). A reference payload
counts bytes from the arena origin to the cell header. The tag identifies the use of the
word. The header identifies the storage layout.

| Tag | Name | Payload |
| ---: | --- | --- |
| 0 | `undefined` | 0 |
| 1 | `null` | 0 |
| 2 | `boolean` | 0 for false, 1 for true |
| 3 | `hole` | 0, internal absence marker |
| 4 | `string` | Offset of a string cell |
| 5 | `object` | Offset of an object or an internal referent |
| 6 | `symbol` | Offset of a string cell with `symbol_flag` |
| 7 | `bigint` | Offset of a raw byte cell containing a sign and magnitude |

An all-zero word denotes positive zero, not `undefined`. A hole denotes a missing entry,
not a present entry whose value is `undefined`. A local read before initialization raises
`ReferenceError`. A missing array element allows lookup on the prototype chain.

A string stores UTF-16 code units in one or two bytes each. A symbol uses its cell for
identity and the text for its description. `no_description` distinguishes an absent
description from empty text.

A BigInt stores its magnitude in 32-bit digits, least significant first. The header's
`len` counts digit bytes and `pad` carries the sign. The highest digit must be nonzero
when present. Zero has no digits and no negative sign.

The compiler also uses the object tag for code cells and raw regular expression programs
in constant tables. The collector can relocate these offsets like ordinary object references.
Only the consumer's context establishes that an object operation can read an `Object` there.

### Observation

Copying a word preserves its value. Comparing words alone does not implement JavaScript
equality. The three noncoercing comparisons differ only on numbers.

| Operation | NaN against NaN | Positive against negative zero |
| --- | --- | --- |
| Strict equality (`===`) | Unequal | Equal |
| SameValue (`Object.is`) | Equal | Unequal |
| SameValueZero (collection keys) | Equal | Equal |

For strings the comparisons use the sequence of code units regardless of storage width.
BigInts compare by integer value. Objects and symbols compare by identity, not contents.
Different JavaScript types compare unequal. Loose equality applies separate conversion rules.

Boolean conversion returns false for both numeric zeros, NaN, zero BigInt, empty text,
`undefined`, `null` and false. Objects and symbols are truthy. `isNullish` recognizes only
`undefined` and `null`.

### Lifetime and validation

A **root** is a location the collector visits directly. An offset identifies a cell only
in its own heap and may change at [collection](../007-garbage-collection/README.md).
The collector rebuilds each live reference word with the same tag and its new offset.
An unregistered host copy receives no update.

The snapshot reader reads a word as a little-endian `u64`. The heap check rejects unknown
tags before calling `tag()`, which assumes a valid tag. It rejects zero reference payloads
and checks referenced locations, string storage and the BigInt byte layout.

This check does not enforce every constructor invariant. It does not canonicalize all
numeric NaNs, check every immediate payload or distinguish symbol flags on string cells.
An arbitrary 64-bit input is not a supported way to construct a value.

## Laws and invariants

- **Disjoint encodings.** Every result of `Value.number` lies outside the tagged prefix. Every tagged constructor sets it.
- **Reference domain.** Each reference names a nonzero cell start. An immediate never contributes a reference, regardless of its low bits.
- **Identity preservation.** Relocation changes neither a reference's tag nor which other live references denote the same cell.
- **Absence.** A hole must retain its context-specific meaning until the operation that consumes it. It is not a JavaScript result.
- **Bounded decoding.** Classification and copying take constant work for a valid word. Content equality may inspect all code units or digits.

## Alternatives

| Representation | Benefit | Cost |
| --- | --- | --- |
| Separate tag and payload | Preserves every floating-point bit pattern directly | A full 64-bit payload plus a tag exceeds eight bytes. Separate tag arrays add a second access stream. |
| Low-bit tags and boxed doubles | Small integers and aligned references fit in one word | Other numbers need storage, allocation and a load before arithmetic. |
| NaN boxing with offsets | One eight-byte slot and no number allocation | Numeric entry points must normalize NaNs. A 32-bit offset bounds the arena. |

The word saves space independently of how many slots contain numbers. It does not make
all operators constant-time or preserve NaN payloads through a numeric round trip.

## Verification

The [differential runner](../../../tools/jsdiff.zig) compares cell replies with recorded
results. These cases check observable distinctions, not the exact bit pattern in a slot.

| Claim | Case and evidence |
| --- | --- |
| Key equality and identity | [`map-many-keys`](../../../tests/js/builtins.js) retrieves all 200 object keys, both numeric zero signs as one key and NaN by NaN in the [recording](../../../tests/js/builtins.out). |
| Signed zero survives a numeric load | [`typed-methods`](../../../tests/js/typed.js) checks the first sorted zero with `Object.is` in the [recorded reply](../../../tests/js/typed.out). |
| Symbol identity | [`symbol-2`](../../../tests/js/iteration.js) distinguishes registry membership from a local symbol in the [recording](../../../tests/js/iteration.out). |
| Integer comparison | [`bigint-compare`](../../../tests/js/bigint.js) distinguishes strict and loose equality across numeric types in the [recording](../../../tests/js/bigint.out). |
| Malformed references | The [snapshot corpus](../../../src/snapshot_fuzz.zig) requires `BadSnapshot` for tag 255 and an object with payload zero. |

The [Lean register model](../018-cells/lean/Execution.lean) distinguishes integers, other
identities and holes. It does not model binary64 or prove the encoding. No bounded TLA+
model checks the word layout, and these cases do not enumerate NaN payloads.

```sh
# Compare the recorded replies and run the snapshot corpus.
zig build jsdiff -Djscase=map-many-keys
zig build jsdiff -Djscase=typed-methods
zig build jsdiff -Djscase=symbol-2
zig build jsdiff -Djscase=bigint-compare
zig build test
```

## References

- [Word constructors and string comparison](../../../src/heap.zig): `Tag`, `Value`, `Heap.strEql`
- [Comparisons and conversions](../../../src/vm.zig): `strictEquals`, `sameValue`, `sameValueZero`, `toBool`
- [Binary loads](../../../src/typed.zig), [integer digits](../../../src/bigint.zig) and [constant tables](../../../src/compiler.zig)
- [Local reads](../../../src/run.zig), [snapshot fields](../../../src/snapshot.zig) and [reference checks](../../../src/gc.zig)

### Research

[NaN payloads at the boundary between numbers and heap references](research/README.md)

[Specs](../../README.md)
