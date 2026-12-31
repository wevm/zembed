# Occupancy limits on dense storage for sparse JavaScript arrays

Write one value at each index `1, 2, 4, 8, 16, …`. With a buffer that doubles on demand,
each new index can fall just beyond the last slot. A single additional write can double
the capacity even when most slots remain empty.

A distance check catches a single large jump but misses this sequence. The engine also
checks how many existing slots hold values. Sequential fills can retain dense storage while
sparse writes use individual indexed properties.

Both writes pass the distance check but only one buffer grows.

```text
Write a[32] = 7 to an array of length 32 with 32 slots.
Distance: 32 < 2 * 32      Minimum occupancy: 32 / 4 = 8 values

Old slots (# = value, . = hole)        Count      Where does 7 go?
0        8        16       24
.##.#... #....... #....... ........    5 < 8  --> property "32"
                                                  keep 32 slots
######## ........ ........ ........    8 = 8  --> slot 32
                                                  grow to 64 slots

Both successful writes set length to 33, regardless of capacity.
```

Individual properties cost more to look up. They also require care on retry: a failed
allocation must leave the old length intact until the new property fits.

## Evidence

[setIndex and sparseBuffer](https://github.com/wevm/zembed/blob/v0.46.1/src/vm.zig#L1341-L1384) check occupancy before growth.
When fewer than a quarter of the old slots hold values, the write can use an indexed
property. A distant index also takes this route.

On an empty array, write `7` at index `4294967294` and `8` at key `4294967295`.
Only the first key is an array index. Record the length, set it to zero, then test for
the first key and read the second.

Node 26.13.1 and native Zembed `4bb5d02` both returned `4294967295:false:8`.
The shrink removed only the indexed property. This checks the index boundary, not the
memory cost of the gap.

Use [the array index definition][index] and the [pinned conformance run](../../000-overview/research/evidence/conformance.md)
as controls. The [sparse storage change][change] contributed to that run alongside other
language fixes. Its pass count cannot establish an optimal occupancy threshold. Compare with
dense sequential fills and alternating sparse writes before changing the threshold.

### An index must not decide iteration order

The Zjs predecessor took 57 s for 100,000 `Map.set` calls with linear lookup and 0.09 s
with a separate hash index. The record gives no repeat count. Storing entries directly in
bucket order would also require a way to recover insertion order after a resize.

An ordered array plus an index still failed under churn. Eight live keys exhausted the
heap after three million insertions and deletions. Compaction removed holes but had to
advance each iterator past the same surviving prefix. A bare number on the operand stack
could not identify which collection owned that position.

For weak keys, a single scan failed on a backward dependency chain. Each live key could
reveal a value that made an earlier key reachable. The [paired chains](../../../../tests/js/objects.js)
exercise both directions (`c4c08d96`, `DECISIONS.md`, lines 562–577 and 1139–1150).

### A native merge still needs JavaScript comparisons

The [merge driver](../../../../src/builtins.js#L224-L240) stops native work at each comparison.
The comparator can run arbitrary JavaScript. A native sort that called it directly would
need to preserve its own stack across suspension. Taking the right item on ties failed
[array-sort-stable](../../../../tests/js/builtins.js).

Two temporary halves also kept a third copy alive through the original array. Merging back
into that array reduced the peak from 29.7 to 28.9 MB for 100,000 objects, exactly the
expected scale of one eight-byte slot per item. The study found no timing gain from that
space saving (`c4c08d96`, `DECISIONS.md`, lines 271–292).

[index]: https://tc39.es/ecma262/#array-index
[change]: https://github.com/wevm/zembed/commit/f9bc40165bd5e3577586ff63f18b8390bc8d7092
