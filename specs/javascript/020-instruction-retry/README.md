# JS-020. Instruction retry

**Instruction retry repeats an interrupted operation from its bytecode position without charging the abandoned attempt or repeating effects that already took place.**

## Motivation

An instruction can run out of heap space after several allocations. Collection can move
every object that the instruction still needs. Resuming in the middle of a native helper would
require the collector to find and repair every temporary reference in that helper.

A native operation can also require a JavaScript conversion. The conversion can call
user code, stop on fuel or throw. Keeping a native call open across that evaluation would
give the interpreter a second stack to preserve at a pause.

Both interruptions need a return point that the engine already understands. The current
instruction supplies one, provided its inputs survive and the engine distinguishes work
to repeat from effects to retain.

## Design

### Attempt boundary

An **attempt** is one execution of `step` by the interpreter. The program counter `pc` names
the instruction's byte offset in the active frame. Frame count and `pc` identify the pending
operation while its caller waits. The [register window](../005-register-stack/README.md)
supplies its operands.

Before `step`, `run` saves the frame count, offset and three fuel counters. A **poll** checks
available fuel before execution. Calls, construction and selected control transfers poll.
At zero fuel a poll stops without starting an attempt. Otherwise it spends one unit.

Success and a JavaScript throw both keep the attempt's charges. Two other outcomes can
send the interpreter back to the same instruction:

```mermaid
flowchart TD
    A{Interruption} -->|NeedGc| G{On retry?}
    G -->|Yes| E[Raise memory error]
    G -->|No| C[Collect and refund]
    C --> R[Retry at original offset]
    A -->|NeedJs| J[Refund and convert]
    J -->|Primitive saved| R
    J -->|Exception| T[Unwind]
```

`NeedGc` requests garbage collection. `NeedJs` requests a primitive value from JavaScript.
Neither is itself a JavaScript exception. A successful instruction can also arrange an
ordinary call back to the same offset. That transfer is not an abandoned attempt and earns
no refund.

### Collection and the retry bit

The heap rounds a payload plus its 16-byte header up to a multiple of 16 bytes. An allocation
that would exceed `heap.limit` returns `NeedGc` before advancing the allocation cursor.
Earlier allocations by the same instruction may still occupy space.

On the first request `run` collects after the helper returns. The collector follows **roots**,
references that the engine explicitly retains, and updates them as objects move. The next
attempt reads the frame, code and operands again. Old heap offsets in local variables cannot
substitute for those updated references.

`gc_retry` is one bit, not an instruction address or a per-frame counter. While it is set,
`run` bypasses fast dispatch. Exactly one portable step can consume that retry. Otherwise fast
dispatch could complete the operation and reach another frame with the bit still set.

A second `NeedGc` from that step clears the bit. The engine temporarily releases the 64 KiB
reserve at the end of the heap to construct an `InternalError` with a stack trace. If that
fails it uses the realm's preallocated error. It restores the allocation limit and unwinds.

The second failure does not refund the final attempt. A success clears the bit. A request
for JavaScript clears it before conversion. The limit therefore bounds consecutive collection
attempts, not the total work of a source expression or a chain of conversions.

### Conversion as a call

`convertedOr` looks for a primitive for the input object. On a miss it records `need_value`
and `need_hint` and returns `NeedJs`. `convert` enters `convertForRetry` above the live
operands with a discard result and the original `pc` as the caller's continuation.

The helper selects the string hint for 1 and the number hint otherwise. It runs the
conversion and passes the primitive to `convertedOf`. The realm retains an array of groups
of four JavaScript values:

```text
realm.converted -> [ depth | pc | object | primitive ] [ ... ]
                     <-------->   <---->   <------->
                      lifetime    lookup     answer
```

Lookup scans from the first group and compares object identity alone. Neither the hint
nor the position participates in that comparison. Depth and offset instead govern removal.
The representation does not distinguish simultaneous conversions of the same object under
different hints.

