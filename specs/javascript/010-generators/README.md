# JS-010. Generators

**A generator owns a suspended function invocation that successive callers can resume with a value, a return or an exception.**

## Motivation

A generator can yield before its caller returns, then resume after that caller disappears.
It must retain local values, partial expressions and the handlers that govern cleanup. It
cannot retain their old stack addresses. Another invocation may occupy those positions.

Suspension also differs from a fuel pause. A yield releases a frame and returns control to
JavaScript. A fuel pause stops the whole interpreter, possibly inside a running generator.
It must not make the generator available for another invocation.

## Design

### Creation and ownership

Calling a generator function enters a [frame](../006-function-calls/README.md) and executes
parameter initialization. An exception here escapes the call itself. At `gen_start`, the
engine creates the generator, saves the frame at the following instruction and returns the
generator without executing the body.

The generator uses the function's `prototype` if it is an object and the realm's generator
prototype otherwise. Its `c` field encodes a state. Its `value` field holds an **activation**,
the heap representation of a suspended frame, or `undefined` when none remains.

| State | `c` | Owner of the next computation |
| --- | ---: | --- |
| Start | 0 | Activation at body entry |
| Yield | 1 | Activation after `yield`, without the outgoing operand |
| Running | 2 | Frame with `flag_generator` and a link back to the generator in `derived` |
| Done | 3 | None |
| Delegating | 4 | Activation at `delegate`, including the inner iterator record and its slot |

### Movable activation

The engine shares the activation format with [promise suspension](../011-promises/README.md).
Let $B$ be the frame base, $E$ the exclusive save bound, $N=E-B$ the saved register
count and $H$ the number of handlers above the frame's entry count.

```text
generator.value -> activation
                   a -> values, 8 bytes each
                        [ closure | code | this | rest | promise or undefined ]
                        [ registers B through E - 1                          ]
                   b -> metadata, 4 bytes each
                        [ resume pc | N | H | 0 ]
                        [ kind | target pc | stack index - B ] x H
```

The program counter `pc` is a byte offset in the saved code. A handler records where
to transfer control and where to place a completion. Only its stack index depends on the
current caller. Saving the difference preserves the order and spacing of nested handlers.

At start, $E$ equals the stack end. For an ordinary yield, $E$ names the outgoing operand.
The caller receives that value, not a reference to the register. On the next normal resume
the incoming value fills the same relative position. Delegation instead saves the full window.

The next caller supplies a new base $B'$, its result position. `resumeFrame` checks for
a spare frame and room for $H$ more handlers. For $S$ fixed slots and maximum temporary
depth $D$, the value array must satisfy:

$$
\mathrm{capacity}-B' > \max(N+64,S+D+16).
$$

The engine adds $B'$ to each saved handler difference. Register $i$ returns to slot
$B'+i$ for $0\le i < N$.

The largest future window matters even when few registers survive suspension. A failed
check raises `RangeError` before installing the frame. On success the engine installs the
new caller's continuation and handler boundary, not the previous caller's.

### Resume and completion

`next`, `return` and `throw` are special call targets. The engine validates the receiver
and rejects a nongenerator or a running generator with `TypeError`. In the table, `x` denotes
the first argument or `undefined`, and a final result means `{ value, done: true }`.

| Prior state | `next(x)` | `return(x)` | `throw(x)` |
| --- | --- | --- | --- |
| Start | Enter the body, ignore `x` | Finish with `x` without entry | Finish and throw `x` without entry |
| Yield | Supply `x` to the expression | Inject a return of `x` | Raise `x` inside the frame |
| Delegating | Forward `next` | Forward `return` | Forward `throw` |
| Done | Final result with `undefined` | Final result with `x` | Throw `x` |

An injected return pushes its value and selects the code's final `ret`. That instruction
reads the actual stack top rather than deriving it from the ordinary path to `ret`.
Iterator closes and `finally` blocks therefore run through the same return machinery as
an explicit return.

A `finally` block can yield again. Its pending completion then occupies saved registers.
Likewise a local catch handler can intercept an injected exception. The resume method
alone does not determine whether the result is final.

An ordinary yield prepares `{ value, done: false }`, saves the frame and only then returns
the result. A normal body return prepares a final result. Completion or an exception that
escapes the body clears the activation and sets Done. Allocation can require an
[instruction retry](../020-instruction-retry/README.md) before result publication.

For a synchronous `next`, the caller owns the active stack space. The generator keeps
only the state it needs between calls.

```mermaid
flowchart TD
    S[Saved start] -->|First next| R[Install frame at caller base]
    R --> B[Execute body]
    B -->|Yield| Y[Save registers and relative handlers]
    Y -->|Yielded value| C[Caller]
    C -->|Next input| R
    B -->|Return or uncaught throw| D[Mark generator complete]
```

### Delegation

`yield*` transfers successive requests to an inner iterator. The **iterator record** holds
the iterator, its captured `next` method and a phase. A neighboring register carries the
incoming argument, then the method result. The record's `b` selects `next` (0), `return`
(1) or `throw` (2).

1. **Call.** `delegate` starts with `next(undefined)`. It uses the captured `next` but
   looks up `return` and `throw` on demand. It marks the record stepping before the call.
2. **Inspect.** The caller resumes at `delegate` in the stepping phase. A nonobject result
   raises `TypeError`. A false `done` saves the record and slot, resets the record to ready
   and yields the inner result object itself.
3. **Resume.** The next request replaces the slot and mode. Execution returns to the same
   instruction in the ready phase, not to the expression after `yield*`.
