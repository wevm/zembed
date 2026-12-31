# JS-017. Embedding

**Embedding binds a virtual machine to host storage and lets the host drive calls and deferred work through explicit results.**

## Motivation

An application may need to limit memory, stop computation or supply time without granting
JavaScript direct access to the operating system. The engine needs space for both live
objects and unfinished calls. Either can grow while the other stays small.

A return to the host has several meanings. A function can finish, throw or stop before
it produces a result. Even a successful return can leave work queued. The interface must
identify which operation, if any, the host can continue.

## Design

### Ownership

The host supplies the `Vm` record and `Buffers`. The record holds slices into the buffers,
not copies of their contents. The host keeps the storage stable and exclusively available
to that machine while it can run. Only immutable template bytes may serve several machines.

| Buffer | Unit | Role |
| --- | --- | --- |
| `memory` | Bytes, start aligned to 16 | Heap for objects, strings and compiled code |
| `template` | Read-only bytes | Optional shared part of a compatible realm image |
| `stack` | `Value` | Arguments, locals and intermediate results |
| `frames` | `Frame` | Active calls and return positions |
| `handlers` | `Handler` | Destinations for exception and cleanup transfers |
| `marks` | `u32` | Collector worklist. Overflow costs rescans rather than lost references. |
| `regexp` | Bytes | Temporary storage for regular expressions |

The host also supplies an allocator for compiler scratch. `compile` stores it in
`compile_gpa`. Later operations, including dynamic function construction, can use it.
The allocator's backing state must outlive those uses. Buffer capacity alone does not
bound the host's total memory cost.

### Establish a realm

`init` installs native functions, evaluates the JavaScript builtins and removes the
private intrinsics binding. Setup can return `OutOfMemory`. A non-value outcome from
the builtin script becomes `BuiltinsFailed`.

`restore` instead installs a [realm image](../029-realm-images/README.md). It can reject
the image with `BadImage` or report `OutOfMemory` if the heap cannot fit. Neither path
resumes a suspended call. A [snapshot](../015-snapshots/README.md) carries that additional
state. A failed initializer need not preserve the previous machine.

The host controls clock callbacks, the fallback time and the pseudorandom state. A
callback belongs to the host process. Restoring data elsewhere cannot transfer the
callback or force its next reading to equal the original host's reading.

### Start a call

`compile` associates source with a numeric identifier. Success yields a
**closure**, a callable object that pairs code with its environment. `evaluate` also
calls it. It supplies the global object as `this` for a script and `undefined` for a
module. A module can return a promise before its work finishes.

`call` accepts a function, receiver and arguments. It saves the current frame count
as the **floor**, the depth at which execution must return to the host. The old stack
top becomes the **base**, the slot that receives the result.

```text
             base          base + 2
               |              |
before entry   | this | func | arguments ... | free space
normal return  | result |                      (before host extraction)
fuel pause     | live call state ...         | + saved floor and base
```

Entry needs strictly more free slots than the two header values plus the arguments.
Insufficient space here or a non-callable target returns `.threw` with `undefined`.
Later [frame checks](../006-function-calls/README.md) can raise a JavaScript exception.
Native functions take a direct invocation path instead of a bytecode frame.

### Keep references valid

A **root** is a location the collector visits to find live values and update references.
A local of the engine is not a root. After collection a surviving object can occupy a different
offset. The host must reload the reference from a root before using it again.

The VM exposes four `extra_roots` slots. The cell layer uses these itself. A direct
host must coordinate slot ownership and clear unneeded references.

`call` roots its operands on the stack. After an entry collection it reloads the target
and receiver from those slots.
The result slot leaves the active stack when the host receives the value.

### Interpret the boundary

`Outcome` separates JavaScript results from engine stops. The tag determines which
payload exists. Only the fuel stop installs a continuation for `proceed`.

