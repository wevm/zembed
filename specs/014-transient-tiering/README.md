# 014. Transient tiering

**Transient tiering lets native execution replace repeated bytecode work without making a continuation depend on the replacement.**

## Motivation

A loop often repeats the same operations on the same kinds of values. Rechecking every
operand and rebuilding every call frame can cost more than the arithmetic. Yet the compiler
cannot assume that a property stays a data property or a binding stays numeric.

The engine can use facts from the current execution if it limits their lifetime. Collection
can move an object. A host can resume a paused cell in a process that has neither the same
addresses nor the same execution paths.

## Design

### Execution state

A **tier** is an execution strategy for the same program. A **guard** tests a premise that
makes a cheaper strategy valid. A failed guard transfers work back to ordinary dispatch.
It does not assert a JavaScript type or signal a JavaScript error.

The program counter `pc` names a bytecode offset. The frame base and [register map](../005-register-stack/README.md)
locate its values. These positions, the heap and the [fuel](../013-fuel/README.md) balance
define the handoff between strategies. No tier generates machine code.

```text
Lifetime                         State
-------------------------------- -----------------------------------------
Across host stops                Bytecode, frames, values, heap, counters
Until a collection or a miss     Guarded offsets and lookup hints
One call to run                  Back-edge counter
One entry to fast                Local pc, closure shape, borrowed code
One batch                        Decoded operations and temporary values
```

The [run loop](../../src/run.zig) uses `step` for each instruction on WebAssembly. Native
execution normally enters `fast`, which can cross call and return boundaries. A pending
collection retry forces the single-instruction path even natively.

Fast dispatch keeps the current frame and offset in local variables. On exit it writes
the offset and restores the live stack end from the register map or an explicit live bound.
`run` rereads the current code before `step` because the active function may have changed.

### Guard lifetime

Within `fast`, the last eligible closure supplies its code and frame requirements until
collection. A captured variable lives in a **box**, a shared mutable cell. Dispatch can
remember the box but must still read its current value.

The [VM](../../src/vm.zig) also holds 256 method sites. A **site** identifies an instruction
by code and offset. Its entry records the lookup start, holder, key, property index and
collection count. The holder is the object that supplied the property.

The site caches a location, not a method. A hit checks the current slot, rejects accessors
and holes, and reads the current value. For inherited data, the start must remain empty and
link to the holder directly or through one empty plain intermediate object.

The collection count identifies an **epoch** during which heap offsets stay valid. A changed
epoch forces fresh code or lookup information. A [snapshot](../../src/snapshot.zig) omits frame
cache fields and the method table. Restore marks the frame cache invalid.

### Admission at a back edge

A **back edge** here is an unconditional `jump` to a lower offset. Dispatch charges the jump
before it considers more iterations. The candidate body excludes that jump.

Freestanding Wasm samples the same edges in portable dispatch and tries only the register
decoder. The standalone WASI cell omits the decoder to limit download size. Native fast
dispatch outside `.small` uses the full path below.

```mermaid
flowchart TD
    J[Charged backward jump] --> G{Collection due?}
    G -->|Yes| C[Save destination and collect]
    G -->|No| S{Sample this jump?}
    S -->|Yes| A[Try guarded loop batches]
    A -->|No fuel spent| T[Consider a trace]
    A -->|Completed trips| R[Resume at loop head]
    S -->|No| R
    T --> R
    C --> R
```

1. **Check collection.** If bytes above the pinned heap prefix exceed `collect_after`, save `dest` and leave dispatch for collection.
2. **Sample.** Increment a counter shared across frames in this `run`. Reset at 61. Try a batch on reset, or at count one for a generator frame.
3. **Try known loops.** For code in the pinned prefix, try [array builtins](../../src/array_loop.zig) first. Then try the [register decoder](../../src/loop.zig) on the current locals.
4. **Try a path.** If neither spent fuel, consider a [trace](../../src/trace.zig), a record of one guarded path. This requires ordinary or host flags and no expression temporaries.
5. **Resume dispatch.** Set `pc` to `dest` regardless of acceptance. A failed attempt needs no separate resume instruction.

The counter samples opportunities, not the popularity of a particular function. A slow
instruction can end `fast` without resetting the counter. A new `run` starts at zero, so
changing slice sizes can change which strategies execute.

### Exit boundaries

An instruction shortcut can complete a call or transfer to its ordinary body. `EntryGuard`
recognizes a leading comparison between a parameter and a small integer followed by an
argument return. It checks frame capacity even when the return skips frame installation.

