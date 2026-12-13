# 005. Register stack

**A call changes the meaning of register zero. The argument stays where it is.**

## Motivation

While `addOne` runs, `total` must keep the left operand of `+` alive. Copying the arguments
into a separate array for every call would add work proportional to the argument count.

In `total`, register zero holds 37. A moment later, inside `addOne`, register zero holds 4.
Both values still occupy the same stack. The interpreter simply counts from a different slot.

```js
// The addition starts in total, waits for addOne, then finishes in total.
function total(n) { return n + addOne(4) }
function addOne(x) { return x + 1 }

total(37) // 42
```

## Design

### The argument becomes the parameter

Each row follows one stack slot. The numbers are illustrative. Read across to track a value,
or follow `r0` to find the active frame's first register.

```text
        total(37)         addOne(4)         37 + 5
slot    base = 8    -->   base = 11   -->   base = 8
      +-------------+   +-------------+   +-------------+
   8  | 37     <-r0 |   | 37          |   | 37     <-r0 |
   9  | 37          |   | 37          |   | 37          |
  10  | addOne      |   | addOne      |   |  5   result |
  11  |  4      arg |   |  4     <-r0 |   |      unused |
      +-------------+   +-------------+   +-------------+
```

A **register** is a numbered position in an array of JavaScript values. A **frame** records
where a call starts counting, which instruction comes next and where the result belongs.
The host supplies the value stack and the frame array separately.

Before the call, `total` places 37 in slot 9 as the left operand of `+`. It puts the function
in slot 10 and the argument in slot 11. The interpreter sets the new frame's base to 11.
The argument already occupies the right place for `x`.

On return, 5 replaces the function in slot 10. Slots 9 and 10 now hold both operands of `+`.
The interpreter can finish the addition without reading `n` again.

### The compiler sets the window before execution

Each instruction has a **window** of fixed slots followed by temporary values. The compiler
computes its end from the number of fixed slots and the expression depth before the instruction.
The interpreter adds the frame base to that bound.

$$
\mathrm{end} = \mathrm{base} + \mathrm{slots} + \mathrm{depth}
$$

In the first column, 8 + 1 + 3 = 12. The end is exclusive, so slot 11 holds the last value.

## Invariants

The callee must preserve the caller's live operands and return its result to the designated slot.
In the example, slot 9 must still hold 37 when slot 10 receives 5.

Every path to an instruction must agree on the expression depth.
For `n + (flag ? left() : right())`, either branch leaves one result above `n`'s value.
Both results land in the same slot. No move is necessary at the join. If the paths disagree
on depth, the compiler rejects the program with `InvalidCode`.

The window tells the interpreter where to find operands. It cannot tell the collector which
locals the program will read again. The collector checks locals separately and keeps temporary
operands that a retry or a suspended caller might need.

## Alternatives

### The cost of one more slot

A separate map lets the interpreter look up the bound by bytecode offset. A wider bound never
moves a jump target or a source location. The price is a second read and a sharp size threshold.

| Maximum bound | Bytecode | Map | Wide table | Total |
| ---: | ---: | ---: | ---: | ---: |
| 254 | 100 B | 100 B | 0 B | **200 B** |
| 255 | 100 B | 100 B | 400 B | **600 B** |

The compact map reserves one byte per bytecode byte. At a reachable instruction, 255 signals
a four-byte lookup. Even one wide bound requires space for the entire wide table.
These totals exclude heap headers and alignment.

A sparse table would save space for functions with few wide entries. It would also need a way
to locate each entry. The dense table keeps the address calculation to a fixed stride.

## Verification

### A return across processes

The [migration test](../../tests/migration/main.zig) replaces the small call with
`37 + sum(...)`. Halfway through the sum, the local accumulator holds 12,502,500.
The host writes a snapshot and exits.

Another process finishes the sum at 50,005,000. That answer alone would miss a lost caller.
The first output field must read **50,005,037**. The extra 37 belongs to the frame that
started the addition in the other process.

The [host](../../tests/migration/check.mjs) checks two restores in each direction between native
and WASI. Each must match the uninterrupted report and remaining fuel.

<details>
<summary>Reproduce the checks</summary>

```sh
# Compare both hosts and both branches.
zig build migration

# Switch the return argument, then turn a method into a getter.
zig build jsdiff -Djscase=register-leaf-guards

# Check the Lean models, planted bugs and register lab.
zig build proofs -Dlean="$(command -v lean)"
```

The [guard case](../../tests/js/basics.js) must match [three answers](../../tests/js/basics.out):
`2656`, `2046` and `2046:409`. The last number counts getter calls. Reusing an old method
would skip those reads.

In [Execution.lean](../018-cells/lean/Execution.lean), `Window.keep` proves that nested iterator
closes preserve the live prefix in the model. `Window.decode` proves the address calculation
for both widths. Neither theorem proves the Zig implementation.

The [register lab](../../build.zig) compares 144 programs with a stack model. That count alone
does not establish coverage of the exact 254 and 255 bounds in the compiler.

</details>

## References

| Responsibility | Source |
| --- | --- |
| Frame layout and result slot | [vm.zig](../../src/vm.zig) · `Frame.base`, `Frame.ret_sp` |
| Control flow and map layout | [registers.zig](../../src/registers.zig) · `Graph.edge`, `lower`, `size` |
| Call entry and dispatch | [run.zig](../../src/run.zig) · `enter`, `registerEnd` |
| Local roots at collection | [liveness.zig](../../src/liveness.zig) · `prune` |

[Specs](../README.md) · [Next: Promises and the job queue](../011-promises/README.md)
