# JS-000. JavaScript engine

**The engine represents a JavaScript computation as data that a host can stop, move and continue.**

## Motivation

A function can call another function, enter a loop and spend its entire allowance before
either call returns. Waiting for a return gives the host no control over that loop.
Stopping a thread preserves its position but ties the computation to that process.

The host needs both control and a portable record of what remains. The engine must also
run ordinary code cheaply. Writing a checkpoint after every operation would make the
cost of execution depend on the size of the whole live program.

## Design

The [machine](../../core/000-overview/README.md) starts a fresh cell for each `os.js.exec` call.
The cell owns the JavaScript continuation and charges [fuel](../013-fuel/README.md).
The host sets the limit and decides which tools the cell may call. A standalone `Runtime`
can also drive a cell without `Os`.

### Separate the machine from its host

The **host** owns storage and effects. The **virtual machine** (VM) interprets instructions
in that storage. A **realm** supplies the global object and the standard objects and
functions that give JavaScript operations their meaning.

A **cell** adds a protocol around the VM. It runs a module, reports requests for host
work and accepts their results. The engine also supports direct calls without a cell.
The two interfaces differ in who decides when to run deferred work.

```mermaid
flowchart TD
    H[Host] -->|Module, reply or next slice| C[Cell protocol]
    C -->|Requests or final report| H
    C -->|Start or resume| V[JavaScript engine]
    V -->|Value, error or pause| C
    C -->|Save cell and VM| S[Snapshot]
    S -->|Restore| R[Same stop on another host]
```

### Represent the next operation

The [compiler](../003-compiler/README.md) turns source into [bytecode](../004-bytecode/README.md),
a sequence of encoded instructions. Each active call has a **frame** that identifies its
function, instruction position and part of the value stack. The stack is an array in host
memory, separate from the stack the processor uses to run Zig.

An instruction consumes and produces values. The compiler computes the number of operands
at each reachable position. That count locates the top of a [register window](../005-register-stack/README.md)
relative to the frame. The same function can run at different stack positions without
different instructions.

An object can outlive the call that created it. The [heap](../002-heap/README.md) stores
such data in blocks. References use offsets rather than process addresses. Moving the
whole heap preserves those offsets. Moving individual blocks during [collection](../007-garbage-collection/README.md)
requires rewriting references.

### Return control without losing work

**Fuel** counts work in engine units. A **slice** grants part of a budget until the next
return to the host. A pause retains the interrupted computation without unwinding calls.
Some operations charge work without an internal stop, so a slice sets no wall-clock deadline.

A promise represents a result that may arrive later. A **job** is deferred work, such as
continuing a function after `await`. A cell can drain its runnable jobs and still need a
host reply. This wait differs from a pause even when both leave the same module unfinished.

| Cell boundary | What remains | Input that permits progress |
| --- | --- | --- |
| Fuel pause | Interrupted execution | Another slice within the budget |
| Host wait | Outstanding requests and their continuations | Settlement of a pending call |
| Terminal report | Result or failure | No continuation of this run |

The [cell protocol](../018-cells/README.md) decides which boundary applies. A budget
failure ends the run. A pending promise alone supplies neither work nor a host request.

### Separate durable state from acceleration

A [realm image](../029-realm-images/README.md) supplies a starting environment. A
[snapshot](../015-snapshots/README.md) records a particular computation, including active
frames, exception handlers and queued work. The reader needs compatible formats, the
matching base when one was used and enough space to reconstruct the state.

The interpreter can temporarily replace repeated operations with a narrower program.
The replacement must leave ordinary execution able to continue at the correct position
with the correct fuel. [Reconstructive execution](../022-reconstructive-execution/README.md)
uses ordinary execution itself to recover state on selected paths. The reader needs no
saved optimizer or machine code.

## Laws and invariants

- **Location.** A portable continuation cannot depend on an address in the writing process. The receiving host supplies its own buffers and callbacks.
- **Continuation.** Resumption must preserve completed work and pending obligations. It must not restart the module to reach the saved position.
- **Isolation.** Separate restores can share immutable data. Each owns its mutable execution state. Restoring twice does not duplicate or undo the outside world.
- **Progress.** A pause needs fuel and a wait needs input. Neither guarantees termination, even with sufficient memory. Reproducible results require control over external inputs, including time and settlement order.

## Alternatives

