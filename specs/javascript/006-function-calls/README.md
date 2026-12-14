# JS-006. Function calls

**A call assigns a receiver, arguments and a result position to a computation that can outlive the interpreter invocation that starts it.**

## Motivation

A JavaScript function can call another function, stop on fuel and resume in a different
process. A machine return address cannot identify where to continue. The engine needs a
return address in the program and a destination in the caller's values.

The caller already holds the arguments in order. Copying them all into a second region
would make the cost of entry depend on the number supplied, even when the function ignores
most of them. Reuse must still preserve the original operands until entry can succeed.

## Design

### Two parts of a return address

A **closure** pairs function code with the bindings it captures. A **frame** describes one
active invocation. The virtual machine keeps frames and values in separate host arrays.
`fp` counts frames and `sp` marks the exclusive end of the active value range.

The program counter `pc` names a byte offset in a frame's code. On entry the caller records
its continuation in its own `pc`. The callee records the caller's result index in `ret_sp`.
This split lets the same code return to callers with different operand layouts.

```text
Direct call with A arguments, increasing stack index ->

                        F              B = F + 1          B + A
                        |              |                  |
ordinary   [ prefix    ][ function    ][ arguments        )
method     [ prefix ][R][ function    ][ arguments        )
                     ^  ^
                     |  ordinary result
                     method result, replacing receiver R

entered    caller: pc = continuation
           callee: pc = 0, base = B, ret_sp = result index
returned   [ prefix ][ result ]  sp = ret_sp + 1
```

The receiver supplies `this`. An ordinary call supplies `undefined`. A function with
`code_sloppy_this` substitutes the global object for a nullish receiver and wraps other
primitive receivers in objects. The internal marker for uninitialized `this` bypasses this rule.

### Entry

The call instruction encodes a count in one byte or takes a list for spread arguments.
`callSpread` expands the list in place after a capacity check. `call` rejects a noncallable
value with `TypeError` and selects the implementation from the callable object's class.

For a closure, `enter` prepares a frame in this order:

1. **Check capacity.** Let $B$ be the argument base, $S$ the fixed slot count and $D$ the maximum temporary depth.
   Entry requires a free frame and $B+S+D+16 < \mathrm{capacity}$ in the value array.
   Failure raises `RangeError`.
2. **Prepare values.** Bind `this`, copy the rest suffix if present and construct `arguments`
   if the code requests it. An async function also needs its result promise before entry.
3. **Establish the window.** Keep arguments in place. From the supplied count to `nslots`,
   fill missing parameters with `undefined` and remaining slots with the uninitialized marker.
   Set `sp` to $B+S$. Surplus arguments do not extend this bound.
4. **Publish the frame.** Store closure and code offsets, receiver, auxiliary values, flags
   and the current count of exception handlers. Increment `fp`. The caller can now advance.

The saved handler count separates this invocation's cleanup obligations from its caller's.
Frame flags describe how to deliver a result. They do not change the callee's register numbers.

For an ordinary bytecode return, the two saved positions meet again only after the
callee finishes. A fuel stop preserves both positions.

```mermaid
flowchart TD
    A[Caller frame] -->|Save next instruction| P[Continuation]
    B[Callee frame] -->|Save result slot| S[Destination on value stack]
    B -->|Normal return| V[Returned value]
    S --> W[Replace call operands with one value]
    V --> W
    W --> R[Resume caller]
    P --> R
```

### Other call paths

A **native** implements an operation in Zig. A native that requires JavaScript transfers
control to a frame rather than keeping a Zig callback on the stack. The dispatch paths
agree on where the caller continues, not on how they arrange the inputs.

| Path | Transfer |
| --- | --- |
| Plain native | Produce a result immediately or redirect to a JavaScript implementation. |
| `call`, `apply`, bound function | Rewrite the operands to receiver, target and arguments. Bound arguments precede the supplied list. Dispatch the target. |
| Callable proxy | Copy arguments to an array and invoke `proxyCall` or `proxyConstruct` in JavaScript. |
| Accessor or iterator method | `invoke` stages at most four arguments at the result position. Its bound-function loop permits 64 wrappers and four combined arguments. |
| Generator method | Restore a [generator](../010-generators/README.md) above the caller or answer from its terminal state. |

The redirect path limits the combined count to 65,535. This is not the direct instruction's
encoding limit. It saves up to 260 original values locally and larger ranges in the heap.
On a request for collection or conversion, `callRewritten` restores the saved operands and `sp`.

Native fast dispatch can enter simple closures directly. It excludes classes, generators,
async functions and functions that require rest, `arguments` or special receiver binding.

A recognized numeric entry test can return a parameter without pushing a frame if the
capacity and fuel checks pass. A miss returns to ordinary dispatch or enters the body.

### Construction

`new_target` identifies the constructor whose prototype supplies the new object's parent.
For a base constructor, `construct` allocates the receiver before entry, with the realm's
object prototype as fallback. A field initializer can run in a separate frame whose result
the engine discards.

