# JS-022. Reconstructive execution

**Reconstructive execution omits intermediate objects and leaves one funded iteration to ordinary bytecode to construct the values that must survive.**

## Motivation

A loop can create a fresh object on every trip but use only its fields until the loop ends.
Eliminating all the allocations loses the final object. Constructing a replacement by hand
would require a second account of property initialization, closure capture and object identity.

The last necessary construction already exists in the bytecode. The difficulty is to
identify a last iteration that can finish before a pause, even when later inputs change the
path or the cost. That iteration need not be the last trip of the entire loop.

## Design

### Observable state

A **virtual** value has a description inside the batch instead of an ordinary heap identity.
**Materialization** constructs the value that ordinary code can observe. At a loop head,
split the state into carried registers $R$, material values $M$ and fuel $F$.

An eligible iteration derives the next registers and material values from $R$ and stable
inputs. It must not need the contents of an omitted $M$. No callback or host stop may
observe an intermediate omission. Immutable facts about identity can suffice for a comparison.

For $n>0$ accepted iterations with costs $c_1,\ldots,c_n$, the engine commits only the
first $n-1$ updates before it returns to ordinary dispatch:

```text
                       first n - 1 iterations        final iteration
ordinary path          registers and objects    -->  registers and objects
reconstructive path    registers only           -->  registers and objects
                                                 ^
                                      ordinary bytecode resumes here
```

The engine returns to the loop head with enough fuel to build the last objects:

$$
F_{\text{return}}=F-\sum_{j=1}^{n-1}c_j\ge c_n.
$$

When $n=1$, the sum is empty and the entire iteration runs ordinarily. The engine needs
no snapshot format for virtual objects.

### Known trip count

The [numeric decoder](../../../src/js/loop/loop.blood) uses `reserveLast` for a strict increasing loop.
The index starts at integer $i$ and ends before integer $b$, with $0 \le i < b \le 2^{31}-1$.
The body cannot write either operand before the final unit increment.

With fixed positive cost $c$, let $n=\min(b-i,\lfloor F/c\rfloor)$. Below two trips the
decoder declines. Otherwise it substitutes $i+n-1$ as the exclusive bound in scratch
register 224. It does not change the program's bound.

The block checks for 256 bytes of heap room before proceeding. A captured index needs a
fresh **box**, the cell that holds a mutable binding. The block allocates a replacement
before updating the index, so an earlier closure retains its original binding.

`Literal` records up to eight fields or elements by register number. The decoder can
substitute known field reads, constant array indices or the result of a restricted
zero-argument closure. A later local write must not destroy an input that still represents a field.

A fresh literal differs from a previously captured object. The decoder can use that fact
for a strict inequality before publication to a capture. After a captured store, the same
comparison could observe the new identity. The decoder refuses that order.

### Generator exchange

A **round** joins the producer from one loop head to the next with the consumer between
`yield` and resumption. `Decoder.exchange` checks the active generator, its saved activation,
the caller layout and the absence of local handlers that require a different continuation.

| Consumer | Required path | Numeric state that crosses rounds |
| --- | --- | --- |
| Iterator loop | The iterator record refers to this generator. The consumer reads yielded fields and jumps back to the same `iter_next`. | The caller's accumulator, in register 255. |
| Explicit `next` | The caller tests `done`, reads `value` fields and sends the result to the same generator through the intrinsic method. | The feedback value that the producer receives. |

The feedback decoder takes at most 96 steps. It charges the consumer's branches
and any explicit method call as well as the producer's polls. The reserved ordinary round
constructs the actual yielded object and runs the corresponding consumer path.

### Variable paths

A **trace** records the operations and checks for one path through a loop. The [recorder](../../../src/js/trace.blood)
can follow eligible closures into their bytecode. It describes their local slots and
expression operands with references to nodes, rather than creating live JavaScript frames.

| Resource | Limit or representation |
| --- | --- |
| Outer loop | 384 bytes, at most 16 local slots, at least 32 fuel units |
| Recording | 2,048 decoder steps, 12 frames including the outer frame, 128 operand references |
| Nodes | 512 slots, with reference zero unavailable. Each node names an operation, two references and a key. |
| Virtual records | 32 records of up to eight unique fields each |
| Heap headroom | $512\cdot272+32\cdot512$ bytes at entry for bounded strings and records |

The recorder refuses collection retry, allocation fault injection and pending conversions.
It checks ordinary frame and stack capacity on calls. A successful path returns to the end
of the outer body with no operand references left on its stack.

Only numeric outer locals seed the carried inputs. Each must have a numeric output.
Constants can fold during recording. Replay visits dynamic nodes in dependency order and
checks the assumptions that can vary, including branch direction, field keys and operand types.

Virtual record reads resolve to earlier field references. Unsupported property effects,
duplicate keys and missing fields reject the path. Concatenations of known strings can
remain virtual up to 128 code units when no operation needs their contents.

A restricted `every` callback can read a private row through a temporary capture box.
[Array guards](../../../src/js/array_loop.blood) require the pinned method and a dense input of
1 to 256 entries. Replay updates the row before the predicate. Exit restores the heap top.

