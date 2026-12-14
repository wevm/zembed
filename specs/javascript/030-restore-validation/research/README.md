# A valid checksum cannot identify an instruction boundary

A saved program counter can fall inside a function yet point into an operand. A heap root
can lie inside the arena yet point into an object's payload. Both offsets can pass a range
check, and a writer can compute a correct checksum for either record.

## Establish boundaries before following references

First walk allocations by size. Once their starts are known, references can point backward,
forward or around a cycle without requiring recursive traversal. The same distinction applies
to programs: decode instruction widths before checking destinations.

Membership alone still leaves a question. A valid instruction may expect a different number
of operands from the suspended frame. Restore also needs the register window, the caller's
destination and the capacity of the receiving host. A smaller host can reject a valid record.

These checks establish structural conditions. They cannot authenticate the writer or decide
whether the host already resumed a later checkpoint.

## Evidence

The [fuzz target](../../../../src/snapshot_fuzz.zig) edits a snapshot of a paused call and
recomputes its checksum. This lets edits reach the [heap](../../../../src/gc.zig) and
[continuation](../../../../src/restore.zig) checks. On acceptance it checks the heap before
and after collection. It never executes the edited program.

Run `zig build test` for the corpus and `zig build fuzz-snapshot --fuzz=10K` for a search.
An [earlier run][record] exercised 10,387 additional inputs without a failure. That count
does not measure coverage of possible continuations. `zig build migration` checks the other
direction: a reader that rejected every record would fail on valid transfers.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L219
