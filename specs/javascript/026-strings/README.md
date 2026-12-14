# JS-026. Strings

**A string is an immutable sequence of UTF-16 code units with one storage width per heap cell.**

## Motivation

JavaScript addresses strings by 16-bit units, including units that cannot stand alone in
Unicode text. Indexing must reach either half of a pair directly. Iteration must recognize
the same pair as one item. Neither operation may change the source.

Property names, program constants and computed text compete for heap space. A uniform
two-byte representation spends twice the payload space on text that fits in bytes.
Variable-length encoding would instead make the byte offset depend on all preceding text.

## Design

### Storage and identity

A **code unit** is an unsigned 16-bit value. A narrow string stores each unit as a single
Latin-1 byte, so every unit must fit in $[0,255]$. A wide string stores each as a `u16`.
The width belongs to the cell, not the value slot or the operation that reads it.

```text
value slot  | tag prefix:16 | string tag:16 | offset:32 |
                                                 |
                                                 v
cell at offset, in bytes
0                         16                         16 + n*w
| header                  | n consecutive units      | padding |
| len = n, flags & wide   | unit i at 16 + i*w       |         |
<--------------- size rounds up to 16 bytes ------------------->

w = 1 for narrow, 2 for wide
```

The header supplies the length, so a zero unit does not terminate the payload. `unit`
widens a narrow byte on read. Wide storage need not contain a unit above 255. A result
can inherit width from an input even if only a narrow prefix contributes to the result.

`strEql` accepts identical offsets immediately. Otherwise it checks lengths, then compares
contents, using bytes for two narrow strings. `strOrder` compares unsigned units from the
start and breaks a common-prefix tie by length. Neither operation normalizes text.

Symbols share the string cell layout for descriptions but carry a separate tag and flag.
After the offset check, `strEql` rejects a comparison involving a symbol cell. Equal
descriptions therefore cannot merge distinct property keys.

### Units, code points and host bytes

A **code point** is a number from zero through `0x10FFFF`. UTF-16 represents a point above
`0xFFFF` with a high surrogate followed by a low surrogate. A surrogate without its partner
is a valid JavaScript unit but cannot encode a Unicode scalar value by itself.

At position $i$, a high surrogate (`0xD800` through `0xDBFF`) and a following low surrogate
(`0xDC00` through `0xDFFF`) form a pair. Subtract the start of each range to obtain two
ten-bit offsets $h$ and $\ell$.

$$
\text{code point}=2^{16}+2^{10}h+\ell.
$$

A pair advances the scan to $i+2$. Otherwise the scan returns the unit itself and advances to $i+1$.

`Heap.utf16` scans for width before copying. `Heap.utf8` decodes twice, first to count units
and select width, then to fill them. Its lenient decoder consumes one byte on failure and
emits the replacement character U+FFFD. A narrow payload is not a UTF-8 byte stream.

`writeUtf8` copies ASCII runs directly, encodes higher Latin-1 bytes and combines valid
surrogate pairs in wide strings. It emits U+FFFD for each lone surrogate. The writer can
report failure. Even successful output cannot reconstruct an original lone surrogate.

`isWellFormed` checks for lone surrogates. `toWellFormed` returns the input if none occur.
Otherwise it copies the units into a wide cell and replaces each lone surrogate in place
in that copy. The unit count and every valid pair survive repair.

The unit index advances independently of the number of bytes that reach the host.

```mermaid
flowchart TD
    A[Read a UTF-16 unit] --> P{Surrogate pair?}
    P -->|Yes| C[Combine both units]
    P -->|No| S{Lone surrogate?}
    S -->|Yes| R[Use U+FFFD]
    S -->|No| U[Use the single unit]
    C --> W[Write UTF-8 bytes]
    R --> W
    U --> W
```

### Construction and access

`String.fromCharCode` takes the low 16 bits after unsigned 32-bit conversion.
`String.fromCodePoint` requires integral arguments in the code point range and raises
`RangeError` otherwise. It expands supplementary points to pairs. Both methods size the
result before filling it. The run loop retains argument conversions that execute JavaScript.

Most string methods reject null and undefined with `TypeError` and convert other receivers
to strings. `valueOf` instead requires a string or an object that boxes a string. For the
position methods below, conversion truncates toward zero and maps NaN to zero.

