# 008. Shared realms

**Cells share the immutable part of an initial JavaScript environment while each cell owns every change to that environment.**

## Motivation

A **realm** supplies the global object, builtin functions and prototypes that a script can
observe. Two cells need the same starting contents but independent object identities. Even a
builtin function can acquire properties. Sharing its instructions does not permit sharing
its writable function object.

One copy of every builtin per cell would charge the whole starting heap to each live cell.
Sharing individual allocations by address would tie references to a particular process.
The engine also needs stable references across collection and across a move to another host.

## Design

### Two cuts in one address space

A heap reference names a byte offset, not a machine address. A **template** holds the exact
initial heap bytes of a [realm image](../029-realm-images/README.md). Each cell reserves a
heap with the same offsets. Two boundaries answer different questions about those offsets.

```text
logical heap, increasing byte offset ->

0       16                       F                   P                 T
| marker | immutable data        | private realm     | new allocations |
         | strings, tables, code | objects and data  |                 |
         <----- frozen --------->
         <---------------- pinned ------------------>
         <---------------- template ---------------->
```

$F$ is `heap.frozen`, the first private offset. $P$ is `vm.pinned`, the first movable
offset. $T$ is `heap.top`, the next free offset. The template includes the reserved first
16 bytes. Offset zero denotes no heap cell. The first little-endian word records $F$.

**Frozen** means the engine never changes these bytes. It does not mean JavaScript called
`Object.freeze`. **Pinned** means collection never changes the location of an allocation.
An object between $F$ and $P$ can change properties and refer to movable allocations.

In a split read view, the same offset below $F$ selects the same backing bytes in both
cells. At or above the cut, equal offsets can hold different values.

```text
                [0, F)              [F, P)               [P, top)
cell A          shared reads        private bytes A      new cells A
                     |                    ^
                     v                    | copy
initial realm   immutable prefix    mutable defaults
                     ^                    | copy
                     |                    v
cell B          shared reads        private bytes B      new cells B
```

### Establish the cut

After initial collection, `partitionImage` traces from every code and string allocation.
Tracing follows references until no new allocation remains. This includes the tables that
code reads. A trace that reaches an object stops the build with `mutable builtin constant`.

The partitioner assigns new offsets to traced strings, raw data and code in that order,
then to all remaining allocations. It records $F$ after code, rewrites roots and fields,
and copies through scratch space as large as the used heap. No private reference can hide
behind an immutable table.

### Resolve a read

`Heap.bind` accepts a nonempty template only if its length equals $P$, $P \ge 16$, and
$F$ is a multiple of 16 no greater than $P$. It returns the first offset to copy. The host
keeps the template unchanged for the lifetime of every borrower.

| Cell backing | Initial copy from template | Read below $F$ | Read at or above $F$ |
| --- | --- | --- | --- |
| Linux private file mapping | None | Heap address | Heap address |
| Linux fallback or caller storage | $[0, P)$ | Heap address | Heap address |
| Other targets, including Wasm | $[F, P)$ | Template address | Heap address |

On non-Linux targets `Heap.region` selects the backing before indexing it by the original
offset. The reserved prefix in private memory need not contain valid data. A Wasm instance
decodes one template for all its cells. Separate instances do not share that allocation.

Linux uses **copy-on-write**: a private file mapping serves reads from the executable and
the kernel supplies a private page on a write. Even mutable objects can share physical
storage until a write. This does not change the logical cut or permit writes below $F$.

### Map or copy

Only a cell that owns its storage attempts a fixed mapping. Both addresses must meet the
system page alignment. The heap reservation must cover $P$ rounded up to a page boundary.
The logical image still ends at $P$.

`fileOffset` reads up to 32 KiB of `/proc/self/maps` and ignores a cut final line.
It adds the distance from the mapping start to the file offset of that mapping. An atomic
cache retains the result because the executable stays in place as the fleet grows.

`mapLinux` opens `/proc/self/exe` and maps the range privately over the heap start.
It compares up to 64 bytes at each end with the embedded heap. This checks placement,
not integrity of the interior. The executable must remain a valid backing file.

An unavailable offset or file selects copying. After a failed fixed mapping or edge
mismatch, the host first replaces the range with anonymous zeroed pages. Failure to recover
the range returns `OutOfMemory` rather than using memory of uncertain ownership.

### Collection, transfer and reuse

The collector treats frozen references as live without marking their targets. No reference
from that region needs repair. It traces private roots and repairs references in live
private allocations. Dead pinned allocations become raw byte records of the same size.
Only live allocations above the pin boundary slide into gaps.

