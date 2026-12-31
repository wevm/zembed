# Private prototype writes in a shared JavaScript realm image

Hundreds of cells may start with identical builtins. Sharing every object lets a write to
`Array.prototype` change another cell. Copying every object charges each idle cell for code
and strings that no script can change.

Two cells can read the same builtin code while only cell A sees its new
`Array.prototype.tag` property.

```text
Image offsets       0                     F                     P
                    | immutable prefix    | mutable defaults    |
                    | code and strings    | Array.prototype     |
                    +----------+----------+----------+----------+
                               |                     |
                         shared reads          private writes
                               |                     |
Cell A                         +<-- A     tag = 7  --> [].tag is 7
                               |
Cell B                         +<-- B     no write --> [].tag is undefined

Restore A from its snapshot  --> apply A's changes  --> [].tag is 7
Recycle A for a new run      --> restore defaults   --> [].tag is undefined
```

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

### Mapping won on the first start and lost on recycle

In the predecessor engine, decoding a 490,368-byte realm accounted for 72% of cold user time.
Copying an uncompressed image took 1.88 ms cold but added 0.27 MB of resident memory over
decoding. A private mapping let the process skip the decoder without copying every page.

Cold start fell from 2.1 to 1.7 ms against a 1.3 ms empty-process control. Faults fell from
338 to 229. The executable grew from 1,644,032 to 1,984,256 bytes. These figures include
process setup. They do not describe a running fleet.

Remapping for every warm start forced pages to fault in again. The remap took 0.15 ms
against 0.12 ms for a copy. Skipping both operations left prototype edits visible to the
next cell and failed [realm-pollute](../../../../tests/js/objects.js).

The Zjs record (`c4c08d96`, `DECISIONS.md`, lines 505–517) reports three-run cold medians.
It estimated a 0.1 ms gain from lazy builtins without implementing that alternative.

### Isolation needs a positive and a negative control

Run `zig build cell-memory -Dcells=512` on Linux. The [fleet probe](https://github.com/wevm/zembed/blob/v0.46.1/bench/memory.zig)
assigns distinct prototype tags, stops cells at tool calls and checks isolation through reuse.
Compare proportional set size across phases. Resident size counts the same mapped page once
per mapping.

The [WASI fleet](../../../../tests/migration/fleet.mjs) exercises two rounds of 128 cells.
The [migration case](https://github.com/wevm/zembed/blob/v0.46.1/tests/migration/main.zig#L170-L182) checks that tag `73`
survives a wait and disappears on recycle. A test of only the second property would accept
a host that discarded all private state on every stop.

The [Lean realm model](../../018-cells/lean/Execution.lean) proves isolation and transfer for
a supplied boundary and common base. It does not prove that the [partitioner](https://github.com/wevm/zembed/blob/v0.46.1/src/gc.zig)
found every mutable reference or that a particular host actually shares pages.
