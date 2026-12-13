# 012. Modules

**Module evaluation assigns execution state to linked module records and coordinates completion across their dependency graph.**

## Motivation

An import graph can contain shared dependencies and cycles. Import paths therefore cannot determine execution identity, and a strict dependency-first order cannot exist inside a cycle. Top-level `await` introduces a second constraint: the traversal can finish before a dependency completes.

## Design

### Identity and scope

The realm owns the module registry. This specification starts after linking succeeds. Each record retains its evaluation status, traversal indices, cycle root, asynchronous dependencies and any failure. The realm snapshot includes the registry.

`evaluate` returns a promise for the evaluation. For an asynchronous or evaluated record with a cycle root, evaluation proceeds through that root. If the selected record already owns a promise capability, the engine returns its promise without starting another walk.

### Traversal and cycles

The engine visits requested modules depth first in request order. Each active record stores its discovery index and the lowest ancestor index reachable through active dependencies. A revisit to an active record updates the traversal without reentering its body.

When the two indices agree, the engine pops a strongly connected component from the traversal stack. All members acquire the same cycle root. Each member's asynchronous status determines its next state.

```text
linked -> evaluating --+--> evaluated
                       |
                       +--> evaluating_async --> evaluated
```

`evaluated` records completion, including failure. A synchronous throw marks every record still on the evaluation stack with the same error. A later traversal propagates that error without executing the failed body again.

### Asynchronous dependencies

An unresolved asynchronous dependency increments the importer's pending count and records the importer as a parent. A module with pending dependencies or top-level `await` receives a monotonically increasing order number.

Fulfillment decrements the counts of eligible parents. The engine collects newly ready ancestors, sorts them by asynchronous order and starts their bodies. Rejection propagates to dependent parents. A failed parent cannot become runnable again, even if failure preceded assignment of its cycle root.

## Laws and invariants

`M` identifies **module evaluation** laws. M1, M2, M3 and M5 are state invariants. M4 requires progress once every external await gate settles and the host eventually drains continuously enabled jobs.

- **M1. A module's body runs at most once.** Inv `RunsOnce`. Mutation `spec:rerun_async`, `code:rerun_async`. Test `jsmod:tla-shared-dependency-runs-once`.
- **M2. A body starts only after each module it imports outside its cycle completed.** Inv `DepsFirst`. Mutation `spec:no_wait`, `code:no_wait`. Test `jsmod:tla-dependency-before-parent`.
- **M3. An evaluation promise fulfills only once every module its root reaches completed, and rejects only with the error of a module its root reaches that failed.** Inv `SettlesRight`. Mutation `spec:resolve_on_error`, `code:resolve_on_error`. Test `jsmod:sync-throw-rejects`.
- **M4. Once every gate is settled, every evaluation promise settles.** Property `EverySettles` under weak fairness of the drain. Mutation `spec:drop_released`, `code:drop_released`. Test `jsmod:tla-release-parent`.
- **M5. Evaluating a module again returns the promise its first evaluation returned.** Inv `OnePromise`. Mutation `spec:fresh_promise`, `code:fresh_promise`. Test `jsmod:import-twice-one-promise`.

## Alternatives

A topological sort suffices for an acyclic graph. Supporting cycles requires grouping mutually reachable modules. The depth-first walk identifies these groups during evaluation, at the cost of two indices per record and a stack of active records.

Polling blocked modules after every completion would revisit unrelated records. Parent lists instead retain one entry per pending dependency edge. A completion visits affected ancestors and sorts the ready set to recover the required order.

## Verification

The [model](tla/Modules.tla) enumerates linked graphs with synchronous, throwing and asynchronously gated bodies. It treats evaluation and queue drains as atomic. It excludes resolution and linking errors.

The [lab configuration](tla/modules-lab.cfg) covers 225 combinations of graphs and bodies with two modules and up to two imports each. The [wide configuration](tla/modules-wide.cfg) permits three modules with one import each. Witnesses cover cycles, release after `await` and persistent errors.

The [lab](../../tests/labs/modules_lab.zig) compares execution logs, queue length, promise identity, state and errors on every lab edge and 300 seeded paths of at most 40 steps. The [graph corpus](../../tests/js/modules.txt) covers `failed-parent-without-cycle-root`, which requires four modules and exceeds the model bounds.

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=modules -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Compare the engine with the recorded outputs.
zig build jsmod
```

## References

- [Module registry and evaluation](../../src/modules.js): `evaluate`, `innerEvaluate`, `gather`, `asyncFulfilled`, `asyncRejected`
- [ECMA-262: Cyclic Module Records](https://tc39.es/ecma262/#sec-cyclic-module-records) and [promises and the job queue](../011-promises/README.md)
- [Model verdicts](tla/check.tsv) and [implementation mutations](tla/mutations.json)

jxom approved laws M1 to M5 on 2026-12-09. A change to a law reopens its model, code and mutations.

[Specs](../README.md)
