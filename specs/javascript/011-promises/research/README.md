# Job order when `await` receives a settled promise

An async function registers a reaction on an already fulfilled promise and then awaits it.
The value is available immediately. Using it immediately can put the continuation ahead of
the reaction that registered first.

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

The [jobs model](../tla/) treats a queue drain as one action. The [lab](../../../../tests/labs/jobs_lab.zig)
compares promise state, queue length and the reaction log. It does not model every pause
inside an async function. The [engine](../../../../src/promise.zig) must also handle jobs
that enqueue more work while the queue drains.
