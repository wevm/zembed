# How cells work

This page explains the parts of a cell that set snapshot size and fuel use. A harness can size its stores and budgets from it without reading the engine.

**Realms and images.** A realm holds the built-in functions, prototypes and globals a cell starts with. Every cell starts from one shared memory image of its realm and keeps its own changes. Two cells never share a global, even when both start from the same image.

Three mechanisms move state, each with its own lifetime. An [image](#images) holds setup code that every cell starts with. [Stored values](#storage) carry explicit data between turns. A [snapshot](#snapshots) carries one suspended computation to a later restore.

**Frames and registers.** Each call occupies a frame on one shared stack. A variable is a register number added to its frame's base, so register numbers are local to each frame. A snapshot captures every active frame, and a nested call resumes with its callers intact, without help from the host.

**Snapshot size.** A snapshot holds the heap, the realm, the stack, the frames, the job queue and the remaining fuel. The heap travels in two parts:

- **The image region.** Only the 16-byte runs that differ from the starting image travel, since the reader restores the image first.
- **New objects.** Each object is written as the word-wise difference from the previous object with the same layout. LZ77 then compresses that stream.

Objects of one shape produce repeated differences. The IDs `1000`, `1001` and `1002` encode as a base of `1000` and two identical steps of `1`, which compress well. Measured in the engine, 20,000 small objects took 4,286,421 bytes raw and about 450 KB coded.

Snapshot size therefore depends on how much state differs from the image and how regular it is. On the TypeScript host at this revision, a waiting cell that holds 20,000 `{ id }` objects snapshots to about 19 KB, close to an empty cell.

Measure the byte length of a real snapshot before sizing a store. The cell process and the WebAssembly engine refuse snapshots above 8 MiB.

**Hot loops.** The interpreter compiles a loop that runs often into a temporary register program. It keeps numeric locals in registers and skips allocations no other code can observe. Only the frame's slots survive an exit or a pause, so snapshots never contain these programs.

The engine still charges fuel for every call and branch a compiled loop takes. A host can choose short [slices](#slices) for responsiveness without changing the total fuel for the same work. Fuel measures interpreter work, not elapsed time, so a slow tool costs no fuel.

> **Further reading**
>
> The [engine specifications](https://github.com/wevm/zembed/tree/main/specs) describe the register stack, shared realms, transient tiering and the snapshot format in detail.
