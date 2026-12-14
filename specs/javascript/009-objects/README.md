# JS-009. Objects

**An object associates property keys with values or accessors and delegates missing keys to its prototype.**

## Motivation

JavaScript separates the object that holds a property from the object on which an operation
starts. A read can return data, call a getter or transfer control to a proxy. Reflection must
describe the same property without calling its getter.

Small objects should need little storage. Repeated reads should avoid searching the same
tables, even though deletion shifts entries and garbage collection moves objects. Neither a
table position nor a heap address alone identifies a property across those changes.

## Design

### Own storage

An **own property** belongs to the object itself. A public key names a string by content or a
symbol by identity. A **descriptor** records a property's kind, attributes and contents. A data
property holds a value. An accessor holds a getter and a setter, either of which may be absent.

The object stores heap offsets for its prototype (`proto`, zero for null) and table (`props`).
The class selects any rules outside the table. `count` counts entries in use and `cap` bounds
them. Each entry starts 16 bytes after the table base plus 16 bytes per preceding entry.

```text
table base               first entry                              next
props                    props + 16                               props + 32
|                        | key: u32 | flags: u32 | value: 8 bytes | ...
                                                 |
                               data value or reference to accessor object
                                                 | value: getter, a: setter offset or 0
```

Zero flags describe writable, enumerable, configurable data. Separate bits hide a property
from enumeration, forbid writes or forbid reconfiguration. Two more bits select an accessor
or a private name. Public lookup skips private entries.

Plain objects can place up to eight entries in the object cell itself. Here `props` points
32 bytes into the object. The first entry occupies otherwise unused fields at byte 48.
Object literals and the JSON parser can reserve this space from the key count.

On overflow, `setOwn` allocates a separate table with capacity $\max(4,2\,\mathrm{cap})$ and copies
the live prefix. It clears the overlapping object fields before the collector can interpret
them as references. Replacement keeps the slot. Deletion closes the gap without permuting survivors.

### Lookup and assignment

The **receiver** supplies `this` to an accessor. The **holder** supplies the descriptor.
`lookup` rejects null and undefined. Primitive strings answer length and index reads directly.
Other primitive lookups start at the corresponding prototype.

| State at the current object | Read transition |
| --- | --- |
| Proxy | Return control to the proxy protocol, which can call a user handler. |
| Class supplies the key outside the table | Return the special value. |
| Table contains public data | Return its value, including `undefined`. |
| Table contains a public accessor | Dispatch its getter with the receiver, or return `undefined` if absent. |
| No match | Follow `proto`. Return `undefined` at zero or after 10,000 visits. |

For ordinary public reads, only a miss moves the search. The receiver stays fixed
even when a prototype supplies the getter.

```mermaid
flowchart TD
    A[Start at receiver] --> B{Own key?}
    B -->|Yes| K{Descriptor}
    K -->|Data| V[Read value]
    K -->|Accessor| G[Call getter on receiver or return undefined]
    B -->|No| P{Next prototype?}
    P -->|Within limit| B
    P -->|None or limit reached| U[Return undefined]
```

An own descriptor query stops at the object. `own` combines table entries with array and typed
elements, boxed string units and function metadata. A constructor can materialize its prototype
on demand. `Object.keys` lists enumerable own string keys, indices first in ascending order,
then other names in insertion order.

Assignment need not change the holder. An inherited setter runs on the receiver. Inherited
writable data normally permits an own write on the receiver, subject to its own descriptor
and extensibility. A missing setter or read-only data refuses the write. Strict assignment
throws `TypeError` on refusal.

### Definition and integrity

Definition operates on the target itself. The descriptor input distinguishes an omitted field
from an explicit `undefined`. Field reads include inherited properties. If a getter or proxy
can intervene, `definePlain` converts the descriptor in JavaScript before native application.

| Input | Ordinary definition |
| --- | --- |
| Both accessor and data fields, or a noncallable accessor other than `undefined` | Throw `TypeError`. |
| Absent key | Require extensibility. Missing attributes default to false and missing contents to `undefined`. |
| Same kind or attributes alone | Retain omitted fields. |
| Change of kind | Require configurability. Reset kind-specific fields before applying the new ones. |

A nonconfigurable property cannot change enumerability or regain configurability. Its accessor
functions cannot change. Its writable data can become read-only. Once read-only, it accepts
only the same value under `SameValue`, which equates NaNs but distinguishes signed zeros.