| Operation | In range | Outside the string |
| --- | --- | --- |
| Indexed character access via `stringAt` | One-unit string | `undefined` |
| `at` | One-unit string, after adding length to a negative index | `undefined` |
| `charAt` | One-unit string | Empty string |
| `charCodeAt` | Numeric unit | NaN |
| `codePointAt` | Combine a pair only if it starts here. Never look backward. | `undefined` |
| Native iterator | Return a string containing the next one or two units | End of iteration |

The iterator stores a unit index. It allocates the piece before advancing that index.
If allocation requests collection, retry therefore starts at the same unit, even at a pair.

`slice` resolves negative endpoints relative to the end and returns empty for reversed
bounds. `substring` clamps endpoints to the string and orders them. `substr` interprets its
second argument as a length. None adjusts a cut to preserve a surrogate pair.

The heap copies a selected half-open range $[\mathrm{from},\mathrm{to})$ into a new flat cell. For a wide
source, it tests just that range for a possible narrow copy. A small result does not keep
the rest of the source alive.

### Combining strings

Binary concatenation chooses wide storage if either input is wide. `copyUnits` copies
equal widths directly and widens bytes when necessary. Narrowing needs a separate check.
`String.prototype.concat` converts and appends arguments in order, so it can copy a growing
prefix more than once.

The threaded dispatch loop can reuse a concatenation from a table of 32 operand pairs.
Both offsets must match, not just their hash. The table lasts only until dispatch returns,
before collection can assign those offsets to different strings.

Array join can size the result across all parts. Its general native path saves each
converted part as a four-byte offset. No collection runs between those conversions and
the copy within a successful native call. The result includes one separator between
adjacent positions, even when a part contributes no units.

When all parts and the separator are narrow strings, `joinNarrow` counts bytes directly
and reads the array again to copy them. No user code runs between passes.

`stringBuffer` clears the header and padding but skips payload initialization. The caller
must write every byte before another allocation or a point where the engine can pause.

Padding fills exactly the missing units with repetitions and a possible prefix of the
filler. An empty filler leaves the source unchanged. `repeat` rejects negative or infinite
counts with `RangeError`. After that check, an empty source needs no count-sized loop.

Padding, repetition and native array join check growth against $2^{30} - 1$ units and raise
`RangeError` on excess. Binary string `+` reports `InternalError` at that boundary.
These checks do not reserve memory. A shorter string can still exhaust the host heap.

On `NeedGc`, the run loop collects and retries the instruction with its original fuel.
If allocation fails again on retry, it raises an out-of-memory `InternalError`. The realm
holds a fallback error if even the exception allocation fails.

### Search and split

For source length $n$ and pattern length $m$, a candidate start $i$ must satisfy
$i+m \le n$. `find` returns the first match at or beyond the supplied start. An empty
pattern matches there if the start is at most $n$. The general scan compares units.

For two narrow strings and a nonempty pattern, each byte index is a unit index. Where
the target supports vectors, `findBytes` tests a block of starts together. A **lane** is one
byte position in that block. Let $L$ be the target's vector length in bytes.

```text
candidate starts   p            ... p + L - 1
first byte         source[p]    ... source[p + L - 1]     == pattern[0]
last byte          source[p+m-1]... source[p + L + m - 2] == pattern[m-1]
candidate mask     first comparison AND last comparison
```

The mask has one bit per candidate. The scan checks surviving starts from lowest to highest
and compares the remaining bytes before accepting. Only complete blocks of legal starts
enter this path. A scalar loop handles the tail or the entire search without vectors.

For literal separators, `split` converts the limit to an unsigned 32-bit count, defaulting
to $2^{32} - 1$. A zero limit returns an empty array. An empty separator emits individual
units. Otherwise the next search starts after the whole separator, so matches cannot overlap.

`splitByte` requires narrow operands, a one-byte separator, vector support, $L \le n < \mathrm{max\_elements}$
and a limit above $n$. It counts separators to reserve one more slot than the count, then
cuts at each match. Consecutive and terminal separators therefore preserve empty fields.

The last narrow join records its result offset, source array offset and collection count.
The vector split can consult that array only for the same result before collection.
Because the array can change, reuse also requires a narrow string at the output
index whose bytes equal the entire field.

### Text operations and limits