### One pending iteration

The base cost $c$ counts the backward jump and recorded polls. A conditional selection can
add a jump. A predicate can stop early. The actual cost $q$ therefore becomes known only
after replay. Recording requires at least $2c$ fuel and a nonempty dynamic program.

The trace uses a private allowance $L=\min(F,65536c)$ and a pending set of outputs.
The allowance counts speculative work, while the engine balance counts only committed work.

1. **Evaluate.** If $L \ge c$, replay using the most recent numeric outputs. Reject a guard miss, nonnumeric carried output or $q > L$.
2. **Commit the predecessor.** If a pending set exists, copy it into the ordinary locals and debit its stored cost once.
3. **Hold the successor.** Save all new outputs before changing any input. Feed them to the next replay and reduce $L$ by $q$.
4. **Return.** On exit discard the pending set without charging it. Ordinary dispatch starts at the loop head, not at the operation that failed a guard.

```mermaid
flowchart TD
    A{Replay accepted?} -->|Yes| B[Commit any predecessor]
    B --> C[Hold new outputs and cost]
    C -->|Next replay| A
    A -->|No| D[Drop uncharged outputs]
    D --> E[Resume ordinary bytecode at loop head]
```

With no accepted iteration, no work commits. With one, the engine executes that iteration
ordinarily. After more, the engine balance still covers the last accepted iteration, even
if a later speculative replay failed partway through a closure.

## Laws and invariants

- **Independence.** A skipped construction must not supply a value or identity that a later operation needs before redefinition.
- **Reservation.** Each committed prefix leaves enough slice fuel for its reconstruction. The final accepted iteration contributes no speculative debit to the engine.
- **Isolation.** No reference to scratch records, temporary boxes or trace nodes may escape the trace. A failed replay publishes none of its results.
- **Continuation.** After the ordinary iteration, every continuation must observe the same live values and fuel as after the corresponding ordinary prefix.
- **Progress.** Fixed batches require a finite distance. Each accepted replay spends at least one base cost from the private allowance. The bound assumes terminating guarded operations and stable inputs until dispatch resumes.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Construct every value | Arbitrary observation and exit points | Allocations grow with trip count even when only the last value survives. |
| Materialize from an exit recipe | No repeated final iteration | Needs a description of each live object and alias at each exit, plus a way to handle allocation failure there. |
| Reserve the worst possible charge | No pending output array | A large upper bound excludes short affordable paths and can waste most of a slice. |

Holding one successor costs a fixed 16-value pending array and one charge in the trace.
It repeats the last accepted path in ordinary dispatch and may discard another failed
attempt. The bound concerns storage and extra work, not a measured speedup.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Reconstruction | [Lean `Trace.exit`](../018-cells/lean/Execution.lean) | Proved for any register-only step, fixed cost, prefix length, incoming material and continuation. It assumes the accepted prefix. It does not prove path selection, heap sufficiency or variable-cost replay. |
| Exchange charge | [Lean `Trace.exchange`](../018-cells/lean/Execution.lean) and [mutations](../018-cells/lean/execution.mutations.json) | Proved for natural producer and consumer costs plus one call. `free_next` drops the call. `stale_record` omits the last construction in the exit model. |
| Identity | [Case `register-literal-escape`](../../../tests/js/basics.js) and [reply](../../../tests/js/basics.out) | Compares fresh objects, reverses the store and comparison for arrays, and invokes an escaped closure after the loop. |
| Side exits and resume | [Migration source](../../../src/apps/cell_snap/exchange.blood) and [runner](../../../tests/migration/check.mjs) | `aggregate` encounters a getter at row 713 and a string at 897. `exchange` sends numeric feedback. Native and WASI restores compare the full report and remaining fuel. |
| Variable cost | [Simulation `loopFuel`](../../../src/apps/js_sim/sim.blood) and [workloads](../../../src/apps/bench/tables.blood) | The simulation varies slice size around `every` and a generator. `app-schema` and `app-generator` check answers and measure whole processes, not trace admission. |

```sh
# Check the model, live continuations and workload answers.
LEAN="$(command -v lean)" repo run proofs
repo run test:js:cells
repo run test:hosts
repo run sim
bench/programs.sh /tmp/programs cells
/tmp/programs/bench cells --zembed /tmp/programs/zembed-cell --filter app- --rounds 3
```

## References

- [Fixed reservation and feedback](../../../src/js/loop/loop.blood): `reserveLast`, `Literal`, `Decoder.exchange`, `Decoder.feedback`
- [Path recorder](../../../src/js/trace.blood): `run`, `Trace.record`, `Trace.replay`, `evaluate`
- [Predicate evaluator](../../../src/js/array_loop.blood): `prepare`, `every`, `predicate`
- [Transient tiering](../014-transient-tiering/README.md), [fuel](../013-fuel/README.md) and [loop specialization](../021-loop-specialization/README.md)

### Research

[One ordinary loop iteration can reconstruct a live result](research/README.md)

[Specs](../../README.md)