A derived constructor starts with uninitialized `this`. An object return wins in either
kind of constructor. Otherwise a base constructor returns its receiver. A derived constructor
rejects a non-`undefined` primitive with `TypeError` and an uninitialized receiver with
`ReferenceError` on the `undefined` path.

Calling a class without `new` enters a frame for the error trace, not to execute the body.
If error allocation needs collection, `call` retracts that frame and restores the caller's
instruction and operand end before [retry](../020-instruction-retry/README.md).

### Completion and the host boundary

A **completion** pairs a control transfer with its value. `doReturn` searches inward to
outward for iterator cleanup or `finally`, skipping catch handlers. An iterator close can
call a method above the live values and resume at the same return instruction.

A `finally` handler receives the payload and a numeric tag, 2 for return or 1 for throw.
On a throw, `unwind` also considers catch handlers. During exceptional iterator cleanup the
original exception takes precedence over a second exception from the close method.

`finishFrame` restores the handler count and `sp = ret_sp`, then pops the frame. Ordinary
results occupy that slot. Jobs and discard calls leave no result. An initial async call
delivers its promise, not the body's value. A resumed async frame delivers no second result.

The host's `call` records a **floor**, the frame count before entry, and the old stack end.
It stages receiver, function and arguments. Insufficient staging space or a noncallable target
returns `.threw` with `undefined`. A direct native runs without a bytecode continuation.

For bytecode, `run` stops at the floor. An escaping exception reports `.threw`. The realm's
exit marker bypasses handlers and reports `.exited`. Fuel exhaustion preserves floor and
stack base in the paused call. `proceed` continues that call instead of entering it again.

## Laws and invariants

- **Caller isolation.** A frame may replace the call operands, never the live prefix below `ret_sp`.
- **Continuation ownership.** The caller supplies the next instruction. The callee supplies the result position and delivery mode.
- **Entry failure.** A retry must find the operands of the interrupted operation, not those of a partially rewritten call.
- **Handler ownership.** Popping a frame restores its saved handler count before control reaches the caller.
- **Conditional progress.** With space, fuel and terminating callees and cleanup, each ordinary call returns or transfers control through an exception or exit. Fuel alone cannot guarantee termination.

## Alternatives

| Representation | Benefit | Cost |
| --- | --- | --- |
| Machine calls | Hardware return and local storage | Each suspended call needs a portable reconstruction of machine state. Recursion consumes host stack. |
| Heap frame per call | Direct retention of a suspended activation | Allocation and tracing per call, plus argument copies unless caller and frame share storage. |
| Separate frame and value arrays | Constant-size frame push and no positional copy on direct entry | Fixed capacity, explicit continuations and rollback for destructive argument rewrites. |

For $A$ supplied arguments and $S$ fixed slots, direct entry fills $\max(S-A,0)$ slots.
Rest and `arguments` can each add a linear copy. These counts exclude parameter code and
collection. They do not measure the speed of any dispatch path.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Live prefix | [Lean `Window.keep`](../018-cells/lean/Execution.lean) | Proves preservation below a chosen limit across nested closes, not the interpreter's choice of limit. |
| Argument rewrite | [Builtin cases](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `call-many-arguments` exercises a 3,000-element list, binding, spread, `apply` and construction. |
| Guard fallback | [Basic cases](../../../tests/js/basics.js) and [replies](../../../tests/js/basics.out) | `register-leaf-guards` changes the selected parameter and installs a getter. |
| Constructor error | [Class cases](../../../tests/js/classes.js) and [simulation](../../../tests/sim/zembed.zig) | `class-call-without-new` checks the diagnostic. `retryClassCall` forces collection. The [mutation](../../../tests/sim/zembed_run.mutations.json) removes rollback. |
| Paused caller | [Migration workload](../../../tests/migration/main.zig) and [comparison](../../../tests/migration/check.mjs) | Compares reports and fuel across native and WASI restores with a live left operand. |

The [differential runner](../../../tools/jsdiff.zig) compares recorded replies, not frame
contents. No bounded state model checks all call rewrites or combinations of delivery flags.

```sh
# Compare calls, exercise retries and check the prefix model.
zig build jsdiff -Djscase=call-many-arguments
zig build jsdiff -Djscase=register-leaf-guards
zig build jsdiff -Djscase=class-call-without-new
zig build sim -Dseed=7
zig build migration
zig build proofs -Dlean="$(command -v lean)"
```

## References

- [Register stack](../005-register-stack/README.md) and [frame fields](../../../src/vm.zig): `Frame`, `Paused`
- [Interpreter](../../../src/run.zig): `call`, `construct`, `invoke`, `enter`, `doReturn`, `unwind`
- [Native dispatch](../../../src/builtins.zig): `callNative`, `redirect`, `save`, `callRewritten`
- [Host entry and completion](../../../src/execution.zig): `call`, `finish`. [Resume](../../../src/zembed.zig): `proceed`

### Research

[Return values across nested iterator cleanup](research/README.md)

[Specs](../../README.md)
