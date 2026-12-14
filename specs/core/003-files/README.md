# 003. File identity and storage

**The private volume separates names, inodes, open files and descriptor slots.**

## Motivation

A program can rename or remove an open file. A reader must follow writes to that file without
switching to another file at the old name. Restoring the reader must preserve both identity
and position. A short read must not copy a whole file across Wasm.

## Design

### Current private storage

The [volume](../../../src/files/volume.zig) maps canonical paths to stable file indices.
The name table holds at most 16,384 entries and 4 MiB of path bytes. Each path fits in
4,096 bytes. Each grant list fits in 8,192 bytes including separators.

The volume caches one canonical name and file index. A hit still checks the caller's grants
and any required revision. The TypeScript host reuses path bytes only for the same string
and scope. It copies each result before another call can change the volume.

Each file holds up to 16 MiB. The [page pool](../../../src/files/blocks.zig) permits 16,384
live 4 KiB payloads. This bounds live data, not peak memory. Allocator overhead, staging,
metadata, host buffers and scratch space cost extra.

Each slab groups 48 payloads beside their line indexes. A Zig read copies adjacent payloads
as one run into the caller's buffer. Rust and TypeScript borrow a single run until the host
copies the result.

For disjoint runs, Rust reserves the exact result length after the volume clamps the range
at EOF. The volume copies directly into that vector under the same lock. The TypeScript
bridge gathers disjoint runs in Wasm scratch space before the host copies them.

Byte lookups try the packed page position first. A binary search over cumulative byte or
newline counts locates other boundaries. A 64-byte index per page narrows the final line
search to 128 bytes.

Whole writes copy adjacent payloads in runs. The first text operation builds any missing
line index and checks UTF-8 across the entire file, even for a single line. Text writes
also check their input before any change. Byte writes accept arbitrary data.

On LLVM x86-64 targets with AVX2, whole writes of at least 2 MiB stream full pages past
the cache. The loop prefetches source bytes up to 2 KiB ahead, within the caller's input.
AVX-512BW doubles the vector width. The same loads supply the index and ASCII checks.
The owner fences those stores before it publishes the revision.

Below that threshold the same targets copy in 128-byte groups and finish with a short
tail. The destination stays aligned to a cache line even when the input starts mid-line.

The TypeScript host lends a fixed byte view for seeds and whole byte writes of at least
32 KiB. After admission and reservation, the standalone Wasm module calls `zfs.copy`
to fill each adjacent run directly. It uses SIMD128 for the index.

The import reads the current memory after any growth. It cannot call application code,
suspend or reenter the volume. The host releases the view on return. Appends and guarded
text changes still use the input buffer. Rust needs no import, even on Wasm.

Once the index exists, an append updates it and can complete an unfinished UTF-8 character.
The file keeps up to three bytes of that character. Later reads reuse the result.

The volume can append into spare tail space or edit equal-width text within one page without
allocation if the edit changes no line breaks. Matching scans the requested window.

Whole replacements reuse private pages and reserve only the growth. If a reservation fails,
the volume returns the new pages to the pool and retains the old bytes and revision.
No fallible step follows the first overwrite. Structural edits stage their changed pages.

Each file stores cumulative counts relative to a movable origin. An edit updates the shorter
side of the index and moves the origin for a prefix update. A front deletion leaves spare
slots for later growth. Neither operation moves the suffix payloads.

Each owner holds one mutable root. With a [store](../005-store/README.md), it detaches
each edited piece and reuses unchanged digests. A refused publication stops access to the
private proposal. `Os.restore` reconstructs the last committed root and preserves piece boundaries.

The catalog lists every file and its leaf references. Each publication rewrites the catalog,
even for one byte. A [private fork](../007-forks/README.md) copies named files, not live handles.
Links, writable handles and descriptor recovery remain proposals.

Stored and volatile owners use the same scans, patch planner and descriptor table. The
store checks ownership before each operation. A rename or removal drops the displaced
slot from the catalog. Live handles still pin its pages against the owner's limit. Restore
reclaims neither a descriptor nor its original grant.

