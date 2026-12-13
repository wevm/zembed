# 019. Dispatch

**Dispatch selects and runs the next bytecode operation while preserving a common execution state for native and WebAssembly hosts.**

## Motivation

Arithmetic on numbers can finish without leaving the interpreter loop. The same operation
on objects can call JavaScript, allocate memory or throw. The interpreter must distinguish
these paths without making a pause depend on which path ran last.

Keeping the active instruction and operands in local variables avoids repeated writes to
the virtual machine. But a collection can move code, and a call can replace the active frame.
Dispatch therefore needs explicit points where local state becomes visible to the rest of
the engine.

## Design

### Execution boundary

A **frame** records one active call. `run(vm, floor)` owns the frames above `floor`, the
frame count to which it should return. `fp` counts active frames. The top frame's program
counter `pc` names the next instruction by byte offset within its function.

`sp` is the exclusive end of the live stack range. At an ordinary instruction boundary,
`sp` equals the frame base plus the [register window](../005-register-stack/README.md)
at `pc`. A generator can also inject a return value. The return handler reads it at `sp - 1`
before consulting any ordinary window.

```text
run while fp > floor                                  otherwise -> done
  |
  +-- WebAssembly or collection retry ----------------------+
  |                                                        |
  +-- native -> fast -> next guarded operation -> fast      |
                  |                                         |
                  +-- step ---------------------------------+
                  +-- collect -> move live cells -> run      |
                  +-- thrown -> unwind                       v
                  +-- out_of_fuel -> host           poll if required
                                                            |
                                              funded or no poll -> step
                                              empty poll -> out_of_fuel
```

`step` implements one portable instruction. `fast` uses a loop whose handlers can transfer
directly to the next operation. It can cross several calls and returns before it stops.
WebAssembly skips `fast`. Native size-optimized builds still enter `fast` but disable paths
that require its `threaded` flag.

### Native state and guards

A **guard** checks whether a shorter implementation applies to the current operands and
machine state. A failed guard must leave the remaining work expressible as ordinary bytecode.
It need not undo earlier instructions in the same dispatch loop.

`fast` keeps the current frame, base, code, constants and `pc` locally. On exit it writes
back `pc` and computes `sp` from the current window unless a native call supplied an explicit
live end. `run` checks the frame count and fetches code again before the portable step.

| Operation | Guarded action | Continuation on a miss |
| --- | --- | --- |
| Local arithmetic pair | Read both numbers and compute the result, optionally consuming a following local store. | Start at the first read so an uninitialized binding or conversion occurs in source order. |
| Plain closure call | Check frame and stack room, save the caller's next offset and enter at the arguments. | Leave general entry, allocation and capacity errors to `step`. |
| Plain return | Write the result at `ret_sp` and reload the caller above the floor. | Let `step` handle pending handlers, special frame flags and returns to the floor. |
| Built-in call | Invoke an eligible native with the current instruction and stack end visible. | Retry an interrupted call or start `step` in the new frame if the native entered JavaScript. |

The frame cache holds offsets into code and constants. Its **epoch** is the collection count
at lookup. A different count requires a fresh lookup. Temporary caches of closure layout,
capture boxes and joined strings last at most one `fast` invocation. A cached box identifies
storage, not its current value.

Collection is not the only source of change. A property lookup site records code, instruction,
epoch and starting object. Before reuse, `siteValue` checks the holder's current key and data
entry and any intervening prototype links. It reads the current value rather than returning
the value from the first lookup.

### Fuel and backward jumps

**Fuel** is an execution budget. Each [polling opcode](../004-bytecode/README.md) requires
one unit before execution. A conditional jump spends the unit even on fallthrough. An empty
poll returns `out_of_fuel` with that instruction pending. A shortcut across several polls
must account for all the polls it replaces.

An entry guard can recognize a leading parameter comparison that returns an argument. It
requires a number and enough fuel for the guarded path. A short slice runs the original
instructions instead, so a pause inside the call still has a frame.

In threaded dispatch an unconditional backward jump first pays its poll. If heap growth
above the pinned region exceeds `collect_after`, dispatch saves the destination and exits
to collect. This is a completed jump, not a failed allocation. Resume must not pay again.

