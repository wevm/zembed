# JS-028. JSON

**The JSON builtins convert between text and JavaScript values with iterative native walks and separate JavaScript walks for observable calls.**

## Motivation

Parsing discovers a container's size only at its closing delimiter. Serialization discovers
the output length and character width only as it visits the values. Neither direction should
require a native call frame per nesting level or a growing copy of every unfinished container.

The two directions differ in what they may repeat. Parsing the same text can reuse recognition
work but must produce fresh objects. Serialization can measure a data tree twice, but a getter
or transformation can change the next value. A native walk must not run such code speculatively.

## Design

### Text and tokens

`JSON.parse` converts its input to a string. The parser reads Latin-1 bytes or UTF-16 units
directly from the heap. A **token** describes one string, number, identifier, punctuation mark
or end of input. It carries a half-open span in code units and, for strings and numbers, a value.

The scanner skips only space, tab, carriage return and line feed. It recognizes whole
identifiers before the parser accepts `true`, `false` or `null`. After a value it reads the
next token before checking the enclosing delimiter. A malformed token therefore takes priority
over a missing separator.

- **Numbers.** The scanner rejects leading zeroes on multi-digit integers and requires digits after a decimal point or exponent sign. Up to 15 integer digits convert exactly to binary64. Applying the sign after conversion preserves negative zero. Longer tokens and exponents use decimal conversion.
- **Strings.** Unescaped Latin-1 input needs no width calculation. Escapes require a scan for length and width, then a second pass into the new string. Each Unicode escape contributes one UTF-16 unit. The scanner rejects unescaped control characters.
- **Diagnostics.** Invalid text raises `SyntaxError`. Diagnostic positions count UTF-8 bytes, not heap units. `place` starts stack lines and columns at one and counts a carriage return plus line feed as one break. `fail` separately advances an extra byte after a line break, so message columns can differ.

Outside size-optimized builds, `integerArray` first checks narrow inputs of at least
1,024 units for a flat integer array without whitespace. Each integer permits a minus sign
and at most 15 digits, with no redundant leading zeros.

A match counts the elements before allocation and fills the array on a second pass.
A miss leaves syntax errors to the general parser. This path precedes the tape lookup
and needs no pending slot for each element.

### Unfinished containers

A private heap array holds **pending** values, the members not yet inside a completed
container. `used` marks the end of that array's live prefix. `start` marks the first member
of the innermost container. A numeric marker just before `start` encodes the parent's state.

```text
pending values, increasing index ->
0                             start-1   start                        used
| enclosing markers, members  | marker  | members of open container | free ... |
                              ^ parent start and container kind

array members:    value ...
object members:   key value ... [key awaiting a value]
```

For parent start $p$, the marker equals $2p+a$, where $a$ is one for an array and zero
for an object. The low bit recovers the kind and the remaining bits recover the start.

1. **Open.** Push the marker, set `start` to the new `used` and select the kind from the opener. An immediate closer finishes an empty container.
2. **Extend.** For an object, consume a string key and colon before its value. Append each completed value. A comma requires another member.
3. **Close.** Build a container from $[\mathrm{start},\mathrm{used})$. Restore the parent from the marker and discard the marker and members. Deliver the new container as one value.
4. **Finish.** At depth zero, accept exactly one value followed by end of input. Other tokens after the root cause a syntax error.

The parser checks depth before the next value. At 3,205 open containers it raises `RangeError`
if another value is necessary. An empty innermost container can close on the opening step,
without another depth check. Wide containers can exhaust the heap before reaching this limit.

An array copies its members in order. An object reserves one property per input pair, inline
for up to eight pairs. It writes own data properties directly, so `__proto__` does not change
the prototype. A duplicate replaces the first slot's value without moving the slot.

A 64-bit mask can rule out a duplicate by the key's first unit. A possible collision requires
full string comparison. The parser also remembers eight recent keys. On narrow input a prefix
can predict a slot, but only a match of both quotes, the key and the colon skips tokenization.

### Repeated input

Outside the size-optimized build the engine can record a **tape**, an array of instructions
to rebuild a value after its children. A source needs at least 1,024 units. The parser skips
the cache on a collection retry or under injected allocation failures.

A scalar or string key pushes its immutable value. A container entry replaces the last
$n$ slots with one fresh container. For objects, $n$ counts both keys and values.

The entry uses the object tag with payload $1+2n+a$, where $a$ equals one for an array
and zero for an object. Children therefore precede their parent on the tape.