A snapshot identifies the entire template by hash. Within $[F, P)$ it records consecutive
runs of changed 16-byte blocks. Restore starts from the same template and rejects a run
below $F$. The snapshot carries the heap above $P$ separately. Physical page ownership
does not cross this boundary.

Recycle restores $[F, P)$ in pieces ending at 4096-byte boundaries or $P$. A mapped cell
compares each piece first. Copying equal bytes would privatize clean pages. Other cells
copy unconditionally. Restore resets the heap top to $P$ before fresh clock and seed setup.

Owned native cells keep a warm region after $P$, rounded up to a system page: 64 KiB,
or 256 KiB with a [prepared module](../031-prepared-modules/README.md). If the heap grew
beyond it or collection ran, the host advises release of the tail and work buffers.
Failed advice affects residency, not isolation.

## Laws and invariants

- **Closed prefix.** Every reference from a frozen allocation names immutable data within the prefix. No collector write targets that region.
- **Private boundary.** The byte at $F$ belongs to the cell. Writes there or later cannot change another cell's reads.
- **Stable base.** Collection preserves offsets below $P$. Recycle restores initial contents, not the last contents observed before collection.
- **Transfer.** Given identical template bytes, a restored cell observes the saved private changes regardless of the host's address selection strategy.
- **Progress.** Finite image walks require valid positive allocation sizes. With available storage and returning system calls, restore needs no other cell to release a page.

## Alternatives

| Strategy | Work per open | Space and execution cost |
| --- | --- | --- |
| Eager copy | Copy $P$ bytes | Private copies cost $NP$ bytes for $N$ cells but need no backing selection. |
| Split read view | Copy $P - F$ bytes | One template plus $N(P-F)$ initialized private bytes. Reads select a region. |
| Private file mapping | Map a range and check its edges | Reads use one base. The first write can copy a whole page for a single byte. |

These costs exclude page tables, the virtual reservation, work buffers and later allocations.
All three strategies still reserve room for the full logical heap. Comparing on recycle
costs a scan of the mutable image even if the cell changed no bytes.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Offset selection | [Lean `Realm`](../018-cells/lean/Execution.lean) | `isolation`, `immutable`, `firstPrivate` and `transfer` prove the abstract read laws for a common base and cut. They assume private suffixes, not kernel behavior. |
| Private writes | [Linux fleet](../../bench/memory.zig) | `zig build test` on Linux x86-64 checks 512 prototype tags across waits and recycle. A burst of eight 4 MiB arrays must release at least 3.5 MiB each in aggregate. |
| Instance reuse | [WASI fleet](../../tests/migration/fleet.mjs) | Two fleets of 128 cells share one instance. Each round thaws one cell and checks tags. The second round may grow linear memory by at most 1 MiB. |
| Caller storage | [Migration workload](../../tests/migration/main.zig) and [comparison](../../tests/migration/check.mjs) | `roots` checks the private prototype across restore, its absence after recycle and guard bytes around the supplied block. |
| Global state | [Object cases](../../tests/js/objects.js) and [recorded replies](../../tests/js/objects.out) | [jsdiff](../../tools/jsdiff.zig) compares `realm-pollute` and `realm-fresh` with their recorded outputs. |

The [Linux measurements](../../bench/README.md#memory-across-cells) report median process
proportional set size over three alternating pairs. This metric divides a shared page among
its mappings. At 10,000 waiting cells the shared build used 591.21 MiB against 5,582.79 MiB
at `ec7fd12`. These observations do not bound arbitrary write patterns.

```sh
# Check the abstract reads, both fleets and the recorded realm cases.
zig build proofs -Dlean="$(command -v lean)"
zig build test
zig build jsdiff
# Measure the Linux fleet with 64 MiB heap limits.
zig build cell-memory -Dcells=10000
```

### Example: deduplicate blocked issues within each workspace

```js
// One cell per workspace. An issue can appear on several boards.
const boards = await tools.listBoards()
const blocked = new Set()
for (const board of boards) {
  const issues = await tools.blockedIssues({ board })
  for (const issue of issues) blocked.add(issue.id)
}
text([...blocked])
```

Two workspaces can both have issue 17. Their cells share the initial `Set` implementation, but each cell counts its own issue once.

## References

- [Heap addressing](../../src/heap.zig): `bind`, `region`
- [Partition and collection](../../src/gc.zig): `partitionImage`, `ref`, `forward`, `slide`
- [Cell storage](../../src/cell/cell.zig): `mapLinux`, `fileOffset`, `create`, `recycle`
- [Snapshot overlay](../../src/snapshot.zig): `nextRun`, `writeRealm`, `readHeap`

[Specs](../README.md)
