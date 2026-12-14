# An await can repeat observable work on retry

**Resume after the last observable step, even inside one instruction.** An allocation
failure may require collection before an instruction can finish. Restarting the instruction
works for local arithmetic. It can repeat user code when the instruction schedules a callback.

For `await`, save the adopted promise in a live register before suspension can fail. The
collector already preserves that register. Undoing a queued job instead would require finding
it after possible queue compaction. The register adds no allocation.

This choice depends on having a value that captures the completed step. It cannot settle an
external operation whose result never reached the engine.

## Evidence

The [Await operation](https://tc39.es/ecma262/#await) can adopt an object with a user-defined
`then`. Repeating adoption can enqueue the same callback twice.

Run `zig build sim`. The [retryAwait case](../../../../tests/sim/zembed.zig#L267-L282)
awaits one thenable 32 times. Each callback increments a counter before resolving. The
[allocation schedule](../../../../src/heap.zig#L351-L365) uses seed 1993, a threshold of
512 out of 4,096 and at most 64 injections.

The [earlier implementation][fix] could call `then` twice for one await. Keeping the adopted
promise in the existing live register restored the expected count of 32. Checking only the
resolved value would miss every duplicate.

[fix]: https://github.com/wevm/zembed/commit/5b4543f68221f836832b742ac6d8f4c0aaa1a93b