`preventExtensions` closes the object to new keys. `seal` also prevents reconfiguration.
`freeze` additionally makes data read-only, without removing setters or freezing referenced
objects. These rules describe ordinary objects. Array length and typed elements have separate
definition rules.

`setProtoOf` accepts an unchanged link first. It rejects a different link on a closed object
or `Object.prototype`. It throws `TypeError` if the proposed chain reaches the target within
10,000 visits. At the bound it installs the link without checking the remaining tail.

### Guarded reads

`findOwn` selects one of 256 candidate indices by key offset and count. A hit requires a live
index, a public entry and an equal key. A miss normally scans the table. For plain tables of
at least 64 entries, a consecutive numeric suffix starting at zero permits direct indexing.

The suffix record tracks the owner and collection epoch, the number of collections so far.
Deletion invalidates the owner's record. A separate 256-entry cache records a holder and slot
at a bytecode instruction, not the value of the property.

`siteValue` requires the same instruction, epoch and start through its caller. It checks the
current slot, key and data kind. An inherited hit requires an empty start table and either a
direct link or one empty, plain intermediate object. A failed guard sends execution back to lookup.

## Laws and invariants

- **Unique public key.** The live table holds at most one public entry per key. $\mathrm{count} \le \mathrm{cap}$.
- **Shadowing.** The first matching descriptor decides the operation. Absence of a getter does not restart lookup on the prototype.
- **Cache transparency.** A hit must return the current data value that the uncached walk would select.
- **Integrity.** Closing, sealing and freezing never relax an existing restriction on ordinary data.
- **Progress.** The native read walk bounds both table scans and prototype visits. Completion through user code requires that code to return or throw and the host to supply fuel.

## Alternatives

| Layout | Benefit | Cost |
| --- | --- | --- |
| Shared key layouts with per-object value vectors | Objects with identical fields share key and flag storage. | Deletion and attribute changes need layout transitions or a fallback table. |
| Per-object hash index | Expected constant probe count under well-distributed hashes. | Extra slots and an order record or ordered entry vector even for small objects. |
| Ordered table with checked hints | One 16-byte entry per reserved slot and no per-object index allocation. | A miss can inspect every entry and deletion can move the full suffix. |

These costs follow from the layouts. They exclude key comparisons and do not measure cache hit rates.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Guarded lookup | [Lean `Lookup.hit`](../018-cells/lean/Execution.lean) | Proves the model's walk returns the holder's data through any list of empty ordinary links. Assumes complete key lists and the current holder answer. |
| Integrity and prototype refusal | [Property cases](../../../tests/js/properties.js) and [replies](../../../tests/js/properties.out) | `props-1` through `props-7` cover locks and descriptor defaults. `props-13` attempts a cycle. |
| Descriptor conversion | [Builtin cases](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `descriptor-proto-getter` reads inherited getters for value and enumerability. |
| Method replacement | [Guard cases](../../../tests/js/basics.js) and [replies](../../../tests/js/basics.out) | `register-leaf-guards` replaces an inherited method with a getter. |
| Prototype isolation | [Cell simulation](../../../tests/sim/zembed.zig) | `recycledCalls` checks that prototype writes do not leak across runs. |

The [differential runner](../../../tools/jsdiff.zig) compares completion lines with recorded replies.
The proof does not establish the Zig guards, heap relocation or cycle detection beyond the walk bound.

```sh
# Check the model, replay descriptor and lookup cases, and exercise cell reuse.
zig build proofs -Dlean="$(command -v lean)"
zig build jsdiff -Djscase=props-13
zig build jsdiff -Djscase=descriptor-proto-getter
zig build jsdiff -Djscase=register-leaf-guards
zig build sim
```

## References

- [Heap layout](../../../src/heap.zig) and [property tables](../../../src/vm.zig): `Prop`, `findOwn`, `setOwn`, `lookup`
- [Descriptor operations](../../../src/object.zig) and [receiver operations](../../../src/builtins.js): `ordinary`, `validate`, `setWith`
- [Guarded reads](../../../src/run.zig) and [key enumeration](../../../src/iter.zig): `inherited`, `siteValue`, `ownKeys`
- [Arrays and collections](../023-arrays-and-collections/README.md) and [binary data](../024-binary-data/README.md)

### Research

[Constant-space lookup for consecutive numeric properties](research/README.md)

[Specs](../../README.md)