4. **Finish.** A true `done` supplies `value` as the expression result except in return mode,
   which routes the value to the final `ret`.

A missing `return` sends the supplied value directly to the outer return path. A missing
`throw` raises `TypeError` with the iterator still open for cleanup. A noncallable method
also raises `TypeError`.

### Storage reuse and direct consumption

After resume without handlers, the engine clears the activation's saved registers. The
running frame owns those references. A later ordinary yield with the same register count
and no handlers can overwrite the saved offset and registers. With restored handlers the
engine drops the old activation instead.

`nextFrame` combines the copy and clear for an ordinary suspended yield with no handlers
and sufficient stack space. It cannot serve the initial request, delegation or abrupt
resumes. A failed guard leaves the general method path responsible for the operation.

Native dispatch can omit a fresh result object when the caller's pending iterator operation
consumes it directly. `directYield` requires a stepping record for that generator. This does
not permit replacing an arbitrary delegated result. `advanceGenerator` checks the captured
method and guards the property layout before a direct result read.

The loop decoder can also combine a numeric producer and consumer for recognized bytecode
and live values. It reserves a final exchange for ordinary dispatch to materialize objects.
Neither shortcut changes the activation format.

### Async requests

An async generator adds a first-in, first-out queue of requests in JavaScript. Each request
holds a mode, argument and promise settlement functions. `asyncDrain` starts only the head
and keeps the running flag set while a promise or inner iterator supplies its result.

Internal markers distinguish `await` and async delegation from visible yields. An await
resumes the same request with a value or exception. A visible yield resolves its value
before delivery.

`asyncSettle` removes the head, settles its promise and starts the next request. The host
must run promise jobs for this path to progress.

## Laws and invariants

- **Exclusive execution.** A running frame and a resumable activation never both authorize entry into one generator.
- **Relative handlers.** Every saved handler belongs to the frame. Moving it to another base preserves its register offset and nesting order.
- **Value exchange.** An ordinary yield excludes its outgoing slot from the save. Delegation retains both protocol registers and preserves a nonfinal result's identity.
- **Terminal state.** No method reenters the body after Done. Cleanup can suspend before Done.
- **Conditional progress.** A request needs space, fuel and terminating body segments and cleanup. Async requests also need settlement and job service. No bound forces an iterator to finish.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Private stack per generator | Switch stacks without copying registers | Retain stack capacity per suspended generator and relocate stack references on restore. |
| Heap registers throughout | Suspend by changing the offset and state | Ordinary register access must address heap storage and keep it live throughout execution. |
| Copy at suspension | Reuse the ordinary interpreter and release caller storage | Save and restore each take time proportional to $N + H$. |

The two payloads occupy $8(5+N)+4(4+3H)$ bytes before headers and alignment.
Reuse avoids allocation, not register transfer. This calculation excludes objects reachable
from registers and the async queue. It is not a memory measurement.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Handler relocation | [Lean `Activation.first` and `Activation.move`](../018-cells/lean/Execution.lean) | Proves the initial round trip under handler ownership and repeated rebasing in the model. It proves nothing about the engine's memory or capacity. |
| Exchange cost | [Lean `Trace.exchange`](../018-cells/lean/Execution.lean) | Proves subtraction of producer, consumer and one call cost equals a combined debit. It does not establish decoder guards. |
| Resume modes | [Generator cases](../../../tests/js/generators.js) and [replies](../../../tests/js/generators.out) | `generator-2`, `generator-8`, `generator-10` and `generator-13` cover incoming values, yield during return, reentry and parameter failure. |
| Delegation | [Differential runner](../../../src/apps/conform/jsdiff.blood) | `yield-star-5`, `yield-star-8` and `yield-star-13` cover absent `throw`, nonfinal `return` and result identity. |
| Async delegation | [Async cases](../../../tests/js/async.js) and [replies](../../../tests/js/async.out) | `async-yield-star` checks a throwing `done` getter and iterator cleanup. |
| Portable suspension | [Migration workload](../../../src/apps/cell_snap/exchange.blood) and [comparison](../../../tests/migration/check.mjs) | `counter` retains a handler and `ledger` exchanges values. The comparison checks reports and remaining fuel across native and WASI runs. |

The [test262 runner](../../../src/apps/conform/test262.blood) checks generator prototypes and
synchronous `yield*` accessors. The bounded [job model](../011-promises/README.md)
does not model the generator method table or the async request queue.

```sh
# Check the activation model, recorded replies and cross-host execution.
LEAN="$(command -v lean)" repo run proofs
repo run test:js:cells
repo run test:hosts
repo run test:js -- --only language/expressions/yield/
```

## References

- [Compiler](../../../src/js/compiler/entry.blood) and [dispatch](../../../src/js/run/run.blood): `gen_start`, `yield`, `ret`
- [Generator states](../../../src/js/generator.blood): `start`, `saveYield`, `nextFrame`, `resumeGen`, `complete`
- [Activation storage](../../../src/js/frames.blood): `suspendFrame`, `fits`, `resumeFrame`
- [Iterator protocol](../../../src/js/protocol.blood): `delegate`, `delegateResult`, `directYield`, `advanceGenerator`
- [Loop decoder](../../../src/js/loop/loop.blood): `exchange`, `feedback`
- [Async methods](../../../src/builtins.js): `asyncRequest`, `asyncDrain`, `asyncInner`, `asyncResume`, `asyncSettle`

### Research

[Generator suspension across changes in caller depth](research/README.md)

[Specs](../../README.md)
