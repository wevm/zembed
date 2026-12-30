# JS-007. Garbage collection

**The collector traces reachable heap cells, rewrites their references and slides movable survivors together in allocation order without allocating scratch space.**

## Motivation

The [heap](../002-heap/README.md) allocates from one contiguous free tail. Releasing
scattered blocks would leave space the allocator cannot use. A second arena could hold
the survivors, but the host would need to reserve enough space for two copies.

The collector instead moves cells within the same arena. This requires every live
reference to have a known location when movement starts. A paused caller, a suspended
generator and an instruction about to retry can all need values absent from the next
instruction's explicit inputs.

## Design

### Collection points

A **safepoint** is a boundary where execution can stop with every required reference
accessible to the collector. A **root** is a location outside heap cells from which the
collector starts tracing. Native pointers into movable storage cannot survive a collection.

Allocation returns `NeedGc` rather than moving cells underneath an operation. On the first
such failure the interpreter collects, restores the attempt's fuel accounting and retries
the instruction. A second refusal takes the memory error path. The collector itself neither
replays instructions nor promises free space.

The threaded interpreter can also leave dispatch at an unconditional backward jump when
$\mathrm{top}-\mathrm{pinned} > \mathrm{collect\_after}$. This is a scheduling threshold, not a limit. It starts at
896 KiB. Some bulk operations raise it to account for large allocations.

Let $B$ and $K$ count bytes above `pinned` before and after collection. The next threshold
is $K+\max(896\cdot1024,G)$ bytes. All additions and multiplications saturate at the
largest `u32`. The growth allowance depends on how much space the collector reclaimed:

$$
G=\begin{cases}
4K & K>B-\lfloor B/5\rfloor \\
K+\lfloor K/4\rfloor & \text{otherwise.}
\end{cases}
$$

High survival postpones another expensive walk. The smaller allowance covers one
replacement plus temporaries.

When both heap use above the realm and the requested capacity reach 896 KiB, a
[buffer constructor](../../../src/typed.zig) checks their sum. If it exceeds the threshold,
the constructor requests collection before allocation. The retry checks only the hard limit.

After allocation, a constructor with at least 896 KiB of capacity leaves at least
896 KiB of headroom under the soft threshold. This avoids a walk at the next loop edge
while both the old and new buffers remain live.

The cell host has a separate snapshot rule. At a permitted stop it clears `current_native`
because no native call remains active. It collects before writing if $\mathrm{top} - \mathrm{pinned}$ exceeds
64 KiB. Smaller snapshots can include garbage.

### Root selection

The collector visits the same root locations first to find live cells and later to install
their new offsets. A bare offset of zero contributes no edge. Only the four reference tags
in a [value](../001-values/README.md) contribute edges.

| Source | Locations |
| --- | --- |
| Value stack | Every slot below `sp` after local pruning |
| Frames below `fp` | Closure, code, receiver, rest arguments, arguments object, new target, promise and derived constructor state |
| Realm | Every field of the realm record |
| Other engine state | Job queue, pending derived state, exception, current native and all `extra_roots` |

The [register stack](../005-register-stack/README.md) bounds the slots in a frame, but a
local may hold a reference that no future instruction reads. **Liveness** asks whether a
path can read the current value before replacing it. Pruning replaces dead local references
with `undefined` before tracing.

The pass never prunes expression temporaries. They may hold an interrupted operation's
inputs or a pending return or exception. It also excludes boxes, the objects through which
closures access captured variables without a direct local read, and leaves immediates alone.

### Local analysis

For $L$ bytes of bytecode, `prune` borrows $2L$ spare `u32` words from the mark buffer.
One half stores instruction offsets in order. The other stores a mask per byte offset,
one bit per local in the current group of at most 32 slots.

The pass starts masks at zero and visits instructions backwards. At each instruction it
unions the masks of possible ordinary successors, removes slots overwritten there and adds
slots read there. It omits fallthrough after unconditional jumps, returns and throws.