| Design | Benefit | Cost under these constraints |
| --- | --- | --- |
| Keep a suspended native thread | Resume locally without encoding frames | Retain process resources and depend on native stack layout. |
| Replay source and recorded inputs | Small initial record for short histories | Repeat prior computation and record every nondeterministic input. Suppress repeated effects. |
| Explicit VM state | Resume in memory or encode only at a chosen boundary | Maintain frames and maps during execution. Pay collection and encoding costs on save. |

A **copy-on-write** mapping lets cells read the same startup pages until one writes.
The operating system then copies the changed page for that cell. This shares initial
data without providing a way to fork an arbitrary running machine.

Three proposed extensions differ from the shipped design:

- **Running images.** A raw memory copy would avoid field encoding but tie the copy to a particular layout. The portable writer records fields instead.
- **Incremental checkpoints.** Changes since the last save could reduce repeated writes. Losing an ancestor would invalidate its descendants. Each current record depends at most on the initial realm.
- **Shared user programs.** A store indexed by program content could share code across cells. It would require an identity and lifetime for each program. A [prepared module](../031-prepared-modules/README.md) belongs to one cell.

## Verification

| Claim | Evidence | Limit |
| --- | --- | --- |
| Fuel slicing | [Lean model](../018-cells/lean/Fuel.lean) and [fuel lab](../../../tests/labs/fuel_lab.zig) | The proof concerns model steps. The finite comparison connects those steps to the protocol, not every instruction. |
| Protocol transitions | [Jobs](../011-promises/README.md), [modules](../012-modules/README.md) and [cells](../018-cells/README.md) | TLA+ checks bounded models. Labs compare implementation transitions on the resulting graphs. |
| Scheduling | [Simulation](../../../tests/sim/zembed.zig) | Three schedules per seed vary slices, collection and restore. Memory exhaustion can exclude comparisons under faults. |
| Portability | [Migration comparison](../../../tests/migration/check.mjs) | Native and WASI processes exchange snapshots in both directions. Two branches resume from the same input. This tests selected workloads, not arbitrary versions. |
| Language results | [Cell runner](../../../tools/jsdiff.zig) and [module runner](../../../tools/jsmod.zig) | Differential checks use recorded replies. Agreement on a corpus does not establish full language conformance. |

```sh
# Compare the hosts and check recorded results and scheduling.
zig build migration jsdiff jsmod sim
# Check the models with the repository toolchain.
zig build proofs -Dlean="$(command -v lean)"
zig build spec lab -Dtla2tools="$JAR" -Djava="$(command -v java)"
```

### Code Mode

Before replacing `djs-embed`, drive the same Nanocode [host events][events] through both
engines. Keep its prelude, tool definitions, approvals and journal in the harness. Compare
observable behavior on native and Wasm. Neither matching final text nor loading a foreign
snapshot establishes compatibility.

| Schedule | Required observation |
| --- | --- |
| Issue concurrent tools, then a [blocking call][calls] | Preserve call IDs, inputs and rejection values. An unrelated promise cannot release the blocked instruction. |
| Queue a result before the blocked reply | Deliver the blocked reply first. Preserve the order of the remaining batch and its promise reactions. |
| Race a timer against tool replies, then restore | Follow [journal order][order], including timers, clock and random samples. Match the race winner and next tool input. |
| Hold, yield, interrupt or exhaust a cell | Match notifications, content, stored values and terminal events. Do not emit prior output after restore. |
| Change one pending call or finish before the journal ends | Report [divergence][replay] before any new dispatch. Never substitute a live result. |

Use the [delivery schedules](../../core/005-store/dst/order.ts) and Nanocode's [cell simulator][sim].
Cut before and after settlement in both transfer directions. Check the remaining budget against
an uninterrupted run of the same engine. The engines need not share fuel units or snapshot formats.

## References

- [Engine boundary](../../../src/zembed.zig), [machine state](../../../src/vm.zig) and [cell driver](../../../src/cell/cell.zig)
- [Embedding](../017-embedding/README.md), [fuel](../013-fuel/README.md) and [shared realms](../008-shared-realms/README.md)

[events]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/code-mode-engine/src/cell.rs#L29-L70
[calls]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/code-mode-engine/src/host.rs#L180-L220
[order]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/code-mode-engine/src/host.rs#L463-L513
[replay]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/code-mode-engine/src/cell.rs#L610-L650
[sim]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/src/cellcalls.rs

### Prior art

[ECMA-262 execution contexts](https://tc39.es/ecma262/#sec-executable-code-and-execution-contexts)
define the state that the engine must preserve when a call suspends.

[Specs](../../README.md)
