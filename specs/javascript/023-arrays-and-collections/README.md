# JS-023. Arrays and collections

**An array addresses properties by index, while maps and sets retain insertion order independently of how they locate keys.**

## Motivation

An array's length determines where an append lands, not how many properties exist. A callback
can delete a later element, install an inherited one or change the length. Direct access to
consecutive values must preserve the method's rules for those changes.

A map or set can lose entries while an iterator waits between calls. Moving the survivors
immediately would change the meaning of a saved position. Keeping all deleted entries forever
would exhaust a bounded heap even with few live keys.

## Design

### Two uses of a value buffer

An **array index** is a decimal string in $[0, 2^{32} - 2]$ without redundant leading zeros.
A **hole** is an internal marker, not the JavaScript value `undefined`. It means that a slot
supplies no property or that an entry no longer participates in iteration.

```text
object class     a: heap offset       b                 c                  d
array       -->  [value] ...          length            capacity           -
map or set  -->  [key, value] ...     used pairs        live pairs         index or 0
                 |<--- b --->|<--- unused capacity --->|

array index i      -> slot i or property table, then prototype on absence
collection key k   -> optional hash index -> pair i -> slots 2*i and 2*i+1
```

Each slot holds one eight-byte value. For a set the key carries the member and the value
slot holds `undefined`. Map and set capacity comes from the size of the allocation rather
than the live count.

### Array extent and presence

An ordinary element occupies its slot. An element with individual attributes or accessors
can occupy the [property table](../009-objects/README.md) instead. `defineElement` installs
the table entry, leaves a hole in the buffer and sets `indexed`. A read through a hole must
still consider that table and inherited properties.

`denseArray` requires the array class and clear `holey`, `indexed` and `length_readonly` bits.
These bits conservatively exclude arrays from direct access. They do not grant permission to
write. Mutating paths must also respect object locks.

| Operation | Effect on the buffer and length |
| --- | --- |
| Replace a slot | Keep the length. Filling the last slot from a hole can trigger a scan to clear `holey`. |
| Grow to length $n$ | Mark new slots within the buffer as holes. The length can exceed capacity. |
| Write at or beyond the end | Store the value in a slot or the property table. Advance the length to the index plus one. |
| Delete a configurable index | Remove its entry without shortening the array. |
| Shrink to $n$ | Discard the suffix down to $n$ or stop above a nonconfigurable element. |

`reserve` chooses the larger of the request and twice the old capacity, capped at $2^{28}$
elements. Larger buffer requests throw `RangeError`. The host heap can run out first.

For writes beyond the buffer, `setIndex` checks the index against twice the capacity and
the buffer limit. If the index reaches either bound or `sparseBuffer` reports low occupancy,
the engine stores one indexed property before extending the length. Otherwise it grows the buffer.

`length` is nonenumerable and nonconfigurable. Descriptor conversion rejects a nonintegral
length or one outside $[0, 2^{32} - 1]$ before the attribute checks. A read-only length forbids
extension as well as shrinkage.

`setArrayLength` computes the retained length before removing table entries. For a sealed
array it searches the buffer backwards. If that search finds no fixed slot, it considers
nonconfigurable table indices. It removes table indices above the retained prefix and sets
the length. A blocked shrink then throws `TypeError`.

The deleted suffix stays deleted. If the descriptor also requested a read-only length,
`defineLength` applies that restriction even on this failure.

### Callback execution

Methods that call JavaScript run as JavaScript in the realm, the execution environment that
owns the constructors and prototypes. This keeps each callback on the ordinary call stack.
`map` and `filter` read length once, validate the callback and choose a result constructor.

An array's **species** is the constructor selection through `constructor[Symbol.species]`.
The default creates an array. A nonconstructor selection other than the default throws
`TypeError`. `map` requests the original length. `filter` requests zero.

Each iteration tests current membership, including the prototype chain. `map` defines the
result at the same index. `filter` appends each accepted input value. Both create data
properties rather than assigning through inherited setters. By contrast, `toReversed` reads
every index and defines every output position.

`resumeLoop` recognizes the realm's own loop by code location and instruction layout. Its
numeric `map` and `filter` paths require a recognized pure callback, a dense input of unchanged
length and a distinct, writable array result. A matching method name alone proves nothing.

The loop checks capacity and fuel before committing each iteration. It deducts four polls
for `map` or six for `filter`, plus three for a result write. A poll is a fuel charge point.
On a miss the saved indices name the first unfinished work for ordinary dispatch.

### Ordered keys

`SameValueZero` compares objects by identity, equates NaNs and treats both signs of zero as
equal. `put` stores zero keys as positive zero. Updating a key replaces its value in place.
Inserting a new key appends a pair and increments both counts. Capacity starts at eight pairs
and doubles when full.

Deletion holes the key and clears the value. `clear` holes the entire used prefix. Neither
operation decreases the used count. Reinsertion therefore follows every surviving entry,
even when an iterator already passed the deleted key.

Below 16 used pairs, lookup scans the prefix. From 16 onwards it tries to allocate a hash
index with two `u32` slots per pair of capacity. Zero ends a probe. Other slots encode the
pair index plus one. Collisions advance one slot at a time, wrapping at the end.