Implicit transfers can bypass writes. The pass accumulates a separate union of target masks
for `try_begin`, `try_finally` and `push_resume` across the function. The keep mask combines
that union with the mask at the saved instruction, even outside the apparent protected range.

| Condition | Result |
| --- | --- |
| Fewer than $2L$ words, resume offset outside the stream or too few slots | Keep all locals. |
| No candidate references in a group | Skip that group. |
| A full backwards sweep changes no mask | Clear candidates outside the keep mask. |
| No stable result within 32 sweeps | Keep the entire group. |

Active frames borrow the buffer before root traversal. A suspended activation holds its
saved slots and resume offset in heap cells. Marking prunes those slots before following
their storage, using only the buffer beyond the current mark stack.

### Strong reachability

A **strong edge** retains its target whenever the source survives. Marking follows strong
edges from roots. The frozen prefix forms a closed graph with stable offsets, so marking
stops there without writing its headers. Mutable pinned cells still require tracing.

```text
the mark buffer during one collection, W = heap bytes / 512 + 1 words each

| bitmap: 1 bit per 16 bytes | table: pending bits, then offsets | stack |
  set over every 16 bytes      a bit per cell marked on a full      the
  of each marked cell          stack, until marking ends            rest
```

The first visit sets the bits of every 16 bytes the cell spans, read from its header,
and pushes its offset onto the mark stack unless the cell holds no reference. Later visits
do nothing, even around cycles. Draining pops offsets and visits outgoing fields. Marking
writes no header.

If the stack fills, discovery still sets the cell's bits, and sets the bit of its start
in the table words, which serve as a pending bitmap until marking ends. After draining,
the collector traces each pending cell and clears its bit. It drains and repeats on
further overflow.

One field visitor serves marking, offset updates and structural checks. The header kind
and object class decide which words are offsets, which are tagged values and which carry
no references.

| Storage | Traversal |
| --- | --- |
| String or raw bytes | No outgoing references. |
| Raw values or properties | Visit the full capacity, including property keys and values, unless the owner handles marking specially. |
| Code | Follow bytecode, constants, captures, lines, name, slot names and optional source text. |
| Ordinary object | Follow prototype, property storage, value and class-specific fields. An iterator's `b` needs the `b_cell` flag to denote a reference. |
| Inline property table | Visit only the used entries in the object. Recompute its interior marker instead of tracing it. |

An array owns its elements cell. Marking marks that cell without queuing it, writes holes
into slots at or above the logical length and visits only the prefix. Otherwise a shortened
array could retain removed elements through spare capacity.

Marking traces an element with an inline property table at once, without queuing it: its
prototype, then its used entries.

### Conditional reachability

A weak entry can expose a value that makes another key live. The collector finishes
that chain before it decides which entries to clear.

```mermaid
flowchart TD
    A[Roots] --> B[Trace strong links]
    B --> C{New weak-map value?}
    C -->|Yes, trace its links| B
    C -->|No| D[Clear dead weak entries]
    D --> E[Assign destinations to survivors]
    E --> F[Rewrite roots]
    F --> G[Rewrite fields and slide movable cells together]
```

An **ephemeron** is an entry that retains its value only when both its table and its key
are reachable. A value that points back to its own key cannot keep the pair alive
by that path alone.

1. **Discover tables.** Marking links reachable WeakMaps and WeakSets through field `d`. It marks their entry storage without queuing it or following the pairs.
2. **Propagate.** For each nondeleted pair whose object or symbol key is frozen or marked, mark the value. Drain the newly discovered strong edges.
3. **Repeat.** A value can expose another key or another table. Repeat until a pass discovers no new cell.
4. **Clear.** Pack surviving pairs at the front, reset the used and live counts, clear the vacated slots and remove the temporary links.

This rule does not apply to `WeakRef`. Its ordinary value field retains the target strongly.
`FinalizationRegistry.prototype.register` checks arguments but stores no registration. `unregister`
returns false for a valid token. Collection schedules no cleanup callback.

### Ordered collections

Maps and Sets preserve insertion order. Deletion leaves a hole where an iterator may still
have a position. The collector selects a table for packing when it has at least 16 holes
and at least as many holes as live entries.

