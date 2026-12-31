# JS-002. Heap

**The heap stores variable-sized engine data in one host-supplied byte arena with 32-bit offsets and a fixed capacity.**

## Motivation

The engine must address objects, strings and compiled functions without a host allocation
for each one. A snapshot must preserve their links even if the host restores the bytes at
a different address. A shared initial image must use the same links as a private copy.

An offset from a common origin meets those constraints. A separate size on each allocation
lets the collector walk the arena without an index, including blocks no reference reaches.
Keeping all free space at one end makes allocation independent of the number of blocks.

## Design

### Address space

An **arena** is the logical byte range of the heap. A **heap cell** is one allocation in
that range, distinct from the [cell](../018-cells/README.md) that hosts a run. `Heap.init`
requires a 16-byte aligned buffer of at least 256 KiB and at most $2^{32} - 1$ bytes.

Offset zero denotes no cell. The first 16 bytes never contain a cell. `top` starts at 16
and names the first unused byte. The ordinary allocation limit leaves 64 KiB at the end
for error construction.

```text
arena with an initial image, increasing byte offset ->

0      16                frozen          pinned        top       limit       end
| meta | immutable cells | mutable image | new cells   | free    | reserve    |
       <------ fixed offsets -----------><-- movable -->
       <--------------- walk by header.size ---------->
```

An **image** holds the initial realm, the global environment and its built-ins. Restore
sets `pinned` to the image end. **Pinned** cells keep their positions even when mutable.
The **frozen** prefix contains only immutable cells whose references stay within the prefix.

Without an image both bounds start at zero. A zero `frozen` also permits a wholly private
image. The first movable offset is $\max(16,\mathrm{pinned})$. The stack, frames and collector
scratch occupy separate host buffers and do not count toward `top`.

### Storage behind an offset

When a nonempty template supplies the image, `Heap.bind` requires its length to equal
`pinned` and cover at least 16 bytes. The first little-endian `u32` gives `frozen`.
A cut beyond `pinned` or off a 16-byte boundary returns `BadImage`.

On Linux, reads use the arena directly. The cell host can map the stored image privately
so writes copy pages only when necessary. Restore can also copy image bytes into the arena.
Other targets with a bound template read below `frozen` from that template at the same offset.

The host must keep both backing ranges valid while the engine uses them. A pointer or slice
from a heap accessor borrows the current storage. Allocation does not move existing cells,
but [collection](../007-garbage-collection/README.md) can invalidate both a borrow and its offset.

### Cell layout

Every cell begins with a 16-byte `Header`. The total `size` includes this header, the
payload and enough trailing padding to reach a multiple of 16 bytes.

```text
byte   0       1       2       3       4           8           12          16
       +-------+-------+-------+-------+-----------+-----------+-----------+
       | kind  | flags | mark  | pad   | size      | forward   | len       | payload ...
       +-------+-------+-------+-------+-----------+-----------+-----------+
         u8      u8      u8      u8      u32         u32         u32
```

`mark` records traversal state and `forward` records a destination during collection.
`flags`, `pad` and `len` depend on the kind. In particular `pad` can encode a BigInt sign.
Only `size` determines the next cell start.

| Kind | Layout and interpretation |
| --- | --- |
| 1, string | `len` code units, one byte each or two with `wide`. Symbol flags qualify the text. |
| 2, object | A 64-byte base record including the header. The class selects the meanings of its fields. Inline properties can extend it. |
| 3, raw | `flags` selects bytes, [values](../001-values/README.md) or property records. `len` can record used bytes, not capacity. |
| 4, code | An 80-byte function record including the header, with offsets to bytecode, constants, captures, source information and names. |

`raw(T, at)` exposes $\lfloor(\mathrm{size}-16)/\mathrm{sizeof}(T)\rfloor$ entries, including space gained
by rounding. The caller supplies the element type and logical length. The collector uses
the stored raw kind, not `T`, to distinguish references from uninterpreted bytes.

### Inline property storage

A property record holds a four-byte key offset, four bytes of flags and one eight-byte
value. The property accessor starts 16 bytes past `props`, normally the offset of a raw
cell. A plain object can use that same arithmetic without allocating a second cell.

```text
relative to object start A
0            16                 32               48                   64
| header     | common fields    | cap, a, b, c   | value, d, padding  | ordinary
| header     | common fields    | cap, a, b, c   | property 0         | ... inline
                                ^ props = A + 32 ^ entries = props + 16
```

For an inline capacity $C$ from one through eight, the object occupies $48+16C$
bytes. $A + 32$ is an interior marker, not a cell reference. The collector visits `count`
entries directly and rebuilds the marker from the object's destination.

On growth, `setOwn` allocates a raw table with capacity $\max(4,2C)$ and copies the used
entries. It resets the overlapping ordinary fields before installing the external table.
The original allocation keeps its size. Failure to allocate leaves the old table intact.

### Allocation and exhaustion

The allocation limit excludes the emergency reserve. An ordinary request can fail even
when the arena still has unused bytes.

```mermaid
flowchart TD
    A[Payload plus header] --> B[Round up to a 16-byte boundary]
    B --> C{Fits the limit?}
    C -->|Yes| D[Advance top and initialize the cell]
    D --> E[Return the old top as its offset]
    C -->|No| F[Leave top unchanged]
    F --> G[Report NeedGc to the caller]
```

