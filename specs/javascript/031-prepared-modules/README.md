# JS-031. Prepared modules

**A native cell can reuse its own setup for identical module source and language without reusing session input or the effects of user code.**

## Motivation

A [realm image](../029-realm-images/README.md) supplies the initial globals and a compiled
**prelude**, the script that installs the cell interface. Each fresh evaluation still runs
that script and compiles the module. Repeated source can repeat both costs even when
only the host's stored values change.

A compiled function alone does not describe the environment it expects. Its **closure**
pairs code with references to heap data. Those offsets must name the right allocations.
Retaining a live environment instead would let prototype edits, pending calls and output
survive the end of a run.

## Design

### The reusable boundary

A **prepared module** is one private copy of the difference between a cell's initial heap
and its heap just after compilation. It also records the entry points needed to start the
module. It is neither a module graph cache nor a snapshot of a suspended program.

The host's **context** is JSON that carries stored values, remaining storage space and
optional tool descriptions. Preparation ends before the cell reads that JSON. The same
source can therefore run with a different context without changing the cache key.

A **hit** loads a prepared module. A **miss** runs setup and compiles the source. Both
paths charge the same setup cost in **fuel**, the unit of the cell's execution budget.

```mermaid
flowchart TD
    A[Fresh realm] --> B{Reuse decision}
    B -->|Not eligible| C[Set up and compile]
    B -->|Eligible but no usable entry| F[Set up and compile]
    F --> G[Try to save setup]
    B -->|Affordable hit| E[Restore and charge setup]
    C --> H[Apply current context]
    G --> H
    E --> H
    H --> J[Start module and drain jobs]
```

On a miss, `setGlobals` exposes temporary host functions and a 12-element array, the
**slot**. The prelude retains these capabilities and installs `__zc`, the interface for
reports and settlements. `clearGlobals` removes the temporary names. The cell retains
`__zc` and compiles the module without invoking it.

### Admission and lifetime

The cell owns at most one entry. `recycle` restores the [initial realm](../008-shared-realms/README.md)
and starts a fresh clock and random state. Native recycle retains source of at most
16,384 bytes. Wasm recycle drops the source. No entry travels in a snapshot.

`start` selects JavaScript. `startWithLanguage` also accepts TypeScript. Reuse requires
both the same language and identical nonempty source bytes. The same tokens can mean a
comparison in JavaScript and a call with type arguments in TypeScript.

Only native execution with cell-owned storage, no active heap fault injection and the
full initial fuel grant can reuse setup. Caller-supplied blocks and Wasm always take the
ordinary path.

| State before start | Decision | State available for the next recycle |
| --- | --- | --- |
| No eligible repeat | Duplicate the input, then free any old entry and source. Run setup. | New source only |
| Repeat without an entry | Run setup. Attempt capture after successful compilation. | Source and optional entry |
| Repeat with affordable entry | Load the entry instead of setup. | Same source and entry |
| Repeat with excessive saved charge | Discard the entry and run setup. | Source and optional replacement |

Thus a newly opened cell normally compiles twice before its first possible hit on the
third start. The second occurrence demonstrates reuse before capture incurs any cost.
An unsuccessful capture leaves the compiled closure ready for this run.

The native process keeps at most one idle cell for reuse. A waiting cell still owns its
state. Concurrent requests need not reach the same allocation. Closing a cell frees its
entry and source. A thaw restores source for the run, not a prepared entry.

### Representation

Let $F$ end the immutable prefix, $P$ end the initial heap and $T$ end the used heap at
capture. The template holds the original bytes below $P$. Capture requires zero collections
since restore and $T-P \le 65536$. No call frame may remain active.

```text
heap offsets   0               F                          P               T
               | immutable     | mutable initial heap     | appended data |
                               | 1024 | 1024 | ... | tail |
                                  |              |
saved bytes    | changed block 0 | ... | changed block C-1 | appended data |
               0                                      1024*C              end
metadata       offsets[0..C], T, closure, host, slot, origin offset, fuel charge
```

Capture compares blocks of 1024 bytes starting at $F$, not at system page boundaries.
It saves the absolute offsets of differing blocks in ascending order. The last comparison
stops at $P$. A short changed block occupies a full slot but only its valid bytes travel
back into the heap.

For $C$ changed blocks the allocation holds $1024C+(T-P)$ bytes. A seventeenth
changed block disqualifies capture. The payload costs at most 80 KiB per entry, excluding
metadata, allocator rounding and source.

The cell allocates the payload outside the JavaScript heap. Neither user code nor
collection can modify it.

The captured `host` and `slot` are values in the saved heap. A **root** is a reference
the collector retains and updates if an allocation moves. On load these values reoccupy
extra roots 1 and 3. The saved closure likewise names the reconstructed heap, not the
previous run's live objects.

### Load and launch

Load requires a fresh cell with no frames or collections. It copies the appended bytes
back to $[P, T)$, sets the heap top to $T$ and overlays each changed block below $P$.
The original offsets then describe the same graph without a relocation pass.

The heap contains one run-specific value that setup must repair. Capture locates the
`performance.timeOrigin` property by name and numeric value and saves its value offset.
Load writes the current `vm.time_origin` there. The random generator remains in the fresh
machine state, outside the copied bytes.

