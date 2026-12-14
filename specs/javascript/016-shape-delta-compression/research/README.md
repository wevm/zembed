# Word differences between heap cells improve byte compression

Two objects can have identical layouts yet share few long byte sequences. Each points to
different addresses. An ordinary byte compressor sees the repeated fields interrupted by
changing offsets. A difference of consecutive offsets can repeat even when neither offset does.

## Predict a payload from the last matching header

Zembed groups cells by kind, flags and size. It subtracts the previous matching payload one
32-bit word at a time, with wraparound. No property names enter the prediction. Even a poor
prediction remains reversible when both sides select the same earlier cell.

The reader needs two histories. LZ77 refers to earlier *differences*. Addition refers to
earlier *reconstructed words*. Replacing a difference before the last LZ77 reference to it
would corrupt the rest of the stream. The reader expands the byte stream before adding back
the predicted payloads.

The transform preserves length. It can hurt on unrelated payloads, and a more elaborate
predictor would increase scratch space and decode time. Compare against plain LZ77 on the
same live heap before attributing a gain to the transform.

## Evidence

The predecessor engine's `c4c08d96` record (`DECISIONS.md`, lines 490–503) compared 20,000
small objects at a host wait. Plain LZ wrote 943,987 bytes. Adding the word transform reduced
the record to 453,240 bytes. The original raw snapshot occupied 4,286,421 bytes.

Those figures precede later format changes. The [register experiment][record] measured
296,357 bytes for a later whole checkpoint. It did not repeat the codec comparison.
Run `zig build cell-metrics` for the [current workload](../../../../bench/cell_snap.zig),
which includes the realm and execution state and checks `20001` after resume.

[Delta.roundtrip](../../018-cells/lean/Execution.lean) proves reconstruction in the word model
for arbitrary input lists, initial tables and hash functions. It excludes LZ77 and byte layout.
The [simulation mutation](../../../../tests/sim/zembed.mutations.json) reverses the sign during
expansion to test the actual reader.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L28-L36