Otherwise a counter local to `run` advances across fast-loop exits. Every 61 qualifying
edges, and at count one for a plain generator frame, dispatch can try specialized loop
execution. The trigger counts edges across sites, not iterations of one particular loop.
Ordinary dispatch continues at the jump destination.

### Interruptions and results

Before a portable poll, `run` saves the fuel balance, overdraft and native charge count.
A first `NeedGc` restores that accounting and forces one portable retry after collection.
A second allocation failure on that retry raises an out-of-memory `InternalError`, with a
preallocated exception as fallback.

`NeedJs` requests a JavaScript conversion. Dispatch restores the accounting and starts a
separate conversion frame that returns to the same instruction. A native call that needs
collection or conversion first refunds its attempt and hands the call to `step`. A throw
instead keeps the charge and enters `unwind`.

Unwinding searches handlers above the floor. It can close an iterator, transfer to a catch
or finally block, or settle a promise. An escaping exception returns `threw`. The realm's
exit marker discards frames down to the floor and returns `exited` without ordinary handlers.

`done` means that the frame count reached the floor. It does not assert that the job queue
is empty or that a suspended computation has a final value.

## Laws and invariants

- **Boundary identity.** Every handoff must identify the active frame, its next operation and its live operands together.
- **Single commitment.** A miss cannot repeat a completed effect. A failed attempt and its successful retry together pay only for committed work.
- **Cache lifetime.** An offset from a movable cell cannot outlive its collection epoch. Mutation guards remain necessary within an epoch.
- **Bounded ownership.** Return and unwind must not execute the frame below the invocation's floor.
- **Progress.** With finite fuel, cycles that cross polls must stop or exhaust the budget if handlers terminate and retries resolve. Fuel is not a wall-clock bound.

## Alternatives

| Dispatch strategy | Benefit | Cost |
| --- | --- | --- |
| Portable step only | One set of handlers and no native fast-loop code | Reenters shared decoding and error handling after each instruction. |
| Stream of handler addresses | Avoids an opcode lookup at each transfer | Needs host-sized addresses and a rebuild after migration. Portable offsets still need a mapping. |
| Guarded loop over bytecode | Keeps the same resumable program on both hosts and crosses ordinary calls locally. | Duplicates selected handlers and spends guard checks before fallback. |

The guarded loop needs no second instruction stream. The extra native code and the frequency
of misses determine the tradeoff. The comparisons below check behavior, not an isolated
dispatch speedup.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Portable continuation | [Lean `Register.resume`](../018-cells/lean/Execution.lean) | Proves a switch after any prefix of modeled binary operations given the same state. It does not prove frame handoff in Zig. |
| Budget slicing | [Lean `sliced_matches_unsliced`](../018-cells/lean/Fuel.lean) | Assumes the same finite step sequence and a positive slice. It does not establish the cost of a native shortcut. |
| Guard invalidation | [Differential runner](../../tools/jsdiff.zig), [case](../../tests/js/basics.js) and [reply](../../tests/js/basics.out) | `register-leaf-guards` changes a returned parameter and replaces an inherited method with a getter. The final result records 409 getter reads. |
| Retry accounting | [Shared simulation](../../tests/sim/zjs.zig) | `retryFuel` forces collection during a global match. `recycledCalls` compares single-poll slices with whole runs. Seeded schedules do not cover every interruption. |
| Host transfer | [Migration workload](../../tests/migration/main.zig) and [comparison](../../tests/migration/check.mjs) | `pause` checks the sum after 5,000 iterations. Each host resumes two branches from the other's snapshot and compares output and fuel with uninterrupted execution. |

The [bounded cell model](../018-cells/README.md) checks the protocol around engine outcomes.
It treats execution as a transition, not a model of individual dispatch handlers.

```sh
# Check the models and compare guarded, sliced and cross-host execution.
zig build proofs -Dlean="$(command -v lean)"
zig build jsdiff -Djscase=register-leaf-guards
zig build sim
zig build migration
```

## References

- [Dispatch and exits](../../src/run.zig): `run`, `fast`, `step`, `nativeCall`, `unwind`
- [Frame and site records](../../src/vm.zig) and [collection](../../src/gc.zig)
- [Loop paths](../../src/loop.zig), [array paths](../../src/array_loop.zig) and [trace execution](../../src/trace.zig)
- [Promises and the job queue](../011-promises/README.md)

[Specs](../README.md)
