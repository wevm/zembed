# 012. Modules

**Two imports can reach the same module. Its body runs once.**

## Motivation

Each arrow points to an import. `main` imports `left` first. All four bodies run synchronously.

```text
        +--> left  --+
main ---+            +--> shared
        +--> right --+

body order: shared -> left -> right -> main
```

The walk reaches `shared` again through `right`. Its first evaluation already finished, so
`right` can run without repeating any side effects in `shared`.

## Design

- **Evaluate.** A host evaluates a linked module and receives a promise. A module already evaluated hands the call to its cycle root, and a second call returns the root's first promise (ECMA-262 16.2.1.5.3, Evaluate, steps 2 to 4).
- **InnerModuleEvaluation.** The engine walks the requests depth first, in order, and runs each body after the modules it imports. Tarjan's indices find the strongly connected components, and a component's root pops it (16.2.1.5.3.1).
- **Errors.** A body that throws fails each module the walk still holds, and the call's promise rejects with its error. A later walk that reaches a failed module throws the same error (16.2.1.5.3, step 10, and 16.2.1.5.3.1, step 2).
- **Async evaluation.** A body with top-level await, or one that waits on such a module, takes the next async order and waits. When a body completes, GatherAvailableAncestors releases each parent with no dependency left, and the released parents run in async order (16.2.1.5.3.2 to 16.2.1.5.3.5).

## Invariants

- **M1. A module's body runs at most once.** Inv `RunsOnce`. Mutation `spec:rerun_async`, `code:rerun_async`. Test `jsmod:tla-shared-dependency-runs-once`.
- **M2. A body starts only after each module it imports outside its cycle completed.** Inv `DepsFirst`. Mutation `spec:no_wait`, `code:no_wait`. Test `jsmod:tla-dependency-before-parent`.
- **M3. An evaluation promise fulfills only once every module its root reaches completed, and rejects only with the error of a module its root reaches that failed.** Inv `SettlesRight`. Mutation `spec:resolve_on_error`, `code:resolve_on_error`. Test `jsmod:sync-throw-rejects`.
- **M4. Once every gate is settled, every evaluation promise settles.** Property `EverySettles` under weak fairness of the drain. Mutation `spec:drop_released`, `code:drop_released`. Test `jsmod:tla-release-parent`.
- **M5. Evaluating a module again returns the promise its first evaluation returned.** Inv `OnePromise`. Mutation `spec:fresh_promise`, `code:fresh_promise`. Test `jsmod:import-twice-one-promise`.

Three witnesses show the design config is not vacuous: a body starts after a tla body passes its await (`WitnessReleased`), a later evaluation of another module rejects with an earlier error (`WitnessStickyError`), and the evaluation of a module in a cycle fulfills (`WitnessCycle`).

## Alternatives

Evaluating each import path independently would run `shared` twice. Keeping evaluation state
on each module costs space even in a tree, but preserves identity when paths converge.

- **The whole engine in the lab, not a pure core.** The algorithms run in JavaScript inside the realm, and a copy in Zig would model the copy. The lab saves the engine after loading each graph and copies it back per walk.
- **Every graph, not chosen ones.** The initial states enumerate every graph within the bounds, so the model reaches self imports, cycles, diamonds, and errors in cycles without a list of cases.
- **No linking.** Link errors throw from the host's load call before any body runs, and test262's module tests and jsmod cover them. Every graph in the model links.
- **Four modules are out of bounds.** A parent that fails while its evaluation still holds it gets no cycle root, and a later parent of the same tla module must still run. That needs four modules, so jsmod's `failed-parent-without-cycle-root` checks it instead.

## Verification

### Model bounds

The world is N linked modules, each importing up to D others in order, over every such graph and every body. A body is "sync", "throw", which throws its own error, or "tla", which awaits a gate the host settles. The host evaluates a module up to C times, settles gates, and drains the job queue, in any order. Drain is weakly fair, and the host's other steps are not.

Evaluate and Drain are atomic in the model, as in the engine. Recursive operators follow the spec's algorithms step by step over one record of the whole state. The log holds `m` when body m starts and `10 + m` when a tla body passes its await.

`modules.cfg` and `modules-lab.cfg` hold every graph of two modules with up to two imports each, 225 graphs and bodies. `modules-wide.cfg` holds every graph of three modules with one import each, which reaches three-module cycles.

### What the lab and jsmod check

The lab drives the whole engine with modules. It reads the module log, the job queue length and the promises the host kept.

- **The lab follows the model.** For each initial state it writes the modules' sources, loads them through `js.module`, and saves the engine. It walks every edge of the `modules-lab` graph and 300 seeded walks of up to 40 steps. After each step it compares the log, the queue's length, each kept promise's state and error, and which calls returned the same promise.
- **jsmod checks observable order and errors.** Each [graph](../../tests/js/modules.txt) must print the lines in its `expect` field. Each planted bug fails its own case.

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=modules -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Compare the engine with the recorded outputs.
zig build jsmod
```

## References

[Implementation](../../src/modules.js) · [Model](tla/Modules.tla) · [Lab](../../tests/labs/modules_lab.zig)

jxom approved laws M1 to M5 on 2026-12-09. A change to a law reopens its model, code and mutations.

[Specs](../README.md)
