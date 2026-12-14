# A retry of `await` can call `then` twice

An `await` instruction can queue a call to an object's `then` method before it finishes
allocating space to suspend. If the allocation fails, the engine collects garbage and retries
the instruction. Adopting the same object again would queue a second call.

The engine saves the adopted promise in a live register before suspension can fail. The
collector preserves the register, so the retry can use the promise directly. This costs no
extra allocation and avoids locating a job in a queue that may have moved.

This choice depends on having a value that captures the completed step. It cannot settle an
external operation whose result never reached the engine.

## Evidence

The [Await operation](https://tc39.es/ecma262/#await) can adopt an object with a user-defined
`then`. Repeating adoption can enqueue the same callback twice.

Run `zig build sim`. The [retryAwait case](../../../../tests/sim/zembed.zig#L267-L282)
awaits one thenable 32 times. Each callback increments a counter before resolving. The
[allocation schedule](../../../../src/heap.zig#L351-L365) uses seed 1993, a threshold of
512 out of 4,096 and at most 64 injections.

Before the [fix][fix], one `await` could call `then` twice. Keeping the adopted
promise in the existing live register restored the expected count of 32. Checking only the
resolved value would miss every duplicate.

[fix]: https://github.com/wevm/zembed/commit/5b4543f68221f836832b742ac6d8f4c0aaa1a93b
