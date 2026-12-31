# Return values across nested iterator cleanup

A function returns from inside two nested iterator loops. Closing the inner iterator can call
JavaScript. Closing the outer iterator can call it again. Both calls need result slots while
the original return value still awaits delivery.

For `return 34`, each iterator's `return()` method supplies a cleanup
object, not the value the caller expects.

```text
Time      Pending value       Temporary result of iterator.return()
  |       -------------       -------------------------------------
  |       [ 34 ]              close inner -> { done: true }
  |          |                               discard object
  |          v
  |       [ 34 ]              close outer -> { done: true }
  |          |                               discard object
  v          v
          write 34 to the original caller's saved result slot

Wrong: reuse the pending slot for the inner call
       [ 34 ] -> [ { done: true } ] -> no 34 left for the caller
```

## Protect the pending return before entering cleanup

A convention that always writes to the current stack top works when a call immediately
returns to its caller. During cleanup the top describes the temporary call. It no longer
identifies the pending completion beneath it.

Zembed records the result position at call entry and preserves the live caller prefix.
The callee reuses the argument region. A separate stack per call would simplify isolation,
but it would also copy arguments and add another region to every suspended activation.

If cleanup throws, the caller may instead enter a handler that reads earlier locals.
An optimization that omits frames must preserve those locals as well as the pending value.

## Evidence

In the [register experiment][record], moving a pending return during iterator close produced
`2` instead of `34`. A simple call with the same return value would never exercise the
overlapping lifetimes.

Run `zig build proofs -Dlean="$(command -v lean)"`. [Window.keep](../../018-cells/lean/Execution.lean)
proves preservation below a supplied limit for a list of intervening calls. It cannot select
the limit for [unwinding](https://github.com/wevm/zembed/blob/v0.46.1/src/run.zig). The [migration workload](https://github.com/wevm/zembed/blob/v0.46.1/tests/migration/main.zig)
also exercises suspended callers across native and WASI execution.

### A cached return address and cached code have different lifetimes

The caller's instruction offset survives collection. The storage containing the instruction
can move. Reloading code, bytecode and constants on every return cost 17.6% of samples in
the predecessor's recursive Fibonacci profile.

One option was to repair every frame's cached offsets during collection. The implementation
instead [checks the collection epoch](https://github.com/wevm/zembed/blob/v0.46.1/src/run.zig#L926-L954) on return. A stale
frame pays for a reload only when execution needs it. Omitting the check broke the program
counter bound in simulation.

The Zjs experiment added 16 bytes per frame slot. Calls took 15.2 then 12.6 ms against
`8c4ad1da`, averaging two interleaved five-round medians. The build also changed branches
and sorting. The profile identifies a cost but cannot assign the entire gain to the cache
(`c4c08d96`, `DECISIONS.md`, lines 271–292).

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L85-L101
