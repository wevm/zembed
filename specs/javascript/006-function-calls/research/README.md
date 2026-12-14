# Return values across nested iterator cleanup

A function returns from inside two nested iterator loops. Closing the inner iterator can call
JavaScript. Closing the outer iterator can call it again. Both calls need result slots while
the original return value still awaits delivery.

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
the limit for [unwinding](../../../../src/run.zig). The [migration workload](../../../../tests/migration/main.zig)
also exercises suspended callers across native and WASI execution.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L85-L101
