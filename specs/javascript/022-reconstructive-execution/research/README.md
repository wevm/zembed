# One ordinary loop iteration can reconstruct a live result

A loop constructs a fresh pair on every iteration. Only the last pair escapes, but a host
can pause after any iteration. Removing all allocations leaves the host with a sum and no
pair. Allocating at the end of the entire loop misses every earlier stop.

## Reserve the last iteration of each funded prefix

If an iteration reads only scalar state and overwrites the pair before anyone can inspect
the old one, earlier pairs need never exist. Run the scalar prefix, then let ordinary
bytecode construct the last pair. A one-iteration slice leaves nothing to optimize.

This choice avoids a second object constructor in the snapshot writer. The interpreter
still pays for one allocation per eligible batch. It must abandon the shortcut when a
callback observes prior identity or a store publishes an intermediate object.

The condition concerns what a later step can read. Two objects with identical fields remain
distinct values, so comparing only arithmetic totals cannot establish that the shortcut applies.

## Evidence

[Trace.exit](../../018-cells/lean/Execution.lean#L121-L145) proves equality after any modeled
prefix and continuation when the step reads only registers. It assumes a fixed cost and
cannot establish that the [decoder](../../../../src/loop.zig) selected a pure step.

Run `zig build jsdiff -Djscase=register-literal-escape`. The [case](../../../../tests/js/basics.js#L40)
compares consecutive identities and examines the last pair. Run `zig build migration` for
the [aggregation](../../../../tests/migration/main.zig#L49-L71) with a getter at index 713
and a change of type at 897. These inputs force the assumptions to change within a run.
