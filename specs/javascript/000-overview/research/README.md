# JavaScript must stay portable at every pause

**Keep the next operation in the engine's own data.** A host can then pause a loop, move a
cell to a different architecture or answer a tool call without replaying the script. The cost
is explicit bookkeeping for work a native stack would remember for free.

## Preserve behavior before choosing a representation

The program can observe more than its final output. A getter can run twice, two imports can
lose their shared identity or an optimized loop can spend one extra unit of fuel. All three
can leave a short example's answer unchanged.

Start with the [source grammar](../../003-compiler/research/). Once execution starts, a
[retry after allocation](../../020-instruction-retry/research/) must remember observable work.
An [optimized loop](../../021-loop-specialization/research/) must leave ordinary frame state
where the host can pause. Reject an optimization that needs a private resume protocol.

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
