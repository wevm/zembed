# 005. Register stack

**The register stack assigns each reachable instruction a contiguous window of values relative to its call frame.**

## Motivation

The compiler describes expressions by the values each instruction consumes and produces.
The interpreter needs the location of those values at any reachable instruction, including
after a branch, an exception or a suspension.

The location must depend only on the function, the instruction offset and the frame base.
This separates two decisions: the compiler assigns registers once per function, and the
interpreter places each activation on the value stack. Neither decision requires replaying
the path to the instruction.

## Design

### Addressing

A **register** is an index relative to a frame base, not a machine register. The host supplies
one array of JavaScript values and a separate array of frame records. Each activation has its
own base. Activations of the same function share the register map.

| Symbol | Definition | Lifetime |
| --- | --- | --- |
| $B$ | Absolute index of register zero | Activation |
| $S$ | Fixed slot count, including parameters and locals | Function |
| $p$ | Byte offset of an instruction in the function | Instruction |
| $D(p)$ | Expression depth immediately before execution | Reachable instruction |
| $W(p)$ | Exclusive register bound, $S+D(p)$ | Reachable instruction |

The active window occupies the half-open interval $[B,B+W(p))$. Temporary $i$ occupies
$B+S+i$ for $0 \le i < D(p)$. At depth zero the temporary region is empty.

```text
value stack, increasing index ->

    B                     B + S                 B + W(p)
    |                     |                     |
    +---------------------+---------------------+
    | parameters, locals  | expression operands |
    +---------------------+---------------------+
    <---- fixed slots ---><--- temporaries ----->
```

### Control flow

Lowering starts at offset zero with depth zero. For each reachable instruction, the compiler
subtracts the input count and adds the output count. The counts include operands whose arity
the instruction encodes. The resulting depth applies to ordinary successors.

Some edges carry a different state. The following depths use the **incoming** depth $D$.

| Edge | Depth at target |
| --- | ---: |
| `try_begin` handler | $D + 1$ |
| `try_finally` handler | $D + 2$ |
| `iter_next` or `push_resume` branch | $D$ |

The first incoming edge fixes the target depth. Every subsequent edge must agree, including
loop back edges. A join therefore requires no register moves to reconcile operand positions.
Lowering returns `InvalidCode` on underflow, conflicting depths or a target outside the bytecode.

```mermaid
flowchart TD
    A[Incoming edge] --> B{Known depth?}
    B -->|No| C[Record depth]
    C --> D[Queue target for analysis]
    B -->|Yes| E{Depths agree?}
    E -->|Yes| F[Reuse window]
    E -->|No| G[Reject bytecode]
```

### Calls and returns

For a direct bytecode call, let $F$ denote the slot containing the function. The callee's base
is $F + 1$, the start of the argument region. Supplied positional parameters occupy their
argument slots. Missing parameters receive `undefined`. Rest parameters and `arguments` may
require separate storage.

| Call form | Caller operands, low to high | Result slot (`ret_sp`) |
| --- | --- | --- |
| Ordinary | function, arguments | $F$ |
| Method | receiver, function, arguments | $F - 1$ |

A normal return replaces the call operands with one value at `ret_sp`. The caller's operand
prefix below that slot survives the call. The frame records `ret_sp` separately from `base`
because the receiver changes the result position without changing the parameter layout.

`enter` checks both host arrays before installing the frame. It raises `RangeError` if no frame
remains or if the base plus fixed slots, maximum depth and 16 slots of headroom reaches stack capacity.

### Encoding

For $L$ bytes of bytecode, the function stores an adjacent $L$-byte map. A reachable instruction
reads `map[p]`. Values below 255 encode $W(p)$ directly. The escape value 255 selects a
little-endian `u32` at byte offset $4p$ in the wide table.

```text
function payload
0                   L                   2L                  6L
| bytecode          | compact map       | wide table         |
| instruction at p  | bound at p        | bound at 4*p       |
                                        ^ present only if S + max_depth >= 255
```

Operand bytes and unreachable instructions also carry 255 in the compact map. They have no
defined bound. The escape byte alone establishes neither reachability nor a valid instruction boundary.

## Laws and invariants

- **Address stability.** All paths to a reachable instruction assign the same register to each temporary position.
- **Frame isolation.** Call entry and normal return must preserve live caller operands below the result slot.
- **Continuation.** Retry and resume must recover the operand positions required by the saved instruction and frame, including pending completions.
- **Root retention.** The window bounds storage, not local liveness. Collection must retain the temporary window. It may discard a local only when it establishes that the local is dead.

## Alternatives

| Representation | Benefit | Cost |
| --- | --- | --- |
| Dynamic operand stack | No per-instruction bound map | Execution must maintain the current top across control transfers and suspension. |
| Inline register operands | Operand locations travel with the opcode | Wider operands change instruction sizes and require recalculating offsets. |
| Separate dense map | Direct indexing by unchanged bytecode offset | Dispatch reads a second stream. One wide function reserves a full wide table. |

Let $D_{\max}$ denote the function's maximum temporary depth.
The current layout uses $2L$ bytes when $S+D_{\max} < 255$ and $6L$ otherwise, excluding
headers and alignment. These are storage costs derived from the encoding. They imply no
dispatch speedup. A sparse wide table would reduce space for rare escapes at the cost of an
additional index or search.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Window decoding | [Lean `Window.decode`](../018-cells/lean/Execution.lean) | Proves the model's bound calculation for both widths. It does not verify byte parsing in Zig. |
| Prefix preservation | [Lean `Window.keep`](../018-cells/lean/Execution.lean) | Proves preservation below a supplied limit across nested iterator closes. It does not prove the choice of limit. |
| Execution equivalence | [Register lab](../../build.zig) | Compares 144 generated programs with a stack model. This finite corpus does not establish all compiler boundary cases. |
| Suspended caller | [Migration workload](../../tests/migration/main.zig) and [host comparison](../../tests/migration/check.mjs) | Compares the report and remaining fuel after native and WASI restores with uninterrupted execution. |
| Specialized calls | [Guard cases](../../tests/js/basics.js) and [recorded results](../../tests/js/basics.out) | Checks changes to the returned parameter and replacement of a method by a getter. |

```sh
# Check the models and compare execution across hosts.
zig build proofs -Dlean="$(command -v lean)"
zig build migration
zig build jsdiff -Djscase=register-leaf-guards
```

### Example: find the slowest service in a failed checkout

```js
// Each call compares one span against the slowest span so far.
function slower(a, b) {
  const duration = b.end - b.start
  return duration > a.end - a.start ? b : a
}
const trace = await tools.failedTrace({ route: '/checkout' }) // 'tr_82'
const spans = await tools.serviceSpans({ trace })
if (spans.length) text({ trace, service: spans.reduce(slower).service })
else text('No service spans')
```

The caller keeps `trace` live while `slower` uses its own slots for the two spans and their comparison. Each call returns the span to keep.

## References

- [Instruction effects](../../src/bytecode.zig) and [function allocation](../../src/compiler.zig)
- [Depth propagation and encoding](../../src/registers.zig): `Graph.solve`, `Graph.edge`, `lower`, `size`, `window`
- [Frame representation](../../src/vm.zig) and [dispatch](../../src/run.zig): `Frame`, `enter`, `registerEnd`
- [Local root analysis](../../src/liveness.zig): `prune`

[Specs](../README.md)
