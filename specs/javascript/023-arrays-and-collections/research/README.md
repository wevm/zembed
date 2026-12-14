# Occupancy limits on dense storage for sparse JavaScript arrays

Write one value at each index `1, 2, 4, 8, 16, …`. With a buffer that doubles on demand,
each new index can fall just beyond the last slot. A single additional write can double
the capacity even when most slots remain empty.

A distance check catches a single large jump but misses this sequence. The engine also
checks how many existing slots hold values. Sequential fills can retain dense storage while
sparse writes use individual indexed properties.

Individual properties cost more to look up. They also require care on retry: a failed
allocation must leave the old length intact until the new property fits.

## Evidence

[setIndex and sparseBuffer](../../../../src/vm.zig#L1341-L1384) check occupancy before growth.
When fewer than a quarter of the old slots hold values, the write can use an indexed
property. A distant index also takes this route.

Write index `4294967294` on an empty array. Its length must become `4294967295` without
allocating a slot for each missing value. Writing key `4294967295` must leave the length
unchanged. Shrinking the array can remove the first property but must retain the second.

Use [the array index definition][index] and the [pinned conformance run](../../000-overview/research/evidence/conformance.md)
as controls. The [sparse storage change][change] contributed to that run alongside other
language fixes. Its pass count cannot establish an optimal occupancy threshold. Compare with
dense sequential fills and alternating sparse writes before changing the threshold.

[index]: https://tc39.es/ecma262/#array-index
[change]: https://github.com/wevm/zembed/commit/f9bc40165bd5e3577586ff63f18b8390bc8d7092
