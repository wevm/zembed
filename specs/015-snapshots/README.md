# 015. Snapshots

**A snapshot records a stopped JavaScript run so another host can continue it without replay.**

## Motivation

A realm comprises the global object, built-in objects and other state that a run can change.
Saving only the realm loses the position inside a call. Saving only the active calls loses
work that promises schedule for later.

The next host may use different addresses and a different machine word size. The engine
therefore keeps calls in explicit arrays between instructions and represents heap references
as byte offsets. The host supplies storage again on restore.

## Design

### Stop boundary

A **frame** holds one call's instruction position and stack indices. A **handler** records
where control and the stack go on an exception or cleanup. At an instruction boundary these
records replace the need to save the machine stack.

The engine writer requires no active native call, pending collection retry or pending redirect
from a native to JavaScript. The [cell protocol](../018-cells/README.md) adds an outer stop
and a **stage**, the part of the run that must continue after a fuel pause.

Fuel measures remaining work. A pause interrupts execution when an interval runs out of fuel.
A wait instead needs a host reply. Thaw accepts only these combinations:

| Cell phase | Stage | Engine pause kind | Next operation on thaw |
| --- | --- | --- | --- |
| `paused` | `module` or `resolve` | `call` | Continue the call with `proceed`. |
| `paused` | `jobs` | `jobs` | Continue the job queue with `proceed`. |
| `waiting` | `none` | `none` | Settle a pending host call with `resolve`. |
| `done` or `failed` | `none` | `none` | No further execution. |

The cell refuses writes in `idle` and `running`. It clears the last native function as a
collector root and collects if the heap above the realm exceeds 64 KiB. Below or at that
threshold the writer tolerates garbage to avoid a full collection.

### Record layout

The cell prepends ten bytes to the engine record. The slice limits work per scheduling
interval. Fuel and overdraft together account for the budget across intervals.

```text
wire order, increasing byte offset ->

cell only     slice:u64  phase:u8  stage:u8
engine        magic:u32  version:u32  top:u32
              scalars  pause  realm offsets  extra roots  sources
              stack[sp]  frames[fp]  handlers[nh]
              base hash:u64  run count:u32  runs[run count]
              packed length:u32  packed heap[packed length]
trailer       checksum:u64
```

Version `10` uses magic `0x7a6a7372`. The engine writes integers little-endian, values and
floating-point numbers as 64 bits, booleans as one byte and enums as their backing integers.
It writes records in field order without host padding. The heap layout requires a little-endian target.

| Group | Fields in wire order |
| --- | --- |
| Six `u32` words | `sp`, `fp`, `nh` count used entries. `jobs`, `job_head`, `job_len` locate the queue and its pending range. |
| Six 64-bit words | `exception`, `fuel`, `fuel_overdraft`, `now_ms`, `time_origin`, `random_state` |
| Remaining scalars | `exited` byte, then `pending_derived`, `via`, `pinned` as `u32` |
| Pause | Kind byte, then frame floor and result base as `u32` |
| Roots | One `u32` per `Realm` field, then four extra values |
| Sources | Four pairs of name and text. Each byte string starts with its own `u32` length. |

The frame retains its closure, code, instruction offset, return position and pending completion
state. It omits `cached_` fields and `epoch`. Restore starts with empty caches, fresh collector
scratch and fresh regular expression scratch.

### Heap reconstruction

The **base** is the initial realm heap, not the previous snapshot. `pinned` ends the region
where collection preserves offsets. `frozen` ends its immutable prefix. `top` is the first
unused heap offset.

```text
0               frozen                    pinned                      top
| immutable     | mutable, fixed offsets  | allocations after restore |
| reuse base    | apply replacement runs  | decode packed bytes       |
```

The writer scans the mutable base twice, first to count runs and then to write them.
A run joins consecutive 16-byte blocks that differ from the base. Each carries a `u32` byte
offset, a `u32` byte length and replacement bytes.

The suffix uses [shape-delta compression](../016-shape-delta-compression/README.md).
With no base, `pinned` is zero and the packed bytes include the reserved first 16 bytes.
No chain of earlier snapshots participates in restore.

The base hash covers all `pinned` bytes of the original base. The trailer covers the engine
record from magic through packed bytes, excluding the cell prefix. Both use Wyhash with seed
`0x7a6a73`. Neither authenticates the writer.

The destination needs the same initial realm, even for a snapshot that contains no
replacement runs. The record carries the changes and the execution positions separately.

```mermaid
flowchart TD
    A[Initial realm] -->|Matching base hash| H[Rebuild pinned region]
    S[Snapshot] -->|Replacement runs| H
    S -->|Packed suffix| D[Expand new allocations]
    H --> V[Check references and frames]
    D --> V
    S -->|Roots and stack| V
    V -->|Accepted| R[Stopped VM on destination host]
```

### Ownership and failure

