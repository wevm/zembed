# Promise identity in cyclic module evaluation

Two imports reach the same module while its top-level `await` remains pending. A separate
evaluation per import can repeat the body. A single visited bit prevents that repetition
but cannot distinguish a pending evaluation from a failed one.

## A cycle needs a shared outcome

Waiting for every dependency before entering a body deadlocks a cycle. A depth-first walk
distinguishes an edge back into the active cycle from an outstanding dependency outside it.
The cycle root provides a common place to recover the evaluation promise.

When an asynchronous dependency finishes, several parents may become runnable. The evaluator
must preserve their order and propagate rejection to dependants. Returning an equivalent
new promise on a later evaluation would still change observable identity.

This bookkeeping buys repeatable evaluation across calls. A host that accepts only acyclic
synchronous graphs could instead use a single topological order, at the cost of rejecting
both cases that motivate the extra state.

## Evidence

The [model](../tla/) varies ordered imports and bodies that finish, throw or wait on a gate.
The [lab](../../../../tests/labs/modules_lab.zig) checks execution order and promise identity
as well as settlement. A second evaluation after failure distinguishes a stored rejection
from another attempt.

The [historical walk][walk] compared 17,913 edges for the two-module lab with up to two
imports per module. Run `zig build spec lab -Dpackets=modules` with the pinned TLC tools.
Run `zig build jsmod` for [source graphs](../../../../tests/js/modules.txt). Neither finite
corpus proves the [evaluator](../../../../src/modules.js) correct for arbitrary graphs.

[walk]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L187-L197
