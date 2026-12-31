# One ordinary loop iteration can reconstruct a live result

A loop constructs a fresh pair on every iteration. Only the last pair escapes, but a host
can pause after any iteration. Removing all allocations leaves the host with a sum and no
pair. Allocating at the end of the entire loop misses every earlier stop.

## Reserve the last iteration of each funded prefix

If an iteration reads only scalar state and overwrites the pair before anyone can inspect
the old one, earlier pairs need never exist. Run the scalar prefix, then let ordinary
bytecode construct the last pair. A one-iteration slice leaves nothing to optimize.

Three funded trips need the pair from index 2, not the last pair at index 4.

```text
Loop body: sum += i, then pair = [i, sum], then i++
Start: i = 0, sum = 0, bound = 5

Index             0          1          2       |   3       4
Running sum       0          1          3       |   outside slice
Ordinary pairs  [0, 0]     [1, 1]     [2, 3]    |
Shortcut        skip       skip       [2, 3]    |
                <--- scalar --->      bytecode  |
                                         |
                                         v
Frame at pause: i = 3, sum = 3, pair = [2, 3], bound = 5
```

This choice avoids a second object constructor in the snapshot writer. The interpreter
still pays for one allocation per eligible batch. It must abandon the shortcut when a
callback observes prior identity or a store publishes an intermediate object.

The condition concerns what a later step can read. Two objects with identical fields remain
distinct values, so comparing only arithmetic totals cannot establish that the shortcut applies.

## Evidence

[Trace.exit](../../018-cells/lean/Execution.lean#L121-L145) proves equality after any modeled
prefix and continuation when the step reads only registers. It assumes a fixed cost and
cannot establish that the [decoder](https://github.com/wevm/zembed/blob/v0.46.1/src/loop.zig) selected a pure step.

Run `zig build jsdiff -Djscase=register-literal-escape`. The [case](../../../../tests/js/basics.js#L40)
compares consecutive identities and examines the last pair. Run `zig build migration` for
the [aggregation](https://github.com/wevm/zembed/blob/v0.46.1/tests/migration/main.zig#L49-L71) with a getter at index 713
and a change of type at 897. These inputs force the assumptions to change within a run.

### Reusing one object is different from eliminating dead ones

Retain the previous object for a single comparison on each of 1,000 iterations. Count equal
successive references and read the final index. Node 26.13.1 and native Zembed `4bb5d02`
returned `0:999`. Mutating one reusable object would produce `999:999` with the same last field.

This is a rejection control for the shortcut. It does not measure how often the engine
can eliminate a literal. The [early loop build][loop] reduced CPU for 10,000 records from
4,382.30 to 2,222.80 µs per additional cell over 30 interleaved rounds. That build also
reused prepared code, so the difference cannot price a single allocation.

[loop]: https://github.com/wevm/zembed/commit/3a00777fc3663c44a676db3b4e1dc80e3f102385
