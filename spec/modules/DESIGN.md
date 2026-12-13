# modules

The evaluation of ES module graphs in the zembed engine: which bodies run, in which order, and how each evaluation's promise settles.

`Modules.tla` models `src/modules.js`. The lab (`tests/labs/modules_lab.zig`) runs modules on the whole engine. It reads the body log, job queue length, and promises the host kept.

Status: approved by jxom on {{date:2026-12-09}}, with the design choices below as written. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this packet follows

- **`Evaluate`.** The host requests a linked module's evaluation and receives a promise. Repeat calls delegate to the cycle root and return its first promise (ECMA-262 16.2.1.5.3, steps 2 to 4).
- **InnerModuleEvaluation.** The engine walks the requests depth first, in order, and runs each body after the modules it imports. Tarjan's indices find the strongly connected components, and a component's root pops it (16.2.1.5.3.1).
- **Errors.** A body that throws fails each module the walk still holds, and the call's promise rejects with its error. A later walk that reaches a failed module throws the same error (16.2.1.5.3, step 10, and 16.2.1.5.3.1, step 2).
- **Async evaluation.** A body with top-level await, or one that waits on such a module, takes the next async order and waits. When a body completes, GatherAvailableAncestors releases each parent with no dependency left, and the released parents run in async order (16.2.1.5.3.2 to 16.2.1.5.3.5).

## What djs and quickjs-ng do

- **djs** implements the same algorithms in `crates/djs-core/src/interp/module.rs` and `builtins/module.ts` at `21eda41a`. Its CLI cannot serve as an oracle here since it loads no modules.
- **quickjs-ng** keeps the same records in `quickjs.c` (0.18.0, `js_inner_module_evaluation` and `js_async_module_execution_fulfilled`). `zig build jsmod` compares what zjs prints for each graph with what quickjs-ng printed, recorded in the graph's `expect`.

## The model

The model covers every graph of N linked modules with up to D ordered imports per module. A body runs synchronously (`sync`), throws its own error (`throw`), or awaits a gate (`tla`).

The host requests up to C evaluations per module, settles gates, and drains the queue in any order. Weak fairness applies only to `Drain`.

`Evaluate` and `Drain` are atomic in the model and engine. Recursive operators follow the spec's algorithms over one state record. The log holds `m` when body m starts and `10 + m` when a `tla` body passes its await.

`modules.cfg` and `modules-lab.cfg` hold every graph of two modules with up to two imports each, 225 graphs and bodies. `modules-wide.cfg` holds every graph of three modules with one import each, which reaches three-module cycles.

## Laws

- **M1. A module's body runs at most once.** Inv `RunsOnce`. Mutation `spec:rerun_async`, `code:rerun_async`. Test `jsmod:tla-shared-dependency-runs-once`.
- **M2. A body starts only after each module it imports outside its cycle completed.** Inv `DepsFirst`. Mutation `spec:no_wait`, `code:no_wait`. Test `jsmod:tla-dependency-before-parent`.
- **M3. Fulfillment requires completion of all modules reachable from the root. Rejection requires an error from a failed reachable module.** Inv `SettlesRight`. Mutation `spec:resolve_on_error`, `code:resolve_on_error`. Test `jsmod:sync-throw-rejects`.
- **M4. Once the host settles every gate, every evaluation promise settles.** Property `EverySettles` under weak fairness of the drain. Mutation `spec:drop_released`, `code:drop_released`. Test `jsmod:tla-release-parent`.
- **M5. Evaluating a module again returns the promise its first evaluation returned.** Inv `OnePromise`. Mutation `spec:fresh_promise`, `code:fresh_promise`. Test `jsmod:import-twice-one-promise`.

Three witnesses rule out a vacuous result. A body starts after a `tla` body passes its await (`WitnessReleased`). Another module's later evaluation rejects with an earlier error (`WitnessStickyError`). A module in a cycle fulfills its promise (`WitnessCycle`).

## What the lab and jsmod check

- **Walks.** For each initial state the lab writes the modules, loads them through `js.module`, and saves the engine. It covers every edge of `modules-lab` and 300 seeded walks of up to 40 steps.
- **Checks.** After each step the lab compares the log, queue length, and each retained promise's state and error. It also checks which calls returned the same promise.
- **jsmod checks the semantics against quickjs-ng's recorded output.** Each law's case in `tests/js/modules.txt` must print the lines of its `expect`. Each planted bug fails its own case.

## Design choices

- **The whole engine in the lab, not a pure core.** The algorithms run in JavaScript inside the realm, and a copy in Zig would model the copy. The lab saves the engine after loading each graph and copies it back per walk.
- **Every graph.** The initial states cover every graph within the bounds. They cover self imports, cycles, diamonds, and errors in cycles.
- **No linking.** Link errors throw from the host's load call before any body runs, and test262's module tests and jsmod cover them. Every graph in the model links.
- **Four modules exceed the bounds.** A parent that fails on the evaluation stack lacks a cycle root. A later parent of the same `tla` module must still run. The jsmod case `failed-parent-without-cycle-root` checks this four-module graph.