After an instruction completes, `forget` removes groups for its saved depth and offset.
When ordinary exception handling continues in the interpreter, cleanup also removes groups
at or above the surviving depth. `forget` compacts the array in order and drops the realm's
reference when no group remains.

The conversion executes as a separate [call](../006-function-calls/README.md) with its own
fuel and allocation attempts. An exception can redirect control instead of producing a
primitive. If entry into the helper itself requests collection, `run` collects and loops
without setting the step retry bit. This path has no separate two-attempt bound.

### What the instruction must preserve

The loop does not copy the stack or undo arbitrary heap writes. Each operation must leave
either its original inputs or an explicit intermediate result that makes another attempt
safe. The correct choice depends on whether an effect can already escape the instruction.

| Operation | State at retry | Reason |
| --- | --- | --- |
| Spread call | Original list and stack end | Expansion overwrites the operand that describes the arguments. |
| Redirected call | Saved receiver, function, arguments and stack end | The rewritten target is not the original instruction's target. |
| Invalid class call | Original frame count, stack end and caller `pc` | The extra frame exists only to describe the exception. |
| Iterator close on return | Handler count restored on interrupted method entry | Removing the handler too early would skip cleanup. |
| `await` after adoption | Promise in the operand slot, not the original object | Adoption can already queue a call to the object's `then` method. |

For `await`, adoption means obtaining a promise for the operand. A retry of suspension
must reuse that promise. Restoring the original bytes of the stack would be wrong here,
even though it is correct for a purely local argument rewrite.

### Fuel and dispatch

The **slice** is the immediate fuel grant. **Overdraft** is the remaining allowance for a
native operation that cannot pause internally. The cumulative charge distinguishes such
work from polls. All three counters use unsigned 64-bit values.

| Saved field | Meaning | Change for a successful match of cost $k$ |
| --- | --- | --- |
| `fuel` | Slice remainder $F$ | $\max(F-k,0)$ |
| `fuel_overdraft` | Allowance $O$ | $O-\max(k-F,0)$ |
| `fuel_charged` | Cumulative native charge $C$ | $\min(C+k,2^{64}-1)$ |

The table assumes $k \le F+O$ at match entry. An instruction can perform several matches
before it needs another allocation. Refunding only its poll misses those matches. Adding
the apparent debit back cannot generally undo saturation. Restoring the saved triple avoids
both problems.

A retry after conversion takes a fresh checkpoint. The abandoned attempt costs nothing,
but work inside the conversion remains charged. Reexecution can stop at the original poll
if the conversion consumed the rest of the slice.

Native fast dispatch can leave for a portable step without requesting collection. Its
`nativeCall` saves the counters and publishes `pc` and the operand end before invoking a
plain native. On `NeedGc` or `NeedJs` it restores the counters and lets `step` handle the
call. A real throw keeps the debit.

### Other boundaries

Host entry and job entry do not have an interrupted bytecode instruction. Host closure
entry rereads the rooted callee and receiver after one collection. A second failure reports
`.out_of_memory`. A direct native request for JavaScript conversion reports a `TypeError`
or the preallocated error if construction fails.

`runJobs` has a separate retry bit local to the drain. It restores the three counters on
the first allocation failure and returns `.threw` on a second. A snapshot requires a clear
interpreter retry bit. A host pause is not a request to repeat the preceding instruction.

## Laws and invariants

