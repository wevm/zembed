# Frame-relative registers for resumable JavaScript

An interpreter pauses inside a call. The caller still needs a partially evaluated expression.
The callee may throw, invoke a getter or wait for a tool. Where can a different host find
the operands without replaying either function?

The compiler can answer most of that question before the program runs. Every path to an
instruction must agree on the number of pending operands. Assign each operand a slot by its
depth and each call a base in one array. Only the base changes between activations.

Both calls pass `x` in the same slot, but only the method call must
replace a receiver with the result.

```text
                     caller base = 4                 callee base = 8
                     |                               |
Shared slot          4       5       6       7       8
Caller register      r0      r1      r2      r3      r4
Callee register                                      r0
                 +-------+-------+-------+-------+-------+
Before f(x)      | local | local | prior |   f   |   x   |
After return     | local | local | prior | result|
                 +-------+-------+-------+-------+-------+
Before obj.f(x)  | local | local |  obj  |   f   |   x   |
After return     | local | local | result|
                 +-------+-------+-------+

Wrong: always return to slot 7 -> the method leaves obj in slot 6
```

## A register window preserves expression order

A stack interpreter discovers the next operands from a moving top. A conventional register
instruction can name both inputs and its destination directly. The latter can replace two
loads, an addition and a store with one dispatch, but each instruction needs room for names.

Zembed keeps the expression order and records a window beside the bytecode. With three fixed
slots and two pending values, both arms of a conditional put those values in registers 3 and 4.
Their contents can differ. Neither arm needs a move at the join.

This choice separates addressing from [instruction fusion](../../004-bytecode/research/).
It keeps branch offsets stable and permits a direct lookup at a saved instruction. It also
costs a second read stream. A window alone removes no dispatches.

## The argument position does not determine the result position

Register zero names different values in the two frames. In both calls the callee starts
at slot 8, but the ordinary call returns to slot 7 and the method returns to slot 6.

The caller records that destination before control changes. This matters during iterator
cleanup: another call can intervene while a return value still occupies a live slot.
The [call protocol](../../006-function-calls/research/) preserves the prefix below each destination.

## A window bounds storage, not reachability

Keeping every slot through the end of the frame retains dead objects. Keeping only operands
of the next instruction loses values that a catch handler, closure or retry can read later.

At collection, Zembed analyzes 32 locals at a time. A normal assignment can kill the old
value, but an exception before the assignment can still expose it. The collector keeps
captured boxes and the temporary window. If scratch space or the pass limit runs out, it
retains extra roots.

The [map](https://github.com/wevm/zembed/blob/v0.46.1/src/registers.zig#L71-L85) costs one byte per byte of code until the
maximum bound reaches 255. Then the entire function needs five bytes per byte of code.
A single deep expression can trigger that increase. A sparse map would trade another lookup
for less space when only a few instructions need wide bounds.

## Evidence

### Two distinct buffers exposed a dead root

The [migration program](https://github.com/wevm/zembed/blob/v0.46.1/tests/migration/main.zig#L141-L182) fills two 256 KiB
arrays with different sequences. It saves one scalar from the first and reads only the
second array after `await`. Equal buffers hid retention because [delta compression](../../016-shape-delta-compression/research/)
made the second copy cheap.

In the [cutover experiment][cut], the checkpoint fell from 538,585 to 275,356 bytes.
Both versions resumed to `2246822519:2654435761:2041643008:1`. The separate 20,000-object
workload barely changed: 296,472 to 296,357 bytes. The saving depends on what dies at the stop.

### The first candidate missed the local performance target

The [paired comparisons](evidence/cutover.md) explain why the first candidate lost despite
beating another engine. The final build reduced call time but increased several other times.
The comparison measures the whole change, including liveness and the snapshot reader.

### The proofs assume a valid register map

In [Execution.lean](../../018-cells/lean/Execution.lean), `Window.decode` proves the modeled
address calculation. `Window.keep` preserves slots below a supplied limit. `Roots.transfer`
relates incoming values to normal and exceptional exits for supplied masks. None establishes
that the compiler chose the correct edges, masks or limit.

Run `zig build proofs -Dlean="$(command -v lean)"` for the models and 144 subtraction programs.
Run `zig build migration` for cross-host restores. Inspect [lowering](https://github.com/wevm/zembed/blob/v0.46.1/src/registers.zig)
and [root selection](https://github.com/wevm/zembed/blob/v0.46.1/src/liveness.zig) for the bounds that the models assume.

[cut]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L5-L65