Capture records the initial
grant minus the fuel left before context setup. Load subtracts exactly this amount after
checking that it fits. Avoiding the prelude's execution does not buy more module work.

Both paths enter `launch` with the module closure. Extra root 2 protects it while the cell
allocates the context string and calls slot element 11. That initializer parses the JSON,
loads the stored values and replaces itself with 1, the first nested call identifier.

Configuration can collect. `launch` rereads the closure from the root and clears the root
before calling the module. The [cell protocol](../018-cells/README.md) partitions the
remaining budget into a slice and reserve only after configuration. User instructions,
settlements and jobs run normally on every hit.

### Refusal and failure

Collection before capture, a missing origin property, an exceeded size bound or a failed
payload allocation declines preparation. None requires recompilation of the current module.
A source-copy failure instead fails the start. The cell needs that source independently
of reuse for diagnostics and function text.

A compilation error follows the ordinary outcome path without capture. A configuration
exception fails the current run after the capture point. The saved entry never includes
the partial effects of parsing that context. A subsequent run still requires recycle.

## Laws and invariants

- **Capture boundary.** Only trusted setup and compilation precede capture. The entry contains no host context, executed user instruction or pending user call.
- **Offset stability.** Loading onto the same restored base reconstructs all saved offsets before any operation that can collect.
- **Fresh inputs.** The current run supplies the clock origin, random state and context. Each successful configuration starts call numbering at 1.
- **Equal charge.** For the same setup work, a hit and a miss enter configuration with equal fuel. The charge applies once, before the first slice.
- **Progress.** The scan advances by 1024 bytes up to $P$ or refuses on overflow. Launch never depends on successful capture. Completion still requires host settlements and progress through pauses.

## Alternatives

| Retained state | Advantage | Cost |
| --- | --- | --- |
| Source only | No extra heap copy | Run the prelude and compiler on every start. |
| Compiled code only | Reuse instructions across environments | Rebuild the prelude and bind constants and references to each fresh heap. |
| Entire prepared heap | One contiguous restore | Save $T$ bytes per entry, including the immutable prefix, and copy unchanged data. |
| Bounded differences | Restore the closure and its environment together | Compare up to $P - F$ bytes on capture and miss on large setups. |

A hit still compares source, restores the realm, copies the payload and processes the
current context. Recycle also keeps 256 KiB rather than 64 KiB warm past the realm on
owned native storage with an entry. This policy does not imply a speedup for every workload.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Language isolation | [Native and Wasm checks](../../../tests/migration/typescript.mjs) | Five native starts with identical bytes switch from JavaScript to TypeScript and back. They report `false`, `false`, `42`, `42`, `false`. |
| Fresh execution | [Simulation `recycledCalls`](../../../src/apps/js_sim/sim.blood) | Four starts each with slice 1 and no slicing check prototype isolation, three settlements per start and equal remaining fuel. Changing stored input from 1 to 9 changes the expected result from 7632 to 7640. |
| Hit path sensitivity | [Cell mutations](../018-cells/dst/mutations.json) and [simulation check](../../../src/apps/js_sim/main.blood) | `stale_context` substitutes empty input specifically on a hit. The simulation must reject that change. |
| Protocol after setup | [Lean fuel model](../018-cells/lean/Fuel.lean) and [TLA+ configuration](../018-cells/tla/cellrun.cfg) | Lean proves slicing equivalence for a common step list. The bounded model checks budget 4, slice 2, at most one settlement and one crash. Neither establishes the saved setup charge. |
| Repeated requests | [Session driver](../../../src/apps/bench/sessions.blood) | `session-warm` checks 100 identical stores. `session-store` and `session-store-long` check counters across 100 and 1,000 starts. Measurements include the process protocol, not just preparation. |

The fixed simulation runs before the seeded schedules. It does not count hits or exhaust
the size boundaries. The mutation checks sensitivity to a wrong context, not every copied
field. Neither the protocol model nor the session timings establish clock repair.

```sh
# Exercise reuse and require the planted context error to fail.
repo run sim
repo mutate tests/sim/js.mutations.json
# Check the downstream fuel model and bounded protocol.
LEAN="$(command -v lean)" repo run proofs
TLA2TOOLS_JAR="$JAR" repo run spec
# Measure repeated modules through the native process.
bench/programs.sh /tmp/programs cells
/tmp/programs/bench cells --zembed /tmp/programs/zembed-cell --filter session-warm --rounds 12
/tmp/programs/bench cells --zembed /tmp/programs/zembed-cell --filter session-store --rounds 12
```

## References

- [Cell setup and reuse](../../../src/cell/cell.blood): `Prepared.capture`, `Prepared.load`, `recycle`, `startWithLanguage`, `launch`
- [Context initializer](../../../src/cell/prelude.js) and [clock initialization](../../../src/js/web.blood)
- [Native process lifetime](../../../src/apps/zembed_cell/main.blood): `fresh`, `retire`
- [Run transitions](../../../src/cell/run_protocol.blood) and [protocol model](../018-cells/tla/Cellrun.tla)

### Research

[Reusing a compiled module when the session store changes](research/README.md)

[Specs](../../README.md)