| Tag | Meaning |
| --- | --- |
| `.value` | Returned value, including a closure from compilation or a promise from evaluation |
| `.syntax` | Compiler diagnostic with name, message and position information |
| `.threw` | Exception value or host call refusal |
| `.out_of_memory` | Resource failure, including exhaustion of the entry retry |
| `.out_of_fuel` | Suspended call or job execution |
| `.exited` | Explicit exit |

`runJobs` requires no active frame or pause. It returns `vm.Status`, not `Outcome`.
The queue normally drains to `.done`. An individual job can throw without ending the
drain. A repeated request for collection at job entry can return `.threw`.

After a fuel stop, the host supplies fuel and calls `proceed`. A paused call continues
to its saved floor. Another fuel stop records a fresh pause. An exit propagates.

A paused job finishes before the queue drains further. In this path `proceed` maps both
`.done` and `.threw` from the drain to `.value` of `undefined`.

The host chooses when to drain jobs. Once a job pauses, only `proceed` can finish it
before the next job runs.

```mermaid
flowchart TD
    A[Host starts call] --> B[Run to saved floor]
    B -->|Normal return| C[Extract result at base]
    C -->|Host requests checkpoint| J[Drain jobs]
    B -->|Fuel stop| P[Save call continuation]
    P -->|Refuel and proceed| B
    J -->|Fuel stop| Q[Save active job]
    Q -->|Refuel and proceed| K[Finish interrupted job]
    K -->|Normal return| J
```

## Laws and invariants

- **Storage lifetime.** A machine cannot outlive its borrowed storage. Copying the VM record only aliases that storage.
- **Call balance.** A successful bytecode call leaves one result at the saved base before extraction. Extraction restores the old stack top.
- **Resume discipline.** `proceed` requires a recorded pause. Starting another drain cannot substitute for finishing the interrupted job.
- **Progress.** A larger allowance permits more work. It guarantees neither an empty queue nor settlement of a promise that depends on outside input.

## Alternatives

An engine-owned growable stack can reduce unused capacity. Growth can move storage and
requires a policy for allocation failure during execution. Separate host arrays make
limits explicit but cannot lend unused frame capacity to a full value stack.

Stable handles could spare the host from reloading offsets. They require a table and
an extra lookup or a nonmoving heap. Explicit roots keep ordinary values compact and
place lifetime management at the boundary.

An automatic job drain would reduce host calls. It would also make a synchronous result
wait for unrelated jobs. The [cell](../018-cells/README.md) adds a scheduling policy
when the host needs one.

## Verification

| Contract | Evidence | Gap |
| --- | --- | --- |
| Direct embedding | [Evaluation example](../../../src/apps/zembed_cell/server.blood) builds a realm, evaluates a definition and checks the sum of squares through six, `91`. | Does not exercise every buffer limit or allocator lifetime. |
| Job continuation | [Cell simulation](../../../src/apps/js_sim/sim.blood) compares scheduled runs with a reference under collection and fuel changes. | Cell refusals do not establish safe misuse of the lower-level API. |
| Host replacement | [Migration workload](../../../src/apps/cell_snap/exchange.blood) and [comparison](../../../tests/migration/check.mjs) resume selected computations across native and WASI hosts. | Neither test proves arbitrary host callbacks equivalent. |

```sh
# Run both public examples and compare selected continuations.
repo run test:binding:esnext test:hosts sim
```

## References

- [Public surface](../../../src/js/engine/engine.blood): `Buffers`, `runJobs`, `proceed`
- [Execution](../../../src/js/execution.blood): `Outcome`, `compile`, `evaluate`, `call`, `finish`
- [VM state](../../../src/js/vm.blood), [collector roots](../../../src/js/gc/gc.blood) and [job drain](../../../src/js/promise.blood)
- [Promise jobs](../011-promises/README.md) and [fuel](../013-fuel/README.md)

### Research

[The gap between a tool effect and its receipt](research/README.md)

[Specs](../../README.md)