For $P$ payload bytes, `allocate` computes $N = 16\lceil(16+P)/16\rceil$ in 64 bits.
If $\mathrm{top}+N > \mathrm{limit}$, it returns `NeedGc` without advancing `top`. Equality fits.
Otherwise ordinary allocation claims $[\mathrm{top},\mathrm{top}+N)$ and returns the old `top`.

`alloc` clears the entire extent before writing kind and size. `stringBuffer` clears only
the header and padding. Its caller must fill every unit before another allocation or a
point where collection can run. This prevents snapshots from exposing stale payload bytes.

`claimNarrow` instead adopts text already written 16 bytes beyond `top`. The caller must
establish that the rounded extent fits and that no allocation intervened. The operation
writes the header and clears padding without a second copy or a fallible capacity check.

On native targets an optional callback can prepare pages ahead of writes. When allocation
crosses `populated`, the heap requests bytes through the next 64 KiB boundary, capped at
the buffer end. This changes neither capacity nor the allocation limit. WebAssembly omits
the callback.

`NeedGc` returns control to a caller that can expose all live references. The interpreter
collects and retries an interrupted instruction. On a second failure it opens the reserve
to construct an `InternalError`, falls back to the realm's existing error if necessary,
then restores the ordinary limit.

This retry policy belongs to the caller. `compile` permits two compiler attempts on heap
exhaustion but reports `out_of_memory` after a failed closure allocation and collection.
Compiler scratch exhaustion also returns `out_of_memory` without a heap retry.

## Laws and invariants

- **Partition.** Starting at 16 and adding each positive aligned `size` reaches `top` exactly. The unused tail need not end on a cell boundary.
- **Address independence.** Changing the backing address alone changes no offset. No write may target the frozen prefix.
- **Allocation stability.** A successful ordinary allocation extends the walk by one cell. A refusal adds none and moves no existing cell.
- **Interpretation.** Every reference-bearing payload must announce its layout through the header or its owning object. An inline marker must move with its owner.
- **Progress.** With a returning page callback, allocation terminates after bounded initialization or refusal. Collection cannot guarantee that the next request fits.

## Alternatives

| Storage | Benefit | Cost |
| --- | --- | --- |
| Host pointers and separate allocations | Stable addresses while allocations live | Restore needs a relocation map. Allocator metadata and fragmentation count against the memory budget. |
| Offset arena with free lists | Reuses holes without moving survivors | Search or size classes add work and metadata. Free bytes may not form a large enough block. |
| Offset arena with a single frontier | Constant work to locate space and one contiguous free range | Reclaiming interior gaps moves cells and requires reference updates. |

The header and alignment cost 16 to 31 bytes beyond a requested payload. Clearing a fresh
cell costs work proportional to its extent. An inline table saves 32 bytes against a
64-byte object plus an equal-capacity raw table, but growth strands its extra inline space.

## Verification

| Claim | Evidence and limits |
| --- | --- |
| Layout sizes | [Compile-time assertions](../../../src/js/heap.blood) check `Header`, `Object`, `Prop`, `Code` and the inline start. They do not check each allocation site. |
| Split storage | [Lean `Realm`](../018-cells/lean/Execution.lean) proves isolation, immutable reads, transfer and the first private byte for a common base and cut. It does not model page mappings. |
| Walk and bounds | The [snapshot corpus](../../../src/apps/js_sim/thaw.blood) puts `pinned` inside a cell and overruns inline and external tables. Each read must return `BadSnapshot`. |
| Refusal and retry | The [simulation](../../../src/apps/js_sim/sim.blood) varies capacity and injects `NeedGc` despite spare space. `retryClassCall` forces a failure during error construction. |
| Relocation across hosts | The [migration workload](../../../src/apps/cell_snap/exchange.blood) retains a mutable object across a pause. The [comparison](../../../tests/migration/check.mjs) checks reports and fuel after native and WASI restores. |

The [memory workloads](../../../src/apps/bench/tables.blood) retain 1,000 to 100,000 objects. The
[16-round Linux x86-64 measurements](../../../bench/README.md) report median peak resident
memory of 2.29 and 11.51 MiB at those endpoints. These process figures include more than
the heap and do not isolate inline storage savings.

The simulation caps injected refusals at 1,024 per run and suppresses them during retry.
It skips equality for small-heap or injected schedules when either report indicates memory
exhaustion. No bounded TLA+ model checks the allocator or all boundary sizes.

```sh
# Check the split model, heap corpus, schedules and host transfer.
LEAN="$(command -v lean)" repo run proofs
repo run test:blood
repo run sim
repo run test:hosts
# Measure the current workloads, not just the arena.
repo run test:benchmarks
```

## References

- [Arena and cell types](../../../src/js/heap.blood): `Heap.init`, `bind`, `region`, `allocate`, `raw`
- [Object storage](../../../src/js/vm.blood): `newPlainObject`, `props`, `setOwn`
- [Image restore](../../../src/js/engine/engine.blood), [compilation](../../../src/js/execution.blood) and [instruction retry](../../../src/js/run/run.blood)
- [Cell memory policy](../../../src/cell/cell.blood): `Layout.plan`, `mapRealm`, `startPopulating`
- [Image partition and cell traversal](../../../src/js/gc/gc.blood): `partitionImage`, `fields`, `inlineProps`

### Research

[Heap capacity and resident memory under allocation churn](research/README.md)

[Specs](../../README.md)