The [benchmarks](../../../bench/METHOD.md#measure-private-files) compare warm reads and
writes on 64 KiB and 8 MiB files through the Zig, Rust and TypeScript SDKs.

### Private operations

`open` pins a file slot and the original read grant. `dup` shares a cursor. Each owner
accepts 4,096 live descriptors and never reuses an ID. Closing the last reference to an
orphan releases its pages and slot. The owner retains old path bytes within the 4 MiB limit.

`rename` requires read access to the source and write access to both names. Otherwise a
write-only view could move a file under its read grant. `rm` requires write access.
Both operate on regular files only. Neither redirects an open descriptor.

`glob` and `grep` require read access to the search directory. They walk a byte-ordered
index of regular files. A pattern matches relative path bytes. `?` matches one byte, `*`
matches zero or more bytes within a component and a `**` component spans whole components.

`grep` matches literal nonoverlapping text. A match reports an absolute path, a one-based
line and a half-open byte range. Both walks skip non-UTF-8 paths. `grep` skips malformed text.

The default walk covers 16,384 entries and 64 MiB. Charge each absolute path for `glob`
and each whole file for `grep`, even for skipped entries. Stop before the first entry that
exceeds either budget. Return at most 4,096 records. Report any cut as `truncated`.

Queries fit in 4,096 bytes. A separate work limit of 67,108,864 steps bounds wildcard
backtracking or the remaining bytes of rejected vector candidates. Exhaustion returns `limit`.

`applyPatch` accepts a UTF-8 unified diff up to 16 MiB. Each `--- a/name` and `+++ b/name`
pair identifies the same existing file relative to the directory. Require a readable directory
and write access to each target. Reject duplicate sections and more than 256 files.

Match hunk positions and old bytes exactly. Never shift a hunk to nearby text. Stage new
pages and the result paths under the owner lock. Publish all files at one new revision or
discard all staged pages. Both old and staged pages count against the pool.

### Addressing and rights

```text
Private state, indexed by a tree root and a job:
(parent inode, name bytes) -> inode ID -> metadata and directory entries or data blocks
(process, slot, generation) -> rights + open ID -> inode ID + offset + flags
                                              -> pipe endpoint instead of a file
```

The [filesystem program](../002-volume/README.md#file-surfaces) uses the names from
[Node’s `fs`](https://nodejs.org/api/fs.html#promises-api): `stat`, `readdir`, `readFile`,
`writeFile`, `appendFile`, `mkdir`, `rm`, `rename`, `link`, `symlink` and `readlink`.
Zembed adds `setMetadata` and takes options objects under `os.fs`.

Paths accept bytes or UTF-8 strings.
Reject NUL. A relative path starts at the view's directory. Never consult the host cwd.

Walk components under directory handles. Bound path bytes, components and link hops.
Check each traversal, `..`, absolute link target and final object against the allowed roots.
Fail closed on ambiguity. Check the destination parent even when the last name does not exist.

Select the mount on a component boundary. A guest absolute path starts in the virtual
namespace. A call relative to an explicit directory handle stays beneath it even with a wider
grant. Reject an escape at the offending component, even if later components lead back inside.

`stat` can follow the final link. `readlink`, unlink and replacement by rename use the entry
itself. Resolve both sides against one root. Revalidate before mutation. Reject directory
cycles and cross-volume links or moves. Report `EXDEV` at the program boundary.

### Open files and cursors

An open file retains its inode. A fresh open allocates another offset. `dup` and inheritance
share the original offset and can only narrow rights. Check generation, rights and current
policy on each use. Retire slots before generation wrap. Reject handles that cannot rebind safely.

Bind open rights to the original grant and inode. Rename or unlink alone neither revokes
those rights nor grants access to a replacement. On restore, require current authority for
each retained right, even on an orphan. If the host cannot establish it, refuse the claim.

Serialize operations that use a shared offset at the open file. A sequential operation advances
it once by the actual byte count. An explicit range uses its own offset and leaves the cursor
alone. Neither a wait nor a failed operation advances it.

Read-ahead on a regular file must leave the next unread byte available through every alias.
Reconcile the cursor before a child inherits the file or a job suspends. Disable read-ahead
if the adapter cannot preserve that position. Never seek a pipe to undo a read.

Rename replaces an entry atomically. Unlink removes one name. Hard links retain the inode.
Truncate and write change that inode in the active tree. `writeFile` distinguishes create-only
from replacement. Append selects EOF and writes the suffix together. A seek never allocates data.

### Space and lifetime

Start with 4 KiB copy-on-write blocks. A root selects the inode map and block versions.
Copy only touched paths and blocks. Truncation clears the unused tail before regrowth.
A range read stops at EOF.

The immutable file map binds length, data references and sparse ranges together. Only an
explicit sparse range supplies zeros without data. A missing range, short block or digest
mismatch fails validation. Never treat lost data as a hole.

Persist the blocks and map before or with the [head change](../004-handoff/README.md#the-durable-head)
that selects them. A crash can leave unreachable blocks. It cannot expose a new length
with an old map, even in a checkpoint. [littlefs][sync] likewise syncs file data before it
commits the directory entry.

Use an ordered sequence of variable-length pieces. Record byte and newline counts relative
to each parent. Split full leaves locally. Keep later pieces independent of their absolute
offsets. A transfer pack must identify slices explicitly and never require an edit log to read.

Encode version, object kind, lengths and fixed byte order. Never persist pointers, allocator
padding, unused tails or search caches. Rebuild indexes from verified bytes. Validate every
reachable object and cumulative count before the owner claim, including files outside a read window.

Use checked arithmetic for lengths, offsets and indices. Validate each Wasm buffer by checking
the offset against capacity, then the length against remaining space. Reacquire memory after
growth or yield. Never retain a borrowed guest view across either boundary.

Reserve space for logical size, blocks, names, inodes, slots and retained history before mutation.
Reject capacity exhaustion with `limit` without changing offsets or roots. A published tree omits
orphans. Release storage only after the last name, handle, checkpoint, fork and retained root
release their references. Bound reclamation work per step.

An [attached volume](../002-volume/README.md) keeps its own representation. If it cannot pin
open identities, reject programs that require them. Do not reconstruct a handle from a path.

## Laws and invariants

F1 through F6 constrain reachable states. The model assumes an atomic resolved destination check.
It makes no claim about progress of a host operation.

- **F1. Entry replacement or unlink preserves the open inode.** Inv `Pinned`. Mutation `spec:reopen`, `code:reopen`. Test `example:files`.
- **F2. An open handle observes in-place writes.** Inv `Coherent`. Mutation `spec:freeze`, `code:freeze`. Test `example:files`.
- **F3. Duplicate descriptors advance one offset.** Inv `Shared`. Mutation `spec:copy`, `code:copy`. Test `example:files`.
- **F4. A separate open advances independently.** Inv `Independent`. Mutation `spec:merge`, `code:merge`. Test `example:files`.
- **F5. A redirected destination cannot escape its root.** Inv `Confined`. Mutation `spec:escape`, `code:escape`. Test `example:files`.
- **F6. Reclamation waits for the last reference.** Inv `Alive`. Mutation `spec:early`, `code:early`. Test `example:files`.

## Alternatives

A saved path follows a replacement. A frozen byte copy misses an in-place update.
Whole-file serialization charges a metadata lookup for every byte. Block indirection adds
references but bounds copying for a short overwrite.

[WASI][paths] confines paths to a directory descriptor and [separates positional I/O][position]
from stream cursors. Use those rules at the adapter boundary. The kernel also accepts byte
paths. Reject names a string-only adapter cannot represent rather than replace invalid bytes.

[AgentOS][description] shares an open description with a cursor. Zembed uses an owner-local
ID instead of a [process-global counter][counter]. If a shell reads two lines but consumes
only the first, a child must start at the second. Counting the whole buffer skips that line.

## Verification

[Files.tla](tla/Files.tla) models two inodes, three descriptors, up to two reads per descriptor,
one overwrite, one rebind, one retained root and two target classes. TLC reached 16,056 states
at depth 15. Witnesses require an open orphan and reclamation with its replacement open.

The [lab](../../../tests/labs/files_lab.zig) covers 8,280 states and 43,560 of 100,152 edges.
It excludes 52,848 transitions with retained roots and 3,744 writes through detached handles.
It also runs 300 seeded walks of up to 40 steps. The volume reclaims orphans eagerly.

The [SDK comparison](dst/parity.ts) checks byte offsets, permissions, rollback and unlink.
The [crash check](dst/crash.ts) kills a Wasm owner before and after a patch. It checks host
isolation and a fresh owner, not persistence. The table below includes future restore cases.

[Files.lean](lean/Files.lean) proves buffer containment without an overflowing sum and a unique
block address for every natural offset. It also proves that truncation preserves the prefix and
zeroes every later byte on regrowth. It assumes absent blocks read as zero.

For valid descriptors the proof covers aliases, separate cursors and positional reads.
For pure hunk transformations it proves that only a complete patch at the expected revision
can advance the root. The proof excludes parsing, allocation and host persistence.

```sh
# Check the identity model, its two witnesses and six faults.
zig build spec lab mutate trace -Dpackets=files -Dtla2tools="$TLA2TOOLS_JAR"
zig build mutants -Dpackets=files
zig build fuzz-patch --fuzz=100K
```

| Mandatory host case | Expected result |
| --- | --- |
| Read `al` from `alpha`, rename `bravo` over the path, restore | Old handle reads `pha`. Fresh open reads `bravo`. Earlier fork reads `alpha`. |
| Unlink an open file, replace its name and restore two aliases after one byte | Both aliases share offset one on the orphan. Authority over the replacement alone cannot restore them. |
| Overwrite `alpha` at offset 2 with `X`, unlink, then read from offset 2 | `Xha` from the handle. A fresh open fails. |
| Duplicate after one byte, read two through the copy, open again | First offset three. Fresh offset zero. A closed slot rejects a stale completion. |
| Run `read first` then `cat` on the same regular input `A\nB\n` | `cat` reads `B\n`, even after a checkpoint or a positional read of byte zero. |
| Grant `/work` and resolve `../a/file` relative to a handle for `/work/a` | Refuse at `..`. The wider grant does not enlarge the handle. |
| Write two bytes at 4095, shrink to 4096, grow to 4097 | Preserve byte 4095. Byte 4096 reads zero. A fork keeps both old bytes. |
| Remove a file, close the last descriptor, then release its fork | Reclaim its final block only after the fork releases it. |
| Retarget a link between lookup and commit, or exhaust the last block | No external write. No partial rename. Unchanged root and offsets. |

Run the cases through programs on both hosts. Vary close, unlink, reuse and restore order
in the deterministic simulation. Check reclaimable space against live references after each step.

## References

- [Kernel](../001-kernel/README.md) and [handoff](../004-handoff/README.md)
- [Existing cell filesystem](../../../src/lib/fs.js) and [synchronous bridge](../../../src/builtins.zig)
- [POSIX open](https://pubs.opengroup.org/onlinepubs/9799919799/functions/open.html) and [dup](https://pubs.opengroup.org/onlinepubs/9799919799/functions/dup.html)

[sync]: https://github.com/littlefs-project/littlefs/blob/6cb4e86540eca0d9ba62500a298385c9d863c8be/lfs.c#L3434-L3479
[paths]: https://github.com/WebAssembly/wasi-filesystem/blob/943f04e9bb60e4d610a919729874ac342b97a35a/wit/types.wit#L9-L20
[position]: https://github.com/WebAssembly/wasi-filesystem/blob/943f04e9bb60e4d610a919729874ac342b97a35a/wit/types.wit#L398-L432
[description]: https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm-kernel/src/fd_table.rs#L426-L435
[counter]: https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm-kernel/src/fd_table.rs#L179-L189

### Research

[Copy-on-write pages and range reads in a versioned filesystem](research/README.md)

[Specs](../../README.md)