After the call poll, a funded numeric comparison can return the selected argument directly.
The other arm pays the conditional jump and starts at its target. A type miss or short
slice starts the callee at offset zero with an ordinary frame.

Loop batches instead hand off at a loop head. Some defer object construction and leave
one funded iteration for [reconstruction](../022-reconstructive-execution/README.md).
An internal handoff is not a host stop. Only ordinary engine state crosses a pause.

## Laws and invariants

- **Disposable state.** Losing all hints and decoded blocks at a host stop must not change the continuation.
- **Guard validity.** A cached location must still designate the requested value. Collection invalidates borrowed addresses even when a numeric offset recurs.
- **Ordered fallback.** An exit preserves the effects and cost of completed work. The next path starts before the first uncommitted operation.
- **Admission independence.** Neither sampling nor decoding grants fuel. A program must not require any successful specialization to finish.
- **Progress.** With finite guard work and a funded next poll, rejection returns to an executable instruction. Another attempt at that back edge requires another charged jump.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Portable dispatch only | One execution path and no batch scratch | Repeats instruction dispatch and dynamic checks on every iteration. |
| Persistent decoded blocks | Reuses decoding across calls and slices | Storage grows with retained sites. Heap dependencies need guards or invalidation after moves and writes. |
| Native code generation | Can remove dispatch inside a compiled path | Needs compilation time, executable storage and a mapping back to portable state at exits. |

Transient blocks bound scratch independently of the number of loops. They pay for each
new decode, even when the first guard fails. Sampling limits attempts but does not guarantee
that a successful batch repays its setup cost.

An earlier experiment cached call setup for a function that calls itself. That saves
repeated lookups but still needs an activation for each unfinished call. The entry guard
instead removes an activation when the current arguments already determine an immediate
return. Other calls still need ordinary frames.

An earlier loop-only design sampled every 64th backward jump. The current period of
61 applies to the shared counter above. Neither number defines a language rule.
Frame-relative register windows now describe ordinary execution even when no batch runs.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Instruction handoff | [Lean `Register.resume`](../018-cells/lean/Execution.lean) | Proved for lists of modeled binary instructions, including conversion and uninitialized operands. It assumes restoration of the same state. |
| Current method | [Lean `Lookup.hit`](../018-cells/lean/Execution.lean) and [mutations](../018-cells/lean/execution.mutations.json) | Proved for ordinary empty links and a current data slot. `shadowed_method` removes the emptiness check. This does not prove the Zig guards. |
| Mutation at a call site | [Case `register-leaf-guards`](../../tests/js/basics.js) and [reply](../../tests/js/basics.out) | Replaces a closure, changes an inherited method and installs a getter whose read count affects the report. |
| Cross-tier continuation | [Workload](../../tests/migration/main.zig) and [comparison](../../tests/migration/check.mjs) | Differential (2 hosts), native and WASI. Compares reports and remaining fuel in both directions, with two restores per checkpoint. |
| Slice sensitivity | [Simulation `loopFuel`](../../tests/sim/zembed.zig) | Compares one-unit, unsliced and 503-unit runs. Equal output does not establish which blocks ran or why a guard missed. |

```sh
# Check the models and compare ordinary and eligible native paths.
zig build proofs -Dlean="$(command -v lean)"
zig build jsdiff -Djscase=register-leaf-guards
zig build migration
zig build sim
```

### Example: estimate the impact of a shorter timeout

```js
// Count only requests that pass today but would fail under the proposal.
const limits = await tools.timeoutChange({ service: 'search' }) // { from: 800, to: 500 }
const samples = await tools.latenciesMs({ service: 'search' }) // [90, 500, 620, 800, 920]
let affected = 0
for (let i = 0; i < samples.length; i++) {
  const ms = samples[i]
  if (ms > limits.to && ms <= limits.from) affected++
}
text({ affected, total: samples.length }) // { affected: 2, total: 5 }
```

On a long sample, the native interpreter can optimize a hot loop. A new worker needs only the saved loop state and data to finish the count.

## References

- [Dispatch and admission](../../src/run.zig): `run`, `fast`, `EntryGuard`, `inherited`, `siteValue`
- [Frames and sites](../../src/vm.zig) and [snapshot fields](../../src/snapshot.zig)
- [Loop specialization](../021-loop-specialization/README.md) and [reconstructive execution](../022-reconstructive-execution/README.md)

[Specs](../README.md)
