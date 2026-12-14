# Batch the work without changing the snapshot

**Speed up snapshot creation without making the reader depend on the writer's hardware.**
A host that writes many checkpoints can afford a faster, larger encoder. A small Wasm host
may prefer the scalar path. Both need to resume each other's output.

Batch the search for repeated bytes while preserving the order in which positions enter
the index. Repeated zero words often share a hash. Reading every old head before updating
any of them loses predecessors inside the batch and changes the search.

Keep the same format unless a different one saves enough transfer time to justify migration
and a second reader. Measure writer CPU and total bytes separately.

## Evidence

The [LZ encoder](../../../../src/lz.zig) inserts eight positions in order within a bounded
ring. It falls back to scalar work at the ring boundary, at the input tail and in size builds.

In [16 alternating pairs][batch] against `8792526`, the [snapshot workload](../../../../bench/cell_snap.zig)
fell from 21.27 to 19.10 ms including object creation. Both writers produced 298,415 bytes.
Restoring in the other build returned `20001` in both directions.

Length equality alone cannot establish compatibility. Exchange snapshots, compare the next
result and test corrupt input separately. This result concerns one workload and says nothing
about the cost of [publishing a machine head](../../../core/005-store/research/).

[batch]: https://github.com/wevm/zembed/commit/97352cfa0f3383d891446420aabf99a48f131564
