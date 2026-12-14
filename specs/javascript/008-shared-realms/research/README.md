# Private prototype writes in a shared JavaScript realm image

Hundreds of cells may start with identical builtins. Sharing every object lets a write to
`Array.prototype` change another cell. Copying every object charges each idle cell for code
and strings that no script can change.

## Share only what cannot point back into private state

A read-only object can still contain a reference to a mutable table. Freezing the object
alone leaves the table reachable across cells. The image builder needs a closed region:
references from the shared prefix must stay inside that prefix.

The remaining defaults belong to each cell. A private file mapping on Linux can defer the
copy until a write. Other hosts can select the backing by offset or copy the image into
caller storage. The same logical offset must work after transfer between these layouts.

Sharing reduces duplication but adds work at image construction or on access. A single
short-lived cell can favor a copy. A fleet that spends most of its lifetime waiting needs
a comparison of physical pages across all live cells.

## Evidence

Run `zig build cell-memory -Dcells=512` on Linux. The [fleet probe](../../../../bench/memory.zig)
assigns distinct prototype tags, stops cells at tool calls and checks isolation through reuse.
Compare proportional set size across phases. Resident size counts the same mapped page once
per mapping.

The [WASI fleet](../../../../tests/migration/fleet.mjs) exercises two rounds of 128 cells.
The [migration case](../../../../tests/migration/main.zig#L170-L182) checks that tag `73`
survives a wait and disappears on recycle. A test of only the second property would accept
a host that discarded all private state on every stop.

The [Lean realm model](../../018-cells/lean/Execution.lean) proves isolation and transfer for
a supplied boundary and common base. It does not prove that the [partitioner](../../../../src/gc.zig)
found every mutable reference or that a particular host actually shares pages.
