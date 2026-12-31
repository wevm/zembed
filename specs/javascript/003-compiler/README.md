# JS-003. Compiler

**The compiler translates JavaScript and erasable TypeScript source into heap-resident functions and resolves names without retaining a syntax tree.**

## Motivation

Source order determines when expressions run, but not when a name enters scope. A declaration
can hide an outer name even before its initializer runs. A later function can also retain a
binding after the call that created it returns.

The compiler can emit the order of operations early. It must defer two other decisions:
which declaration a use denotes and whether that declaration needs storage outside the call.
Neither decision should force a move of all subsequent instructions.

## Design

### Expression emission

The lexer supplies tokens with source byte positions. The parser descends through grammar
rules and emits [bytecode](../004-bytecode/README.md) into a buffer per function. One pass
means no intervening syntax tree, not one visit per token. Lookahead and delayed loop updates
can restore a saved parser position.

An expression returns a **target**, either a value already on the expression stack or a
description of a name or member. A member can already have its receiver and key on the stack.
The surrounding operation selects a read, a write or a call that retains the receiver.

For binary operators, the parser admits tighter operators into the right operand before it
emits the current operator. Exponentiation admits another exponentiation on the right.
Short-circuit operators branch with the left value intact. Only the path that evaluates the
right operand discards the left one.

### Type erasure

The initial cell module can opt into TypeScript. **Erasure** consumes type syntax without
emitting instructions or checking that runtime values satisfy the types. The parser must
still distinguish type arguments from comparisons before it emits an expression.

For $n$ source bytes, the typed parser starts with $\min(16n+256,2^{32}-1)$ token advances.
Each `advance` spends one, including repeated probes. Exhaustion reports `type syntax too complex`.
This limit bounds token advances separately from execution fuel.

### Binding a name

A **scope** holds a name table and pending uses. A **slot** is a numbered location in one
call frame. A **box** is a heap cell that holds a binding's current value. A **capture**
lets an inner function share that box through its closure, the function paired with its environment.

For an ordinary name read or write, `emitRef` records the name, access, function and bytecode
offset in a `Ref`. The instruction reserves a two-byte index after the opcode. Closing the
innermost scope supplies its complete name table, including later declarations.

```mermaid
flowchart TD
    U[Unresolved use] --> D{Declared here?}
    D -->|Yes| B[Bind to declaration]
    D -->|No| P{Parent scope?}
    P -->|Same function| S[Forward use]
    P -->|Outer function| C[Assign inner capture]
    C -->|Find its source| S
    S --> D
    P -->|No parent| G[Use global name]
```

Each function shares one capture per name. An intervening function can forward a capture
without reading it. A capture descriptor stores twice the parent slot index, or twice the
parent capture index plus one. The all-ones `u32` denotes no source.

If resolution reaches a global, `globalizeCap` rewrites dependent reads and writes down the
chain. It preserves the special lookup for `typeof` on an absent global. A write that reaches
a `const` instead becomes `throw_const_assign`, so the error occurs at execution, not parsing.

### Scope entry and lifetime

`finish` chooses direct slot operations or box operations once the function's declarations
have their capture flags. The declaration index still names the slot. For a captured local,
that slot contains the box rather than its contents.

Setup must execute before the body even though the compiler discovers its contents last.
An entry jump reserves that choice. For a function body it follows the parameter prologue.
Before local optimization, a scope that needs setup has this layout:

```text
byte order     entry       body          skip         setup           exit
               jump setup  statements    jump exit    bindings
                                                      hoisted functions
                                                      jump body
run order      entry -> setup -> body -> skip -> exit
```

Setup creates boxes before it constructs functions that capture them. It initializes local
`var` bindings from a repeated parameter or `undefined`. A linked module instead takes its
environment boxes from the linker and records its hoisted functions for the linker to install.

Reentry creates fresh boxes for captured block locals. A classic `for` copies captured loop
bindings before the update, so earlier closures keep their own boxes. `continue` targets the
update path. An uncaptured binding needs no copy.