The host supplies the original base in the destination and preserves any shared template.
The reader checks the hashes, reconstructs the heap and applies [restore validation](../030-restore-validation/README.md).
It borrows source slices from the record until the host replaces them.

`Cell.thaw` creates a new cell, checks the phase against the engine pause and copies the cell
source. It reinstalls realm and prelude sources, clocks and compiler scratch. The caller can
then release the record. External operations and report buffers do not migrate.

At a wait, `writeWaiting` can rebuild a report of outstanding calls. It runs JavaScript,
so the immediate byte identity check applies before that operation, not after it.

The engine writer reports `WriteFailed` or `OutOfMemory`. A failed write may leave a partial
record. The reader reports `BadSnapshot` or `OutOfMemory` and may alter destination buffers.
The cell maps snapshot failures to `WriteFailed` and decode failures to `OutOfMemory`.

## Laws and invariants

- **Position.** A successful thaw preserves the next instruction or queue position, including pending handlers and the result destination.
- **Accounting.** Saving and restoring do not grant fuel, restart a stage or consume a queued job.
- **Independence.** Two restores may share the immutable base but must not share writable run state.
- **Progress.** Restore consumes a finite record without running JavaScript. Further execution requires budget and the appropriate host action. A wait alone promises no completion.

## Alternatives

| Representation | Work | Storage and dependencies |
| --- | --- | --- |
| Input and reply log | Replay from the beginning on restore | Grows with history and requires every nondeterministic input. |
| Full heap copy | Copy through `top` each way | Includes unchanged realm bytes but needs no base. |
| Changes since last stop | Apply each outstanding change in order | Small incremental writes require retained ancestors or periodic full copies. |
| Changes from the realm | Scan the mutable base and encode the suffix | One base plus one record. Each run costs eight bytes beyond its changed blocks. |

The run cost follows from the two length and position words. A fully changed mutable base
costs more than a direct copy. The format targets repeated reuse of an initial realm.

## Verification

- **Model proofs.** [Lean `Realm.transfer` and `Realm.isolation`](../018-cells/lean/Execution.lean)
  prove offset reads after suffix transfer with a common base and cut. They assume the saved
  suffix and do not check its encoding.
- **Bounded protocol.** The [TLA+ cell model](../018-cells/tla/Cellrun.tla) checks budget, allowed
  stops and stage retention. The [base configuration](../018-cells/tla/cellrun.cfg) uses four
  fuel units, slices of two, one settlement and one crash. It models snapshots at pauses and
  waits, not terminal records.
- **Simulation.** The [shared runner](../../tests/sim/zembed.zig) compares scheduled runs with
  unsliced execution and checks immediate reserialization byte for byte. [Mutations](../../tests/sim/zembed.mutations.json)
  drop overdraft, the job cursor or realm changes. This checks writer output, not canonical
  encoding of every accepted input.
- **Differential execution.** The [workload](../../tests/migration/main.zig) and
  [host comparison](../../tests/migration/check.mjs) exchange `pause`, `capture`, `exchange`,
  `aggregate` and `wait` in both native and WASI directions. Two branches must match the
  uninterrupted report and remaining fuel. This does not test compatibility across versions.

```sh
# Check the offset model, stop protocol, schedules and host exchanges.
zig build proofs -Dlean="$(command -v lean)"
zig build spec lab -Dpackets=cellrun -Dtla2tools="$JAR" -Djava="$(command -v java)"
zig build sim
zig build mutate -Dpackets=sim-zembed
zig build migration
```

### Example: count server errors across replicas

```js
// Each log line holds an HTTP status and a route, such as "503 /cart".
const files = await tools.listLogs({ deploy: 'v42' }) // ['east.log', 'west.log']
const failures = {}
for (const file of files) {
  const log = await tools.readLog({ file })
  for (const line of log.split('\n')) {
    const [status, route] = line.split(' ')
    if (status.startsWith('5')) failures[route] = (failures[route] ?? 0) + 1
  }
}
text(failures)
```

If each replica logs one `503 /cart`, the agent receives `{"/cart":2}`. A worker can resume halfway through a file with the counts intact.

### Example: move a release check from a laptop to a worker

```js
// Pin the build to the commit under review, even if the branch moves.
const sha = await tools.head({ pull: 218 }) // 'a31f07c'
const run = await tools.startBuild({ sha }) // 914
const jobs = await tools.waitForBuild({ run })
text({ sha, failed: jobs.filter(job => job.status === 'failed').map(job => job.name) })
```

The native host saves the cell at `waitForBuild`. A compatible WASI worker supplies the job results for run 914 without starting another build.

## References

- [Record format and heap runs](../../src/snapshot.zig): `write`, `writeRealm`, `readPopulated`
- [Engine records](../../src/vm.zig) and [heap regions](../../src/heap.zig)
- [Cell envelope and ownership](../../src/cell/cell.zig): `snapshot`, `thaw`, `writeWaiting`
- [Stop transitions](../../src/cell/cellrun.zig)

[Specs](../README.md)
