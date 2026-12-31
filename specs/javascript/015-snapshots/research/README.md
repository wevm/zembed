# Ordered hash updates in a batched LZ snapshot encoder

A snapshot encoder searches earlier input for matching bytes. After a long match, it can
insert eight positions into the search index at once. The difficulty lies in preserving
the links between positions in the same batch.

Two zero words in the same batch illustrate the problem. Both hash to the same bucket.
The second lookup must find the first position. Reading every bucket head in advance hides
that position and changes the search.

Each arrow points to the next older candidate for the same four zero bytes.

```text
Before insertion: head -> 39       New byte positions: 40 through 47

Insert in order                         Read all heads before writing
position    previous                    position    previous
   40    ->    39                          40    ->    39
   41    ->    40                          41    ->    39
   ..          ..                          ..          ..
   47    ->    46                          47    ->    39

Next search, starting at the final head:

  ordered   head -> 47 -> 46 -> 45 -> 44 -> 43 -> 42 -> 41 -> 40 -> 39
  stale     head -> 47 -------------------------------------------> 39
                          seven candidates out of reach
```

For a run of zeros, the encoder reads the old head once and links each subsequent position
to its immediate predecessor. For mixed input it updates the index in order. Both paths
preserve the scalar search order and use the same decoder.

Keep the same format unless a different one saves enough transfer time to justify migration
and a second reader. Measure writer CPU and total bytes separately.

## Evidence

The [LZ encoder](https://github.com/wevm/zembed/blob/v0.46.1/src/lz.zig) inserts eight positions in order within a bounded
ring. It falls back to scalar work at the ring boundary, at the input tail and in size builds.

In [16 alternating pairs][batch] against `8792526`, the [snapshot workload](https://github.com/wevm/zembed/blob/v0.46.1/bench/cell_snap.zig)
fell from 21.27 to 19.10 ms including object creation. Both writers produced 298,415 bytes.
Restoring in the other build returned `20001` in both directions.

The development log for that comparison reports restore times of 4.757 and 4.744 ms.
The reader still expands the same format. The writer result supplies no reason to expect
a comparable improvement in restore time.

A separate small `await` pilot went from 148.7 to 149.4 µs. The candidate won 11 of 24
alternating pairs. There may be few long runs to batch in a small record. The pilot did
not count eligible runs, so it cannot distinguish that explanation from fixed overhead.

The experiment abandoned byte comparison across independent processes because their clocks
differed. To test insertion order directly, compare scalar and batched encoders on one frozen
input. Equal decoded output alone would permit a different match sequence.

Equal lengths alone cannot establish compatibility. The exchange checks one workload in both
directions. It covers neither corrupt input nor the cost of
[publishing a machine head](../../../core/005-store/research/).

[batch]: https://github.com/wevm/zembed/commit/97352cfa0f3383d891446420aabf99a48f131564