The tag describes a reduction, not an earlier object. The first eligible
source after collection can record immediately. A different source in the same collection
epoch must repeat first. Recording requires at least 16 free heap bytes per input unit and
requests two bytes per unit for the tape.

If entries exceed capacity, parsing continues without a tape. Only a complete parse publishes
the count. Replay requires equal source text, a nonzero count and the same collection epoch,
because the tape can contain offsets to strings. Replay ends with one value.

### Reviver and raw text

A **reviver** is a function that replaces or deletes values after parsing. With a callable
reviver the JavaScript builtin first invokes native parsing, then scans the valid source for
records of primitive spellings and child relationships. `jsonBind` associates the records
with values before the first callback.

`internalize` keeps explicit frames. Each frame reads a property from its **holder**, the
object that owns the traversal step. It captures array indexes or enumerable object keys on
entry. It visits children before calling the reviver with the holder as `this` and the key,
value and context as arguments.

Returning `undefined` deletes a child. Another result defines a data property. The root uses
an empty key on a temporary holder and returns the final callback result. A thrown callback
ends the walk. Earlier callback effects remain visible.

The context exposes `source` only for a primitive whose recorded value still matches under
`Object.is`. Replacing a container loses its descendants' records. A duplicate key loses its
record even though the last value survives. The tape alone cannot recover primitive spelling.

`JSON.rawJSON` preserves the spelling of one primitive. It rejects empty text, outer whitespace,
containers and invalid syntax with `SyntaxError`. A frozen object with no prototype holds the
text. `JSON.isRawJSON` tests an internal bit, not the property name. Serialization copies that
text without quoting it again.

### Output selection

A **replacer** either transforms each value or lists object keys. The wrapper reduces a list
to unique strings in first occurrence order, accepting numbers, strings and their boxes.
The **gap** is the indentation per level, at most ten spaces or the first ten string units.

```mermaid
flowchart TD
    A{Replacer} -->|Function| J[JavaScript from root]
    A -->|Key list| M[Measure length and width]
    A -->|None| D[Try direct output]
    D -->|Narrow text fits| N[Claim narrow string]
    D -->|Cannot fit directly| M
    D -->|Needs user code| J
    M -->|Needs user code| J
    M -->|Text measured| F[Allocate and fill string]
```

The direct walk writes after the heap's current allocation boundary, leaving 16 bytes for
the header. With `room` free bytes it permits $\mathrm{room} - 32$ bytes of text if $\mathrm{room}>32$.
It cannot allocate or collect there. Only success commits the bytes as a Latin-1 string.

The measured path counts units and whether any unit exceeds Latin-1. It allocates one output
string, then repeats the walk into it. This path can allocate intermediate values, including
key arrays and Date text. The built-in Date conversion writes ISO text for finite dates and
`null` for invalid dates.

An accessor flag, a proxy or a custom callable `toJSON` can require JavaScript. The native
intrinsic returns itself as a retry signal, distinct from an absent result. The wrapper
restarts from the root. The host-only `json.stringify` entry instead raises `TypeError` on
that signal.

### Container and member order

Each native level holds a container, key selection, next index and a bit for whether it wrote
any member. The walk borrows idle regular expression scratch if size and alignment permit.
Otherwise it uses a fixed local array. Neither walk can open more than 1,024 levels.

| Key selection | Traversal |
| --- | --- |
| `undefined` | Visit array indexes in order. A hole requires a prototype lookup on the measured path. |
| `null` | Read a plain data object's property table in place when no index keys require reordering. Skip hidden, private and symbol keys. |
| Key array | Read properties in the replacer list's order or the order of enumerated keys. |

The JavaScript walk collects fragments and joins them once. It calls `toJSON` with the key
before the replacer receives the result. It reads each next member when its turn arrives.
Both walks check identity against open ancestors, not all earlier objects. A cycle causes
`TypeError` and excessive depth causes `RangeError`.

| Value after transformations | Output |
| --- | --- |
| `undefined`, symbol or callable | Return `undefined` at the root, omit an object member, write `null` in an array. |
| Nonfinite number | Write `null`. |
| BigInt | Raise `TypeError` unless a transformation already replaced it. |
| String | Escape quotes, backslashes, controls and unpaired surrogates. Keep valid surrogate pairs together. |

### Cell boundary

`Cell.parseValue` accepts host bytes, not a JavaScript string. Outside wasm it first tries
a compact object of 6 to 256 bytes with up to eight unescaped ASCII keys and integers of at
most nine digits. `integerRecord` validates the spelling before allocating keys.

