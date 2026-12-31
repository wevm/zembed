# JS-013. Fuel

**Fuel counts work in engine units and lets a host divide a budget across runs without changing what that budget buys.**

## Motivation

The host needs both a limit on total work and a way to regain control before that limit.
A timer makes the stopping point depend on machine speed. A counter tied to interpreter
dispatch makes the price depend on which instructions the engine combines.

The engine instead charges selected bytecode operations and selected work inside native
operations. A pause needs a portable continuation, the state from which the engine can
continue. Some native operations have no such state until they return.

## Design

### Budget and slice

A **slice** assigns some of the remaining budget to ordinary execution. The **overdraft**
holds the rest for operations that cannot pause midway. It grants no extra budget.

```text
                       remaining budget L
        |-----------------------------------------------|
        | fuel F                  | overdraft O         |
        | ordinary polls          |                     |
        |<-------- indivisible charges use both ------->|
```

Let $L$ be the remaining budget and $S$ the slice size. Zero disables slicing.

$$
F=\begin{cases}L & S=0 \\ \min(S,L) & S>0\end{cases}
\qquad O=L-F
$$

The [engine](../../../src/js/vm.blood) stores both counters as unsigned 64-bit integers. The raw
engine starts with maximum fuel and zero overdraft. A host that splits a budget must keep
its sum representable. The engine uses saturating addition for the available total.

The [cell](../../../src/cell/cell.blood) translates nonzero `max_checks` to $10{,}000(\mathrm{max\_checks}+1)$
units with saturating arithmetic. Zero selects the maximum, not an empty budget. The default
is 1,000,000 checks, with `slice` zero. Slice sizes count units directly.

The cell starts the module stage with what setup left. Loading a prepared module subtracts
its recorded setup cost. A start, a resume or a nested call settlement splits the remaining
budget anew. The following job drain inherits both counters without a refill.

### Polls

A **poll** tests $F$ before an instruction. If $F$ is positive the instruction spends one unit.
Otherwise the engine returns `out_of_fuel` with the instruction still pending. Reaching zero
after a debit does not itself suspend the run.

The [opcode table](../../../src/js/bytecode.blood) defines the complete set in `pollsOf`. It includes
ordinary, method and spread calls, construction and superclass calls, and the `jump` family.
Conditional jumps pay even on fall-through. A branch inside another opcode need not poll.

Straight-line instructions between polls can finish with zero fuel. A specialized path
must account for the polls of the path it replaces. If the next group cannot fit, dispatch
can still execute its affordable prefix, including a final loop test.

```mermaid
flowchart TD
    I[Next instruction] --> P{Does it poll?}
    P -->|No| E[Execute instruction]
    P -->|Yes| F{Slice fuel available?}
    F -->|Yes| D[Debit one unit]
    D --> E
    F -->|No| S[Leave instruction pending]
    S -->|Budget left| A[Cell pauses]
    S -->|Budget empty| B[Cell fails]
```

### Indivisible charges

A native operation can lack a restart point inside its work. For a successful charge $k$
with $k \le F+O$, the following updates use the incoming counters. The third counter $C$
tracks native charges for diagnostics, not permission to run.

$$
\begin{aligned}
F' &= \max(F-k,0) \\
O' &= O-\max(k-F,0) \\
C' &= \min(C+k,2^{64}-1)
\end{aligned}
$$

Only the part of the charge above $F$ reaches the overdraft. The engine records $C$ in `fuel_charged`.

| Operation | Charge | Boundary |
| --- | --- | --- |
| [Regular expression](../../../src/js/strings/strings.blood) | One unit per matcher step | The matcher takes the available total and returns the unused part. A cached replacement recharges the saved steps only if they fit. |
| [BigInt](../../../src/js/bigint.blood) | Depends on operation and operand sizes | Multiplication of nonzero magnitudes of $a$ and $b$ limbs costs $\lfloor ab/256\rfloor+1$. A limb holds one word of the magnitude. |
| [Dynamic compilation](../../../src/js/natives/natives.blood) | Four units per source byte | `compileDynamic` charges after it builds the closure, not for each instruction in the resulting function. |

An exhausted matcher or an excessive `charge` clears both counters and raises a JavaScript
`RangeError`. This is an exception, not a request to resume the native operation. A matcher
scratch overflow also raises `RangeError` but need not consume the remaining budget.

