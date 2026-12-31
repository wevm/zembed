# Job order when `await` receives a settled promise

An async function registers a reaction on an already fulfilled promise and then awaits it.
The value is available immediately. Using it immediately can put the continuation ahead of
the reaction that registered first.

Two parts of the same log expose different reasons to suspend, even when
`await` already has its result.

```text
Earlier job: p already holds "p"               Queue, oldest first

    p.then(() => log.push("then"))             [then]
    log.push(await p)                          [then] -> [resume with p]
        |
        +-- run then --> log "then"            [resume with p]
        +-- resume   --> log "p"               empty

Nested call: queue starts empty                 Control

    inner()                                    caller --> inner
        log "in1"
        await 1                                inner  --> caller
    log "after-call"
    await 0                                    caller --> job queue
        log "in2"                              resume inner first

Skip the queue check  --> "p" precedes "then"
Skip the caller check --> "in2" precedes "after-call"
```

## A shortcut needs two kinds of isolation

Always allocating a continuation, reaction and job preserves the order but can build a queue
whose only job restores the frame that just left. A direct continuation can avoid this
round trip when a job already resumed the frame and no competing work can run first.

An empty queue alone does not suffice. A nested async call must still return control to
its caller. Conversely, a lone resumed frame may have queued a reaction. Either observation
rules out the shortcut even when the promise holds the expected value.

This argument applies after settlement. An object with a user-defined `then` introduces a
separate [adoption problem](../../020-instruction-retry/research/).

## Evidence

Run `zig build jsdiff -Djscase=await-settled-order`. The [script](../../../../tests/js/async.js#L4-L20)
puts a reaction before the await and a caller marker after a nested call. Dropping either
guard changes the log. Comparing only the fulfilled value misses both mistakes.

The two omissions produced different failures in Zjs. Removing the queue check also failed
`async-11`. Removing the frame check instead failed `dispose-29` and `pos-async-throw`.
Testing only an empty queue in a top-level loop never distinguishes the guards.

The predecessor's promise workload fell from 20.6 to 12.6 ms across two interleaved
five-round runs. The same build optimized inherited reads and string joins. Those timings
bound the claim to the combined build (`c4c08d96`, `DECISIONS.md`, lines 220–244).
[V8's earlier optimization](https://v8.dev/blog/fast-async) removed intermediate promise work.
The empty-queue argument concerns whether a continuation can run immediately.

The [jobs model](../tla/) treats a queue drain as one action. The [lab](https://github.com/wevm/zembed/blob/v0.46.1/tests/labs/jobs_lab.zig)
compares promise state, queue length and the reaction log. It does not model every pause
inside an async function. The [engine](https://github.com/wevm/zembed/blob/v0.46.1/src/promise.zig) must also handle jobs
that enqueue more work while the queue drains.