Other inputs take UTF-8 conversion and the full parser. The cell allows two attempts with
collection on allocation failure. It reports no value on a parse exception or exhausted
attempts. This boundary does not invoke a reviver.

## Laws and invariants

- **Reduction.** Each close consumes exactly its own pending region and marker. The enclosing prefix survives unchanged.
- **Freshness.** Two successful parses may share immutable strings but never mutable containers.
- **Source fidelity.** Only a surviving primitive record can supply the reviver's source text.
- **Commit.** Direct output cannot advance the heap boundary before success. Measured output must fill exactly the counted units without repeating user calls.
- **Path identity.** A completed sibling can occur again. Only an open ancestor closes a cycle.
- **Progress.** On finite input, parsing consumes tokens or reduces depth. Output advances a member or closes a level. Completion requires sufficient storage and terminating callbacks that generate finite traversal work.

## Alternatives

| Design | Time | Space and tradeoff |
| --- | --- | --- |
| Grow containers during parsing | Inserts can avoid the closing copy. Growth may copy earlier members. | Every open container can retain spare capacity. Pending storage instead scales with unfinished members and depth. |
| Cache a parsed object | A direct return saves traversal but exposes earlier mutations. Deep copying still visits the tree. | A tape retains immutable values and one descriptor per container, not the mutable result graph. |
| Grow an output buffer | One traversal can run callbacks without a restart. Geometric growth copies earlier prefixes. | Old and new buffers can coexist. Direct output needs no second buffer, but a failed attempt can precede two full walks. |

These are derived costs, not timings. A single object with many colliding key initials can
require quadratic comparisons. Cycle detection scans up to the current depth per container.
Repeated references can expand a small input graph into much larger output.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Recognition and replay | [JSON cases](../../../tests/js/json.js) and [recorded replies](../../../tests/js/json.out) via [jsdiff](../../../tools/jsdiff.zig) | `json-integer-array` checks negative zero and malformed tails. `json-parse-positions` covers multibyte text and line breaks. `json-parse-independence` mutates nested results across repeated parses. It does not count tape hits. |
| Source and callback order | [Reviver and replacer cases](../../../tests/js/json.js) | `reviver-32` repeats a key. `reviver-33` changes a later element. `json-stringify-replacer-calls` records the order of `toJSON` and the replacer. |
| Cycles and raw text | [JSON cases](../../../tests/js/json.js), [web cases](../../../tests/js/web.js) and [web replies](../../../tests/js/web.out) | `json-stringify-circular` contrasts sharing with cycles. `w1-35` through `w1-38` cover the wrapper and rejected spellings. |
| Conformance | [test262 runner](../../../tools/test262.zig) and [failure list](../../../tests/test262/zembed-failures.txt) | Active cases cover nonconfigurable properties during revival and conversion of boxed values and indentation. The list permits no failures. |
| Retry and suspension | [Cell simulation](../../../tests/sim/zembed.zig) | Odd seeds select corpus cases. Schedules vary collections, allocation failures, snapshots and fuel. No fixed seed here guarantees a particular JSON path. |
| Measurement | [`cpu-json`](../../../bench/cells.zig) | Times 20 round trips of 2,000 rows. The expected total is 40,000 rows, not a comparison of every field or separate parse and write timings. |

No Lean proof or bounded TLA+ model covers these walks. The differential cases check visible
results, not the internal allocation boundary or every transition between output paths.

```sh
# Compare recorded replies, run the active JSON tests and exercise shared cell workloads.
zig build jsdiff -Djscase=json-parse-independence
zig build jsdiff -Djscase=reviver-33
zig build jsdiff -Djscase=json-stringify-replacer-calls
zig build test262 -Dtest262=vendor/test262 -Dtest262-only=built-ins/JSON/
zig build sim
zig build cell-metrics
```

## References

- [Native parser and writer](../../../src/json.zig): `parse`, `closeContainer`, `replay`, `run`, `walk`
- [JavaScript builtins](../../../src/builtins.js): `jsonRecords`, `internalize`, `jsonCheck`, `serialize`
- [Heap layout](../../../src/heap.zig) and [number conversion](../../../src/number.zig)
- [Cell input](../../../src/cell/cell.zig): `parseValue` and [cell protocol](../018-cells/README.md)
- [Regular expression scratch](../027-regular-expressions/README.md)
- ECMA-262 §25.5, the JSON object. The test262 corpus revision is `7ab7fafa`.

### Research

[Repeated JSON parses need fresh nested objects](research/README.md)

[Specs](../../README.md)