Before moving any entry, the collector visits live built-in iterators over those tables.
Each new position equals the number of surviving entries strictly before its old position.
Packing then preserves the order of the remaining pairs and clears the vacated tail.

Packing reuses capacity rather than shrinking the backing cell. Separately, the collector
discards hash indexes because object and symbol hashes can depend on offsets. A later
lookup can rebuild an index from the surviving keys.

### Relocation

A **forwarding offset** is a cell's destination after collection. Let $M=\max(16,\mathrm{pinned})$.
For each live movable cell, the destination is $M$ plus the sizes of all earlier live
movable cells. No destination exceeds its source. Because the bitmap covers every 16
bytes of each live cell, those sizes are 16 times a count of set bits.

```text
                              M                             old top
before  | frozen | pinned     | live A | dead | live B | dead |
after   | frozen | pinned     | live A | live B | free ...
                                                new top
```

1. **Assign.** For each bitmap word from $M$ on, record in the table the destination of its first 16 bytes: $M$ plus 16 times the set bits before it, less 16 for each live granule below $M$ in $M$'s own word. A cell's destination is its word's entry plus 16 times the set bits before it in that word. Cells below $M$ and frozen cells keep their offsets.
2. **Rewrite roots.** Replace each root reference with its destination, preserving value tags.
3. **Rewrite and slide.** Visit the live mutable cells in address order. Rewrite each cell's fields through the table, which reads only the cell and the table. Then copy each run of adjacent live movable cells toward lower addresses with one overlap-safe move, and set `top` to the end of the last survivor.

The third step reads no dead cell above $M$: the bitmap leads it from one live cell to the
next. A run moves only into bytes that earlier cells left, so no later cell's bytes change
before the pass rewrites them.

A dead mutable pinned cell cannot leave a gap. The pass reclassifies it as raw bytes of
the same extent with zero used length. Its old contents no longer supply edges. The
collection count advances, invalidating cached locations tied to the previous count.

### Structural checks

`verifyHeap` first walks cell extents and checks shapes. With enough scratch it records
one start bit per 16 bytes and requires clear marks. A second pass checks root and field
references against those starts, including references in cells outside the live graph.

The cell host supplies two mark words per 512 heap bytes and a mark stack (`gc.markWords`),
which a collection requires. With insufficient scratch and a frozen prefix the check fails. Without that prefix it can use temporary header marks,
a weaker check because an interior byte can mimic a mark. This differs from marking overflow.

## Laws and invariants

- **Retention.** Every root and reachable strong edge must retain its target. Local pruning may retain unnecessary references but must not remove a needed one.
- **Conditional closure.** No surviving weak entry has a dead key. A live key in a reachable weak table retains its value before relocation.
- **Iterator continuity.** Packing must preserve the remaining sequence of live entries for each built-in iterator.
- **Stable prefix.** Collection never writes frozen cells or moves pinned cells. Dead pinned storage contributes no references after collection.
- **Order and identity.** Distinct live cells receive distinct destinations. All aliases follow the same destination. The movable survivors retain their relative order.
- **Progress.** Given a finite valid heap and no concurrent mutation, each discovery marks a previously unmarked cell. Rescans and productive weak rounds consume finite work even with no free mark slots.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Mark and sweep without movement | Stable offsets and no rewrite pass | Fragmentation can prevent a large allocation. Reusing gaps requires a different allocator. |
| Copy survivors into another arena | Can traverse just reachable storage and use the copy as a queue | Requires space for a second live set and special treatment for the fixed prefix. |
| Slide in place | One free tail, fixed scratch and stable survivor order | A mark pass and one pass over live cells, and a pause for updates and movement. |

A **nursery** isolates recent allocations so a collection can skip older objects. An
experimental nursery did not replace the sliding collector. Skipping older objects
requires tracking writes that make them refer to young objects, or scanning them anyway.
Preparing more heap pages in advance changes allocation cost without creating generations.