ASCII case conversion first checks for high bytes and letters that need a change. It can
return the source unchanged. Otherwise it toggles bit `0x20` only for the selected letters.
The general path checks for widening and counts expansions before allocation.

The case tables cover selected Latin, Greek and Cyrillic ranges. Uppercase sharp S expansion
maps U+00DF to two ASCII `S` units. Unmapped units pass through. `localeCompare` uses
unit order, not language-specific collation. `normalize` calls `valueOf` and performs no
Unicode normalization or form validation.

## Laws and invariants

- **Width independence.** Length, equality and order depend on units, not storage width. A narrow byte contributes one unsigned unit even above ASCII.
- **Immutability.** Construction must fill the complete payload before publication. A published string cannot change when a source array or another string changes.
- **Pair boundaries.** Unit operations may split a pair. Native iteration consumes two units exactly when a pair starts at the cursor. Repair preserves all unit positions.
- **First match.** A filter can reject starts only on a mismatch. Each accepted start must match every unit, and no earlier legal start may match.
- **Progress.** Given finite inputs, terminating conversions and sufficient heap space, each iterator step consumes at least one unit or ends. Nonempty split advances by at least the separator length. Empty split uses a separate unit loop.

## Alternatives

| Representation | Benefit | Cost |
| --- | --- | --- |
| Uniform UTF-16 | One copy path and constant-time indexing | Always spends $2n$ payload bytes rather than $n$ for Latin-1. |
| Variable-length bytes with surrogate support | Compact ASCII and direct streaming of scalar runs | Unit lookup needs a scan or a separate index. A cut inside a pair needs special handling. |
| Tree of concatenated pieces | Constant-size nodes defer prefix copies | Lookup follows tree depth. Flattening for contiguous scans needs another buffer and can fail later. |
| Slice views | Constant-time range creation | A small live range can retain a large backing allocation through collection and snapshots. |

Flat storage makes indexing constant time and copying a range linear in its length.
Repeated one-unit appends can copy quadratically many units. Join needs linear work in
parts plus output length after conversion. The endpoint filter still permits $O(nm)$
comparisons when many starts survive. These are derived costs.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Units and iteration | [Built-ins](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `string-unicode` records 14 units, 13 iterator items and point 128512 at index 12. `string-methods` checks split, padding and reversed substring bounds. |
| Lone surrogate repair | [Object cases](../../../tests/js/objects.js) and [replies](../../../tests/js/objects.out) | `b1-3` checks a lone high surrogate between letters, a well-formed control and the repaired text. |
| Byte scans | [Built-ins](../../../tests/js/builtins.js) | `find-lanes` varies offsets and repeated patterns. `split-byte` includes adjacent separators and limits. `case-unchanged` compares mapped values, not allocation counts. |
| Retry and restore | [Simulation](../../../tests/sim/zembed.zig) | Compares completion bytes across schedules with collection and snapshot restore. It skips some memory failures. The [strings mutation](../../../tests/sim/zembed_strings.mutations.json) targets regular expression fuel, not text representation. |
| Workload cost | [Cell metrics](../../../bench/cells.zig) | `cpu-strings` combines 50,000 padded numbers, join, split, case conversion and search. It expects `1400:349999:349993`. The timing does not isolate vector search or reuse. |

The [differential runner](../../../tools/jsdiff.zig) checks recorded replies, not internal widths
or cache hits. These cases do not exhaust malformed UTF-8, surrogate combinations or target
vector widths. No Lean proof or bounded TLA+ check establishes the string algorithms.

```sh
# Compare recorded cells, vary schedules and measure the combined workload.
zig build jsdiff -Djscase=string-unicode
zig build jsdiff -Djscase=find-lanes
zig build jsdiff -Djscase=split-byte
zig build jsdiff -Djscase=b1-3
zig build sim
zig build cell-metrics
```

## References

- [String cells and host encodings](../../../src/heap.zig): `newString`, `stringBuffer`, `utf8`, `writeUtf8`
- [Methods and byte scans](../../../src/strings.zig), [iteration](../../../src/iter.zig) and [number conversion](../025-numbers/README.md)
- [Join and indexing](../../../src/vm.zig), [addition](../../../src/ops.zig) and [dispatch and retry](../../../src/run.zig)

### Research

[Equal bytes can encode distinct JavaScript string constants](research/README.md)

[Specs](../../README.md)
