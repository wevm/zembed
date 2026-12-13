# 011. Promises and the job queue

**Two handlers on the same promise can run on opposite sides of another promise's handler.**

## Motivation

Register `a` on promise P and `b` on promise Q. Settle P, then Q, then register `c` on P.
P has already settled, so `c` joins the queue immediately. It cannot jump ahead of `b`.

```text
                         queue (oldest first)
settle P                 [ a ]
settle Q                 [ a | b ]
attach c to P            [ a | b | c ]
checkpoint               [ ]             log: abc
```

## Design

- **Settling.** A promise settles once, as fulfilled or rejected. A pair of resolve and reject functions acts once, also while the promise waits on a thenable it was resolved with (ECMA-262, 27.2.1.3, the `[[AlreadyResolved]]` record). `promise.reject` and `promise.resolve` also do nothing on a settled promise, so a second settle meets two guards. Script reaches the second only through the first, so J1's planted bug removes the first.
- **Reactions.** `then` on a pending promise appends a reaction to the promise's list. On a settled promise it queues a job at once (27.2.5.4.1, PerformPromiseThen).
- **Queuing.** A settlement queues the promise's reactions in the order they were registered (27.2.1.8, TriggerPromiseReactions), then empties the list.
- **Checkpoints.** A host runs the queue between scripts, oldest job first, until it is empty (9.5, HostEnqueuePromiseJob). Each job runs the handler for its promise's state.

## Invariants

- **J1. A promise settles at most once: resolving or rejecting a settled promise changes nothing.** Property `SettlesOnce`. Mutation `spec:settle_twice`, `code:reject_after_resolve`. Test `jsdiff:jobs-already-resolved`.
- **J2. A reaction runs at most once, only after its promise settled, and with the handler for the state it settled in.** Inv `RunsOnceAfterSettle`. Mutation `spec:wrong_handler`, `code:wrong_handler`. Test `jsdiff:jobs-handler`.
- **J3. Jobs run in the order they were queued, and a promise queues its reactions in the order they were registered.** Inv `InOrder`. Mutation `spec:lifo`, `code:lifo`. Test `jsdiff:jobs-order`.
- **J4. No reaction of a settled promise is lost: it ran or is queued.** Inv `NoLostReaction`. Mutation `spec:drop_last`, `code:drop_last`. Test `jsdiff:jobs-all-run`.
- **J5. Every reaction of a settled promise runs.** Property `EveryReactionRuns` under weak fairness of the checkpoint. Mutation `spec:stuck_queue`, `code:stuck_queue`. Test `jsdiff:jobs-last`.

Two witnesses show the design config is not vacuous: a reaction registered on a settled promise queues behind another promise's reaction (`WitnessLateThen`), and one checkpoint runs both a fulfill and a reject handler (`WitnessBothHandlers`).

## Alternatives

Draining one promise at a time would group `a` and `c` together, producing `acb`. A shared
queue needs a position for each pending job, but preserves order across promises.

- **The whole engine in the lab, not a pure core.** The queue's logic is a few lines inside the engine's call and frame code, and a pure copy would model the copy. The lab restores a recorded image per walk, so a walk costs a heap copy.
- **An atomic checkpoint.** The lab's reactions only log, so the model runs a checkpoint as one step. A job that registers or settles more reactions queues them in the same checkpoint, which the model does not reach. The jsdiff corpus covers those chains (`async-11` in `tests/js/async.js`).

## Verification

### Model bounds

Script code registers up to `R` reactions on `N` promises and resolves or rejects them, in any order. The host runs a checkpoint (`Drain`) between scripts, with no frame on the stack, and the checkpoint runs every queued job at once. Drain is weakly fair, and script steps are not. History variables record which reactions ran, in which order, and with which handler.

`jobs.cfg` has two promises and three reactions, `jobs-wide.cfg` three promises and four reactions, and `jobs-lab.cfg` is the lab's walk at the design bounds.

The model covers `then` reactions. An `await` and the adoption of a thenable queue jobs through the same list and the same queue, and the jsdiff corpus covers them (`tests/js/async.js`). A checkpoint that stops on its fuel and continues later is the `cellrun` packet's.

### What the lab and jsdiff check

The lab drives the whole engine. It reads each promise's fields, the queue length and the reaction log.

- **The lab follows the model.** It records one realm with the promises, their resolve and reject functions, and a log, and restores it before each walk. It walks every edge of the `jobs-lab` graph and 300 seeded walks of up to 40 steps. After each step it compares each promise's state and reaction count, the queue's length, and the log with the model, and settles every settled promise again to check J1.
- **jsdiff checks observable order.** Each [case](../../tests/js/jobs.js) runs on `zembed-cell` and must match the [recorded output](../../tests/js/jobs.out). Each planted bug fails its own case.

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=jobs -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Compare the engine with the recorded outputs.
zig build jsdiff
```

## References

[Implementation](../../src/promise.zig) · [Model](tla/Jobs.tla) · [Lab](../../tests/labs/jobs_lab.zig)

jxom approved laws J1 to J5 on 2026-12-08. A change to a law reopens its model, code and mutations.

[Specs](../README.md)
