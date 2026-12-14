# Portable JavaScript continuations at fuel stops and tool calls

A host stops a JavaScript cell halfway through a loop or while it awaits a tool. What must
travel with the cell so another host can continue without repeating a getter or a tool call?

## The next instruction is only part of the continuation

The engine stores call frames, pending jobs and fuel counters in its own buffers. A native
stack would track calls implicitly, but a Wasm host cannot resume another machine's stack.
At a supported stop, the buffers describe the work that remains.

The [source grammar](../../003-compiler/research/) determines which operations the script
requests. A [retry after allocation failure](../../020-instruction-retry/research/) must skip
effects that already ran. An [optimized loop](../../021-loop-specialization/research/) must
charge the same fuel as ordinary execution. Final output alone can miss violations of both rules.

## Match each representation to its lifetime

A [session](../../018-cells/research/) preserves bindings across scripts. A snapshot also
preserves the unfinished computation. Neither records the outcome of an outside effect unless
the host supplies it. That distinction determines which state crosses a machine boundary.

The [initial realm](../../029-realm-images/research/) can afford expensive work at build time.
A [snapshot](../../015-snapshots/research/) competes with execution for latency. A single
encoding would simplify tooling but force both paths to pay for the same compromises.

The heap faces the same tradeoff. [Retained objects](../../007-garbage-collection/research/)
need capacity to grow. Short-lived buffers need timely reuse. [Sparse arrays](../../023-arrays-and-collections/research/)
need storage proportional to the values present, even when the logical length is large.

## Evidence

- [Language and library conformance](evidence/conformance.md) separates the pinned Test262 selection from Web and Node behavior. A change in coverage can change a pass rate without fixing the engine.
- [Performance controls](evidence/measurement.md) separate repeat calls from startup and peak memory. A deliberately slower snapshot writer checks whether the comparison catches a local regression.