An uninitialized slot holds a sentinel called a **hole**. A read of a hole raises
`ReferenceError`. A scope with no setup jumps straight to its body. On reentry an uncaptured
`let` there can expose the previous iteration's value before initialization. This limits the
engine's enforcement of the temporal dead zone.

### Publication and failure

The compiler writes child functions before their parents so function constants can name
existing code cells. It patches captured constant writes, optimizes adjacent instructions
and computes [register windows](../005-register-stack/README.md) at the final offsets.
The heap retains code, constants, capture descriptors, names and source positions.

The compiler releases its scratch arena on return. `Syntax` carries a diagnostic through the
caller's output record. This path includes the nesting counter exceeding 256, exhausted
instruction indices and an invalid register window. `emitRef` rejects a new use when the
reference list already contains 65,535 entries.

`zembed.compile` returns `out_of_memory` on allocator failure. A heap request for collection
(`NeedGc`) permits one fresh compilation attempt after collection. Failure to allocate the
top closure collects and returns `out_of_memory` without recompiling. Failure publishes no
closure, but does not promise to rewind the heap.

## Laws and invariants

- **Nearest declaration.** Only a miss in the complete inner scope can pass a use outward. Binding identity does not imply initialization.
- **Shared mutation.** Closures over one lexical instance must share a box. A fresh captured block binding must not reuse the previous instance's box.
- **Stable patch sites.** Binding rewrites preserve instruction widths. No `ref_*` placeholder may reach execution.
- **Resolution progress.** Each unresolved request moves to a strict ancestor or ends. This requires a finite scope tree and does not bound the cost of rescanning code.

## Alternatives

| Representation | Benefit | Cost |
| --- | --- | --- |
| Syntax tree and separate binding pass | Later passes can inspect any expression before emission. | Retains nodes and child links across the whole source and traverses them again. |
| Environment lookup by name | No capture patching at compilation. | Retains environments and may search each enclosing scope on every access. |
| Fixed-width pending references | Final local and capture accesses index storage directly. | Holds use records and can revisit code for each distinct global capture. |

For $R$ uses under $H$ nested blocks, forwarding can cost $RH$ scope visits. Capture
deduplication also scans the function's capture list. Direct emission alone does not establish
linear compile time or constant scratch space.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Type erasure | [Typed cells](../../../tests/migration/typescript.mjs) | Compares native and Wasm outcomes, including ambiguous comparisons, excessive nesting and dynamic code. |
| Binding lifetime | [Cell cases](../../../tests/js/basics.js) and [recorded replies](../../../tests/js/basics.out) | `closures` shares a counter. `loops` reports `0,1,2,10,20` across classic and iterable loops. |
| Delayed errors | [Differential runner](../../../src/apps/conform/jsdiff.blood) on the same cases | `captured-global-write` includes a write through two functions. `tdz` reports an uninitialized read at `1:6`, not the reentry case. |
| Linker handoff | [Module runner](../../../src/apps/conform/graphs.blood) and [graphs](../../../tests/js/modules.txt) | `live-binding` observes an update through two imports. `hoisted-function-in-cycle` calls an export before its module body runs. |

These tests compare observable results, not emitted instructions. The [module model](../012-modules/README.md)
starts after linking. It does not prove lexical resolution, parser resource bounds or setup order.

```sh
# Compare cell replies and linked module graphs with their recorded results.
repo run test:js:cells
```

## References

- [Token positions](../../../src/js/lexer.blood) and [compiler](../../../src/js/compiler/entry.blood): `binary`, `materialize`, `resolve`, `emitEntry`, `finish`, `writeFunc`
- [Local rewrites](../../../src/js/peephole.blood) and [heap publication](../../../src/js/execution.blood): `compile`, `newClosure`
- [Module linker](../../../src/js/module.blood) and [module evaluation](../012-modules/README.md)

### Research

[Grammar selection for ambiguous JavaScript and TypeScript expressions](research/README.md)

[Specs](../../README.md)
