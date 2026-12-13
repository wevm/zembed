# 005. The register stack

Status: Shipped.

Two functions can use register zero at the same time. A register number names a slot relative
to the current call. The stack supplies the storage. Neither function needs a CPU register
of its own.

## Example: the caller still needs 37

```js
// The caller needs the left operand after addOne returns.
function addOne(x) { return x + 1 }
function total(n) { return n + addOne(4) }
total(37) // 42
```

The host supplies two arrays. The **value stack** holds arguments, locals and temporary results.
The **frame array** tracks each active call. A [frame](../../src/vm.zig) records the next
instruction, the base of the call's registers and the destination for its result.

Consider an ordinary call with the illustrative stack indices below. The temporary at slot 9
holds the value of `n` from before the call. The caller needs that value even if the callee
changes a binding.

| Stack slot | Before the call | Inside `addOne` | After the return |
| ---: | --- | --- | --- |
| 8 | `total` register 0: `n = 37` | 37 | 37 |
| 9 | Left operand: 37 | 37 | 37 |
| 10 | Function: `addOne` | Return destination | Result: 5 |
| 11 | Argument: 4 | `addOne` register 0: `x = 4` | Outside the live window |

[Call entry](../../src/run.zig) sets `base` to the first argument index, 11 here.
The callee can read `x` in place. On return the VM writes 5 to `ret_sp`, slot 10,
and restores the caller's base of 8. The addition now reads 37 and 5.

This layout avoids a separate register array per call. The host still has to budget for
both values and frames. If either buffer lacks room, `enter` raises a stack overflow error.

## REG-1. Every path to an instruction agrees on its window

The **window** covers the frame's fixed slots and the expression temporaries that precede
the instruction. Its end is exclusive. With base 8, one fixed slot and three temporaries,
the end is 12. The last value occupies slot 11.

The [compiler](../../src/compiler.zig) keeps the compact [bytecode](../../src/bytecode.zig).
It records a window bound beside each reachable instruction. [Graph.solve](../../src/registers.zig)
follows branches and applies each instruction's effect on expression depth.

For `flag ? left() : right()`, either arm leaves one result. Both paths put it in the same
temporary slot without a move at the join. If two paths disagree on depth, `Graph.edge`
rejects the program with `InvalidCode`.

At runtime, `registerEnd` adds the frame base to the bound for the current bytecode offset.
The bound describes a position, not a bitmap of values the program will read again.
[Local liveness](../../src/liveness.zig) can drop dead locals during collection. It keeps
temporaries because a retry or a suspended caller can still need them.

## REG-2. A wider window costs space without moving jumps

The [window map](../../src/registers.zig) follows the bytecode in the same heap allocation.
The VM indexes both by bytecode offset. Widening an operand inside the instruction stream
would require new branch offsets and source locations. The separate map keeps those positions
stable at the cost of an extra lookup.

`size` reserves one map byte per bytecode byte. If fixed slots plus maximum depth reach 255,
the function also needs a four-byte entry per bytecode byte. At a reachable instruction,
255 in the first map directs `window` to the wide entry.

| Maximum bound | Bytecode | Compact map | Wide table | Total before headers and alignment |
| ---: | ---: | ---: | ---: | ---: |
| 254 | 100 bytes | 100 bytes | 0 bytes | 200 bytes |
| 255 | 100 bytes | 100 bytes | 400 bytes | 600 bytes |

These figures follow from the layout. They do not measure process memory or execution time.
A sparse table could save space when few instructions need wide entries. It would also need
a way to locate each entry. Compare lookup time and map bytes on wide functions before a switch.

## The checks cover different failure modes

Run these commands from the repository root with Zig 0.17.1. Migration also needs Node 24.
The [build](../../build.zig) takes the Lean executable separately.

```sh
# Change a call target, then turn a method into a getter.
zig build jsdiff -Djscase=register-leaf-guards

# Move an active call between native and WASI processes in both directions.
zig build migration

# Check the Lean models, mutations and executable comparisons.
zig build proofs -Dlean="$(command -v lean)"
```

**Call behavior.** The [guard case](../../tests/js/basics.js) switches which argument a
function returns. The [recorded answers](../../tests/js/basics.out) are `2656`, `2046` and
`2046:409`. The final 409 counts getter calls. Reusing the old method would skip those reads.

**Caller state.** The [migration program](../../tests/migration/main.zig) pauses inside
`37 + sum(...)` after 5,000 terms. The sum reaches 50,005,000. The first output field must
include the caller's 37 and equal 50,005,037. The [host](../../tests/migration/check.mjs)
compares two restores with the uninterrupted report and remaining fuel.

**Model scope.** In [Execution.lean](../../spec/cellrun/Execution.lean), `Window.keep` proves
that nested iterator closes preserve the live prefix in the model. `Window.decode` proves the
address calculation for compact and wide operands. Neither theorem proves the Zig compiler or
the byte count in `size`.

The register lab compares 144 programs against a stack model. The checks above do not establish
that the Zig encoder and decoder agree at precisely 254 and 255. A boundary check would need
to confirm the actual window bounds of both compiled functions.