With enough mark space, ordinary tracing visits each reachable cell once and inspects its
reference slots. Overflow can add a full heap walk per missed discovery. Weak chains can
require a table scan per newly reachable key. Neither mechanism guarantees a linear pause.

Local analysis trades persistent maps for up to 32 sweeps per candidate group per frame.
Iterator repair can scan a table prefix separately for each iterator. These are derived
work bounds, not measured pause times.

## Verification

| Claim | Evidence and scope |
| --- | --- |
| Reads across exceptional exits | [Lean `Roots.transfer`](../018-cells/lean/Execution.lean) proves agreement for supplied read, write, normal and abrupt masks. It does not prove the Zig solver or opcode masks. |
| Conditional reachability | [`weak-ephemeron-chains`](../../../tests/js/objects.js) inserts chains in opposite orders. The [recording](../../../tests/js/objects.out) reports `3000,3000`. `weak-churn` also creates value-to-key cycles. |
| Spare capacity and cursors | [`array-shrink-releases` and `collection-iterate-across-compaction`](../../../tests/js/objects.js) cover four ways to shrink arrays and both direct and suspended iteration. The [runner](../../../tools/jsdiff.zig) compares replies, not reclaimed byte counts. |
| Root and retry schedules | The [simulation](../../../tests/sim/zembed.zig) forces collections at stops, checks `gc.verify`, compares fuel and replies and checks snapshot round trips. Small-heap and injected schedules exempt memory exhaustion from equality. |
| Rotating buffers and rows | On Linux, [`rotatingHeap`](../../../tests/sim/zembed.zig) checks peak heap commitments above the realm against 20 MiB for buffers and 10 MiB for batches. |
| Elements traced in place | [`elementPrototypes`](../../../tests/sim/zembed.zig) collects while only array elements hold their prototypes. The [mutation table](../../../tests/sim/zembed_gc.mutations.json) omits that edge, and the simulation must detect it. |
| Dead pinned storage | The [mutation table](../../../tests/sim/zembed_gc.mutations.json) omits the raw byte flag reset. The [simulation check](../../../tests/sim/zembed_check.sh) must detect it within 200 seeds. |
| Overflow and offsets | A quarter of the simulation's schedules mark with a stack of 64 to 512 words. The same table skips pending cells, marks only a cell's first 16 bytes and drops the live granules below $M$ from the first table entry, and the simulation must detect each. |
| Heap shape | The [snapshot target](../../../src/snapshot_fuzz.zig) edits a paused run, renews the checksum and checks accepted heaps before and after collection. It does not resume arbitrary edited code. |

The [build](../../../build.zig) selects 400 gate seeds or 4,000 full seeds. Neither the
simulation nor the differential cases enumerate all graphs or force every overflow order.
No bounded TLA+ model covers the collector. The Lean transfer law does not establish
end-to-end reachability or relocation.

```sh
# Check local transfer, recorded runs, schedules and the heap reader.
zig build proofs -Dlean="$(command -v lean)"
zig build jsdiff -Djscase=weak-ephemeron-chains
zig build jsdiff -Djscase=weak-churn
zig build jsdiff -Djscase=array-shrink-releases
zig build jsdiff -Djscase=collection-iterate-across-compaction
zig build sim
zig build sim -Dfull
zig build mutate -Dpackets=sim-zembed
zig build fuzz-snapshot --fuzz=10K
```

## References

- [Trace, rewrite, slide and verify](../../../src/gc.zig): `collect`, `roots`, `fields`, `finish`, `ephemerons`, `compact`, `buildTable`, `relocate`, `verifyHeap`
- [Local liveness](../../../src/liveness.zig): `prune`, `solve` and [instruction formats](../../../src/bytecode.zig)
- [Frame and threshold state](../../../src/vm.zig), [dispatch](../../../src/run.zig) and [snapshot policy](../../../src/cell/cell.zig)
- [Weak references, registry and collection indexes](../../../src/natives.zig)

### Research

[Heap growth for transient buffers and long-lived objects](research/README.md)

[Specs](../../README.md)
