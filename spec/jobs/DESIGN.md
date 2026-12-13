# jobs

This packet models how promises settle, how reactions enter the job queue, and how a checkpoint drains it.

`Jobs.tla` models `src/promise.zig`. The lab (`tests/labs/jobs_lab.zig`) drives the whole engine and reads each promise's fields, the queue length, and the reaction log.

Status: approved by jxom on {{date:2026-12-08}}, with the design choices below as written. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this packet follows

- **Settlement.** A resolve and reject pair acts once, even while the promise waits on a thenable (ECMA-262 27.2.1.3, `[[AlreadyResolved]]`). Both `promise.reject` and `promise.resolve` ignore settled promises. Script reaches this second guard only through the first, so J1's mutation removes the first.
- **Reactions.** `then` on a pending promise appends a reaction to the promise's list. On a settled promise it queues a job at once (27.2.5.4.1, PerformPromiseThen).
- **Queue order.** Settlement queues reactions in registration order (27.2.1.8, TriggerPromiseReactions), then empties the list.
- **Checkpoints.** A host drains the queue between scripts, oldest job first (9.5, HostEnqueuePromiseJob). Each job runs the handler for its promise's state.

## What djs and quickjs-ng do

- **quickjs-ng** keeps one job list per runtime and runs it with `JS_ExecutePendingJob`, one job per call, oldest first (quickjs-ng 0.18.0, `quickjs.c`). Its cell called it until the list was empty, which is the model's checkpoint.
- **djs** keeps a microtask queue in its heap and drains it after each host turn (earendil-works/djs `21eda41a`, `ARCH.md` G5). The queue lives in the heap, so a snapshot holds it, as this engine's does.

## The model

Scripts register up to `R` reactions on `N` promises and resolve or reject them in any order. Between scripts, the host runs a checkpoint (`Drain`) with an empty stack. A checkpoint runs all queued jobs in one step.

Weak fairness applies only to `Drain`. History variables record which reactions ran, their order, and their handlers.

`jobs.cfg` has two promises and three reactions, `jobs-wide.cfg` three promises and four reactions, and `jobs-lab.cfg` is the lab's walk at the design bounds.

The model covers `then` reactions. Both `await` and thenable adoption use the same list and queue. The jsdiff corpus covers both (`tests/js/async.js`). The `cellrun` packet covers checkpoints that exhaust their fuel and resume later.

## Laws

- **J1. A promise settles at most once: resolving or rejecting a settled promise changes nothing.** Property `SettlesOnce`. Mutation `spec:settle_twice`, `code:reject_after_resolve`. Test `jsdiff:jobs-already-resolved`.
- **J2. A reaction runs at most once, only after its promise settled, and with the handler for the state it settled in.** Inv `RunsOnceAfterSettle`. Mutation `spec:wrong_handler`, `code:wrong_handler`. Test `jsdiff:jobs-handler`.
- **J3. Jobs run in queue order, and a promise queues reactions in registration order.** Inv `InOrder`. Mutation `spec:lifo`, `code:lifo`. Test `jsdiff:jobs-order`.
- **J4. Each reaction of a settled promise either ran or remains in the queue.** Inv `NoLostReaction`. Mutation `spec:drop_last`, `code:drop_last`. Test `jsdiff:jobs-all-run`.
- **J5. Every reaction of a settled promise runs.** Property `EveryReactionRuns` under weak fairness of the checkpoint. Mutation `spec:stuck_queue`, `code:stuck_queue`. Test `jsdiff:jobs-last`.

Two witnesses rule out a vacuous result. A late `then` on a settled promise queues behind another promise's reaction (`WitnessLateThen`). One checkpoint runs both a fulfill handler and a reject handler (`WitnessBothHandlers`).

## What the lab and jsdiff check

- **Walks.** The lab restores a realm with promises, their resolve and reject functions, and a log before each walk. It covers every edge of `jobs-lab` and 300 seeded walks of up to 40 steps.
- **Checks.** After each step the lab compares promise states, reaction counts, queue length, and the log with the model. It retries settlement on each settled promise to check J1.
- **jsdiff checks the semantics against quickjs-ng's recorded replies.** Each law's case in `tests/js/jobs.js` runs on `zembed-cell` and must print the lines `tests/js/jobs.out` records. Each planted bug fails its own case.

## Design choices

- **The whole engine in the lab.** The engine's call and frame code manages the queue. A separate model implementation would bypass that code. Each walk costs one heap copy to restore the recorded image.
- **An atomic checkpoint.** The lab's reactions only log, so the model runs a checkpoint as one step. A job that registers or settles more reactions queues them in the same checkpoint, which the model does not reach. The jsdiff corpus covers those chains (`async-11` in `tests/js/async.js`).
