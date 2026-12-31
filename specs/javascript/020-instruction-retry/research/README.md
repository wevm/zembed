# A retry of `await` can call `then` twice

An `await` instruction can queue a call to an object's `then` method before it finishes
allocating space to suspend. If the allocation fails, the engine collects garbage and retries
the instruction. Adopting the same object again would queue a second call.

Collection preserves both the promise and the job that will call `x.then`.

```text
Attempt at await          Live operand       Jobs to call x.then
-----------------------   ----------------   -------------------
Start                     object x           none
Adopt x as promise P      promise P          settle P
No room to suspend        promise P          settle P
Collect and refund        promise P          settle P
                              |
Retry at the same offset      |
                              +--> reuse P, suspend
                              |    queue: [settle P]
                              |    x.then runs once
                              |
                              +--> restore x, adopt again as Q
                                   queue: [settle P] [settle Q]
                                   x.then runs twice
```

The engine saves the adopted promise in a live register before suspension can fail. The
collector preserves the register, so the retry can use the promise directly. This costs no
extra allocation and avoids locating a job in a queue that may have moved.

This choice depends on having a value that captures the completed step. It cannot settle an
external operation whose result never reached the engine.

## Evidence

The [Await operation](https://tc39.es/ecma262/#await) can adopt an object with a user-defined
`then`. Repeating adoption can enqueue the same callback twice.

Run `zig build sim`. The [retryAwait case](https://github.com/wevm/zembed/blob/v0.46.1/tests/sim/zembed.zig#L267-L282)
awaits one thenable 32 times. Each callback increments a counter before resolving. The
[allocation schedule](https://github.com/wevm/zembed/blob/v0.46.1/src/heap.zig#L351-L365) uses seed 1993, a threshold of
512 out of 4,096 and at most 64 injections.

Before the [fix][fix], one `await` could call `then` twice. Keeping the adopted
promise in the existing live register restored the expected count of 32. Checking only the
resolved value would miss every duplicate.

### Rewinding the program counter is sometimes necessary and sometimes wrong

The [class-call failure][class] went the other way. A call without `new` needed to construct
an error. Collection interrupted that construction and execution entered the constructor body
instead. Restoring the caller's instruction, stack height and frame count fixed the retry.

The class call had no completed effect to preserve. Promise adoption already had a queued
job. Removing the last queue entry would require identifying it after compaction and proving
that no other job belonged there. The live promise records exactly which work succeeded.

[class]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L179
[fix]: https://github.com/wevm/zembed/commit/5b4543f68221f836832b742ac6d8f4c0aaa1a93b
