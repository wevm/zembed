# Ordered hash updates in a batched LZ snapshot encoder

A snapshot encoder searches earlier input for matching bytes. After a long match, it can
insert eight positions into the search index at once. The difficulty lies in preserving
the links between positions in the same batch.

Two zero words in the same batch illustrate the problem. Both hash to the same bucket.
The second lookup must find the first position. Reading every bucket head in advance hides
that position and changes the search.

For a run of zeros, the encoder reads the old head once and links each subsequent position
to its immediate predecessor. For mixed input it updates the index in order. Both paths
preserve the scalar search order and use the same decoder.

Keep the same format unless a different one saves enough transfer time to justify migration
and a second reader. Measure writer CPU and total bytes separately.

## Evidence

The [LZ encoder](../../../../src/lz.zig) inserts eight positions in order within a bounded
ring. It falls back to scalar work at the ring boundary, at the input tail and in size builds.

In [16 alternating pairs][batch] against `8792526`, the [snapshot workload](../../../../bench/cell_snap.zig)
fell from 21.27 to 19.10 ms including object creation. Both writers produced 298,415 bytes.
Restoring in the other build returned `20001` in both directions.

Equal lengths alone cannot establish compatibility. The exchange checks one workload in both
directions. It covers neither corrupt input nor the cost of
[publishing a machine head](../../../core/005-store/research/).

[batch]: https://github.com/wevm/zembed/commit/97352cfa0f3383d891446420aabf99a48f131564