- **Restart position.** Collection must leave a continuation with valid operands at the interrupted instruction. No borrowed heap address survives a move.
- **Effect preservation.** A retry must not dispatch an already published effect again. The checkpoint may retain a result instead of the original operand.
- **Charge ownership.** Refund an abandoned attempt to its pre-poll triple. Keep the costs of separate conversion frames and the final attempt.
- **Retry scope.** A step retry cannot authorize a second collection for the same consecutive failure or penalize a later instruction.
- **Conditional progress.** Consecutive step allocation failures end in an exception. Progress through conversions also requires successful helper entry, terminating user code and sufficient fuel.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Reserve before each instruction | No interrupted allocation if the bound fits | Data-dependent output can require a sizing pass or a reservation much larger than the result. |
| Explicit continuation per helper | Resume after expensive partial work | Each interruption point needs a phase, live temporaries and collector support for references. |
| Restart at bytecode | Fixed-size accounting checkpoint and ordinary frame roots | Repeat work up to the failure and preserve overwritten operands or committed effects explicitly. |

For $G$ conversion groups the list holds $4G$ values. Lookup and cleanup each take at most
linear time in $G$. A redirected call can additionally save its entire old operand range.
These bounds exclude collection and user code. Fuel equivalence does not imply equal elapsed time.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Match arithmetic | [Lean `Match.replay`](../018-cells/lean/Execution.lean) | Proves equivalence of split and combined debits when costs fit and the initial charge fits 64 bits. It does not prove rollback in the engine. |
| Slice accounting | [Fuel lab](../../../src/apps/js_sim/fuel.blood) and [Lean model](../018-cells/lean/Fuel.lean) | Compares the cell protocol on programs up to five steps, budgets through six and slices through four. The abstract engine has no collector. |
| Host transitions | [TLA+ model](../018-cells/tla/Cellrun.tla), [lab bounds](../018-cells/tla/cellrun-lab.cfg) and [walk](../../../src/cell/run_protocol_tests.blood) | Budget 3, slice 1, at most one settlement and one crash. This checks the enclosing protocol, not instruction retry. |
| Actual allocation retry | [Simulation](../../../src/apps/js_sim/sim.blood) | `retryFuel` compares remaining fuel for 40 global matches on default and 1 MiB heaps with soft collection disabled. |
| Effect preservation | [Simulation](../../../src/apps/js_sim/sim.blood) | `retryClassCall` interrupts error construction. `retryAwait` requires 32 calls to `then` for 32 awaits under injected allocation failures. |
| Sensitivity | [Run mutations](../../../tests/sim/js.mutations.json) and [shared check](../../../src/apps/js_sim/main.blood) | `retry_charges_twice` refunds only the poll. `retry_enters_constructor` omits frame rollback. |
| Conversion | [Differential runner](../../../src/apps/conform/jsdiff.blood), [cases](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `primitive-conversion-natives` exercises JavaScript `valueOf` and `toString` in native operations. |

The simulation runs the three directed retry checks before the seeded schedules. Injection
can force `NeedGc` even with free space. Collection inhibits further injection until a step
completes. These checks do not enumerate all allocation sites or nested conversion aliases.

```sh
# Run the directed checks, one seeded schedule and the independent models.
repo run sim:js -- 7 1
repo mutate tests/sim/js.mutations.json
repo run test:js:cells
LEAN="$(command -v lean)" repo run proofs
TLA2TOOLS_JAR="$JAR" repo run spec
```

## References

- [Dispatch](../../../src/js/run/run.blood): `run`, `nativeCall`, `convert`, `forget`, `doAwait`
- [Instruction polls](../../../src/js/bytecode.blood), [allocation](../../../src/js/heap.blood) and [collection](../../../src/js/gc/gc.blood)
- [Conversion lookup](../../../src/js/vm.blood), [helper](../../../src/builtins.js) and [record insertion](../../../src/js/natives/natives.blood)
- [Call rewrite](../../../src/js/builtins/builtins.blood): `save`, `callRewritten`
- [Match debit](../../../src/js/strings/strings.blood): `chargeMatch`
- [Host entry](../../../src/js/execution.blood), [job entry](../../../src/js/promise.blood) and [snapshot boundary](../../../src/js/snapshot/snapshot.blood)

### Research

[A retry of `await` can call `then` twice](research/README.md)

[Specs](../../README.md)
