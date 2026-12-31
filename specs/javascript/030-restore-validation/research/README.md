# A valid checksum cannot identify an instruction boundary

A saved program counter can fall inside a function yet point into an operand. A heap root
can lie inside the arena yet point into an object's payload. Both offsets can pass a range
check, and a writer can compute a correct checksum for either record.

In this example `push_const` occupies three bytes. A saved position of 1 lands inside its
constant index. Position 3 reaches the next instruction but still needs a value to return.

```text
Byte offset       0             1          2           3
             +------------+----------+----------+-----------+
Program      | push_const | low byte | high byte|    ret    |
             +------------+----------+----------+-----------+
                  ^             ^                      ^
Instruction       yes           no                     yes
start?                          |                       |
                                v                       v
                           reject offset        check saved frame
                                                  /           \
                                          no operand       one value
                                              |                |
                                            reject       can return it
```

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

The [fuzz target](https://github.com/wevm/zembed/blob/v0.46.1/src/snapshot_fuzz.zig) edits a snapshot of a paused call and
recomputes its checksum. This lets edits reach the [heap](https://github.com/wevm/zembed/blob/v0.46.1/src/gc.zig) and
[continuation](https://github.com/wevm/zembed/blob/v0.46.1/src/restore.zig) checks. On acceptance it checks the heap before
and after collection. It never executes the edited program.

Run `zig build test` for the corpus and `zig build fuzz-snapshot --fuzz=10K` for a search.
An [earlier run][record] exercised 10,387 additional inputs without a failure. That count
does not measure coverage of possible continuations. `zig build migration` checks the other
direction: a reader that rejected every record would fail on valid transfers.

### A cheap acceptance test can defer failure until collection

The predecessor reader accepted a Set whose live count exceeded its entry count. Marking
later asserted. Another edit pointed a realm root into an object's payload. Treating a mark
for a traced byte as evidence of an allocation start let the root through.

Both failures explain why checking only the return status of the parser misses defects.
The historical corpus kept the edits and tested collection after acceptance (`c4c08d96`,
`DECISIONS.md`, lines 137–152). More permissive limits would not repair either invariant.

Checking each allocation twice has a cost. The [register pilots](../../005-register-stack/research/evidence/cutover.md)
combined reconstruction with layout checks. They also exposed the opposite failure: treating
spare capacity as an invalid length rejected an ordinary continuation.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L219
