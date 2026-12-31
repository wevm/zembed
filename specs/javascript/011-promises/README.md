# JS-011. Promises and the job queue

**A promise holds a future result and its pending handlers, while the job queue orders runnable work across promises.**

## Motivation

**Settlement** fixes an outcome synchronously. Invoking a handler can execute arbitrary JavaScript and must wait until the current script yields. The engine must preserve both registration order on one promise and the order in which handlers become runnable across promises.

## Design

### Resolution and settlement

A promise starts pending. Fulfillment supplies a value and rejection supplies a reason. Both states are terminal.

The resolve and reject functions share a one-use guard. Resolving with a **thenable**, an object with a callable `then`, can leave the promise pending while it adopts the object's eventual outcome. The first invocation still consumes the guard. Settlement separately checks that the promise remains pending.

### Transfer to the queue

A **reaction** records what to do on either outcome. It stores two handlers, a target and a kind. A **job** stores the selected handler, its argument, the target and a dispatch tag. Each record occupies four value slots.

| Operation | Pending promise | Settled promise |
| --- | --- | --- |
| Register a reaction | Append to the promise's list. | Append a job to the queue. |
| Settle | Transfer reactions in registration order and record the outcome. | Leave the outcome and queue unchanged. |

Settlement reserves capacity for the entire batch before it changes the promise. A failed reservation cannot publish a partial batch. After transfer, the promise releases its reaction list. The transfer takes work proportional to the number of pending reactions.

```mermaid
flowchart TD
    R[Register reaction] --> P{Promise pending?}
    P -->|Yes| L[Append to reaction list]
    L -->|Fulfill or reject| B[Select handlers in list order]
    B -->|Reserved batch| Q[Job queue]
    P -->|No| J[Select handler for stored outcome]
    J -->|One job| Q
    Q -->|Oldest job first| H[Checkpoint runs job]
    H -->|Append jobs| Q
```

### Checkpoints

A **checkpoint** drains the queue between scripts. Each job runs in enqueue order. Jobs created during a checkpoint join the tail of the same queue. A fuel stop suspends the drain under the [cell protocol](../018-cells/README.md).

An `await` reaction retains an [activation](../../../src/activation.zig), the suspended frame's registers and handlers. Its job restores that frame and supplies the fulfillment value or throws the rejection reason. The [generator](../010-generators/README.md) uses the same storage without the promise queue for synchronous yields.

For a thenable whose `then` requires a JavaScript getter or proxy, the engine defers the read to the adoption job. ECMA-262 specifies the read during resolution. This difference can change when getter side effects occur.

## Laws and invariants

`J` identifies **job queue** laws. J1 constrains transitions. J2 through J4 are state invariants. J5 requires progress: a continuously enabled checkpoint must eventually run.

- **J1. A promise settles at most once: resolving or rejecting a settled promise changes nothing.** Property `SettlesOnce`. Mutation `spec:settle_twice`, `code:reject_after_resolve`. Test `jsdiff:jobs-already-resolved`, `blood:js/promise_tests#a settling function changes nothing once either of the pair ran`.
- **J2. A reaction runs at most once, only after its promise settled, and with the handler for the state it settled in.** Inv `RunsOnceAfterSettle`. Mutation `spec:wrong_handler`, `code:wrong_handler`. Test `jsdiff:jobs-handler`, `blood:js/promise_tests#js.promise follows every edge of Jobs.tla`.
- **J3. Jobs run in queue order, and a promise queues reactions in registration order.** Inv `InOrder`. Mutation `spec:lifo`, `code:lifo`. Test `jsdiff:jobs-order`, `blood:js/promise_tests#js.promise follows every edge of Jobs.tla`.
- **J4. Each reaction of a settled promise either ran or remains in the queue.** Inv `NoLostReaction`. Mutation `spec:drop_last`, `code:drop_last`. Test `jsdiff:jobs-all-run`, `blood:js/promise_tests#js.promise follows every edge of Jobs.tla`.
- **J5. Every reaction of a settled promise runs.** Property `EveryReactionRuns` under weak fairness of the checkpoint. Mutation `spec:stuck_queue`, `code:stuck_queue`. Test `jsdiff:jobs-last`, `blood:js/promise_tests#js.promise follows every edge of Jobs.tla`.

## Alternatives

Invoking handlers during settlement removes the queue but permits reentry before the current script finishes. Draining separate queues per promise preserves local order but requires a global ordering mechanism to interleave jobs correctly.

The shared queue encodes that order directly. During settlement, the source reactions and reserved destination jobs coexist until the transfer completes.

## Verification

The [TLA+ model](tla/Jobs.tla) treats a checkpoint as one atomic drain. The [default configuration](tla/jobs.cfg) covers two promises and three reactions. The [wide configuration](tla/jobs-wide.cfg) covers three and four. Witnesses exercise late registration and both settlement outcomes.

The [lab](../../../tests/labs/jobs_lab.zig) walks every edge of the default-size lab graph and 300 seeded paths of at most 40 steps. It compares promise states, reaction counts, queue length and handler order. Repeated settlement probes J1.

The model's handlers only log. The [async corpus](../../../tests/js/async.js) covers chained jobs, `await` and adoption outside that model. The [job cases](../../../tests/js/jobs.js) compare observable results with [recorded output](../../../tests/js/jobs.out).

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=jobs -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Compare the engine with the recorded outputs.
zig build jsdiff
```

## References

- [Promise representation and dispatch](../../../src/promise.zig): `resolve`, `settle`, `addReaction`, `runJobs`
- [ECMA-262: Promise objects](https://tc39.es/ecma262/#sec-promise-objects) and [HostEnqueuePromiseJob](https://tc39.es/ecma262/#sec-hostenqueuepromisejob)
- [Model verdicts](tla/check.tsv) and [implementation mutations](tla/mutations.json)

jxom approved laws J1 to J5 on 2026-12-08. A change to a law reopens its model, code and mutations.

### Research

[Job order when `await` receives a settled promise](research/README.md)

[Specs](../../README.md)
