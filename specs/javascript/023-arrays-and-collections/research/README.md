# Index distance alone cannot bound array growth

**Choose storage by occupancy as well as index distance.** Dense arrays make sequential
access cheap. A sparse array can have the same logical length with only a few values.
Reserving a slot for every hole can exhaust the cell before the next instruction.

Consider a write at each power of two. Each reaches the next capacity boundary without a
large jump relative to the current buffer. The element count grows slowly while capacity
doubles. A distance check alone misses this pattern.

Store an indexed property instead when a buffer would hold mostly holes. This adds lookup
work. Publish the length only after the property fits, since allocation can force a retry.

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