### Retry and continuation

Before a portable instruction, [dispatch](../../../src/js/run/run.blood) saves all three counters.
On a collection retry it restores them, including any native charge before allocation failed.
A second allocation failure takes the error path instead of granting another retry.

When JavaScript must convert an operand, dispatch refunds the interrupted attempt before
starting the conversion. The conversion spends its own fuel. [Job entry](../../../src/js/promise.blood)
also restores all three counters on a collection retry. A throw alone implies no refund.

At an unfunded poll the [engine host](../../../src/js/engine/engine.blood) can supply fuel and call
`proceed`. The [cell protocol](../../../src/cell/run_protocol.blood) pauses only if budget remains.
Otherwise it fails with reason `budget`. A pause preserves the stage and pending operation.

A [snapshot](../../../src/js/snapshot/snapshot.blood) carries `fuel` and `fuel_overdraft`. It omits
`fuel_charged`, so that counter cannot measure a whole run across restores.

## Laws and invariants

- **Conservation.** Refilling changes the split, not the total. A successful debit reduces the total by its cost.
- **Poll boundary.** A poll never spends overdraft. A denied poll changes neither its operands nor its instruction offset.
- **Single charge.** An attempt that dispatch retries contributes no net charge of its own. Completed intervening work counts.
- **Slice independence.** For the same finite sequence of polls and indivisible costs, slicing preserves the final balance or the first unaffordable step.
- **Progress.** A positive slice of a nonempty budget funds at least one poll. Progress requires a host that resumes pauses and finite work between polls. Fuel bounds neither wall time nor a host wait.

## Alternatives

| Policy | Benefit | Cost |
| --- | --- | --- |
| Poll every instruction | Shorter gaps in bytecode | One test per instruction, plus a stable cost map across instruction fusion. Native work still needs limits. |
| Reject any charge above the slice | No overdraft counter | A charge larger than every slice cannot progress even with sufficient total budget. |
| Suspend inside each native operation | Finer control over latency | Each operation needs a resumable state. A matcher may need to retain its entire backtrack stack. |

The two budget counters take constant space. The cost is a variable delay before the next
poll. A single indivisible operation can consume the entire remaining budget.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Slice independence | [Lean `sliced_matches_unsliced`](../018-cells/lean/Fuel.lean) | Proved for finite lists of polls and match costs, natural budgets and positive slices. Failure records the remaining step count, not JavaScript exception handling. |
| Aggregate debit | [Lean `Match.replay`](../018-cells/lean/Execution.lean) | Proved for fitting lists of charges and a bounded initial diagnostic counter. It assumes the same matches. |
| Protocol | [TLA+ rows](../018-cells/tla/check.tsv) and [lab](../../../src/cell/run_protocol_tests.blood) | Model-checked at (budget, slice) pairs $(4,2)$, $(4,0)$ and $(3,1)$ with up to two settlements and crashes. The lab walks $(3,1)$ with one of each. |
| Protocol against Lean | [Fuel lab](../../../src/apps/js_sim/fuel.blood) | Exhaustively tested through five steps over polls and match costs 1 to 3, budgets 0 to 6 and slices 0 to 4. The lab models the engine. |
| Real retry | [Simulation `retryFuel`](../../../src/apps/js_sim/sim.blood) and [mutations](../../../tests/sim/js.mutations.json) | Forces collection during a global match. Refunding only the poll leaves a different balance. |

```sh
# Check the models, walk the protocol and exercise the engine.
LEAN="$(command -v lean)" repo run proofs
TLA2TOOLS_JAR="$JAR" repo run spec
repo mutate specs/javascript/018-cells/tla/mutations.json
repo run sim
repo mutate tests/sim/js.mutations.json
```

## References

- [Counters and paused state](../../../src/js/vm.blood), [poll table](../../../src/js/bytecode.blood) and [run loop](../../../src/js/run/run.blood)
- [Cells](../018-cells/README.md) and [job queue](../011-promises/README.md)
- [Loop specialization](../021-loop-specialization/README.md) and [reconstructive execution](../022-reconstructive-execution/README.md)

### Research

[Fuel conservation across indivisible work and allocation retries](research/README.md)

[Specs](../../README.md)