Probing checks live keys and skips deleted pairs without breaking the search chain. Failure
to allocate the index falls back to a scan. Growth discards the index. Garbage collection
also discards it because moving object keys can change their hashes.

### Iterator positions and reclamation

An iterator holds its source and the next pair index $p$. It skips holes and commits its new
position after constructing the result. It can observe appends until it reports exhaustion.
Then it drops the source and stays exhausted.

The collector packs a map or set when at least 16 pairs are dead and dead pairs number at
least as many as live pairs. Before moving entries it adjusts every live built-in iterator on
that source. The new position counts live pairs in the old interval $[0, p)$.

The cursor counts positions, not keys. Removing a hole before the cursor shifts the
cursor and the next live pair by the same amount.

```text
before     | live | hole | live | hole | next live pair | ... |
                                       ^ old cursor
                         +-------------+
                         v new cursor
after      | live | live | next live pair | ... | free slots |
```

Packing preserves order, clears the vacated suffix and sets the used count to the live count.
It reuses capacity rather than shrinking the allocation. No native cursor survives across the
collection point outside an iterator record.

Weak maps and sets accept objects and symbols outside the global symbol registry. Other keys
throw `TypeError` on insertion. An **ephemeron** is a pair whose value becomes reachable only
through an independently reachable key or another reference to the value.

The collector retains the weak table's storage without tracing its pairs as ordinary values.
It marks values of live keys and follows their references until a pass adds no marks. Only
then does it drop dead keys and pack the survivors. Weak tables expose no entry iterator.

## Laws and invariants

- **Presence.** An own index has at most one representation. A stored `undefined` still counts as present.
- **Order.** Each live key has one pair. Replacement preserves its position and reinsertion appends.
- **Cursor preservation.** Packing preserves the sequence of unvisited live pairs, not the numerical cursor.
- **Weak closure.** Each productive weak pass marks another cell. A finite heap bounds the number of such passes.
- **Progress.** Array callback loops require fuel and terminating callbacks. A live map iterator need not finish if insertions continue without bound.

## Alternatives

| Layout | Benefit | Cost |
| --- | --- | --- |
| Sparse array dictionary | Space follows present keys rather than length. | Direct array access becomes a search and ordered traversal needs an index or sorting. |
| Linked insertion order plus hash buckets | Deletion can unlink in constant time after lookup. | Links cost space per entry and a cursor needs a successor even after deletion. |
| Contiguous pairs with optional index | Iteration scans contiguous storage. A failed index allocation leaves lookup available. | Dead pairs consume space until packing. Repair scans a prefix per affected iterator. |

For capacity $C$, pairs occupy $16C$ bytes and the optional index adds $8C$ bytes before
headers. A probe can inspect the entire index. These are layout and work bounds, not timings.

## Verification

The [differential runner](../../../tools/jsdiff.zig) compares cell output with recorded replies.
The simulation instead compares schedules of the same engine.

| Claim | Evidence | Scope |
| --- | --- | --- |
| Presence and partial shrink | [Builtin cases](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `array-holes`, `array-attributed-elements` and `array-length-shrink-fixed` cover absence, descriptors and the surviving prefix. |
| Callback boundaries | [Builtin cases](../../../tests/js/builtins.js) | `array-map-grows`, `array-forEach-shrinks` and `array-species` change extent or result construction. |
| Key and cursor stability | [Object cases](../../../tests/js/objects.js) and [replies](../../../tests/js/objects.out) | `map-churn` keeps a moving set of keys. `collection-iterate-across-compaction` retains iterators and generators through deletion and allocation pressure. |
| Weak reachability | [Object cases](../../../tests/js/objects.js) | `weak-ephemeron-chains` exercises both directions of key dependencies. |
| Fuel equivalence | [Simulation `loopFuel`](../../../tests/sim/zembed.zig) | Compares report and remaining fuel at slice settings 1, 0 and 503 on one mixed workload. |

These checks do not prove all mutation schedules or bound hash distribution. The shrink case
does not combine sealed buffer slots with higher nonconfigurable table indices.

```sh
# Replay array and collection transitions and compare fuel schedules.
zig build jsdiff -Djscase=array-length-shrink-fixed
zig build jsdiff -Djscase=collection-iterate-across-compaction
zig build jsdiff -Djscase=weak-ephemeron-chains
zig build sim
```

## References

- [Array storage](../../../src/vm.zig) and [descriptor transitions](../../../src/object.zig): `setIndex`, `setArrayLength`, `defineElement`, `defineLength`
- [Callback methods](../../../src/builtins.js) and [guarded execution](../../../src/array_loop.zig): `speciesArray`, `resumeLoop`
- [Collection index](../../../src/natives.zig), [iteration](../../../src/iter.zig) and [collector](../../../src/gc.zig): `probe`, `put`, `collectionNext`, `compact`, `ephemerons`
- [Binary data](../024-binary-data/README.md) for fixed-width elements

### Research

[Occupancy limits on dense storage for sparse JavaScript arrays](research/README.md)

[Specs](../../README.md)
