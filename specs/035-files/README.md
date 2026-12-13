# 035. File identity and storage

**A proposed private volume separates names, inodes, open files and descriptor slots.**

## Motivation

A program can rename or remove an open file. A reader must follow writes to that file without
switching to another file at the old name. Restoring the reader must preserve both identity
and position. A short read must not copy a whole file across Wasm.

## Design

### Addressing and rights

```text
Private state, indexed by a tree root and a job:
(parent inode, name bytes) -> inode ID -> metadata and directory entries or data blocks
(process, slot, generation) -> rights + open ID -> inode ID + offset + flags
                                              -> pipe endpoint instead of a file
```

`fs` supports `stat`, `readDir`, `readFile`, `writeFile`, `appendFile`, `mkdir`, `remove`,
`rename`, `link`, `symlink`, `readLink` and `setMetadata`. Paths accept bytes or UTF-8 strings.
Reject NUL. A relative path starts at the view's directory. Never consult the host cwd.

Walk components under directory handles. Bound path bytes, components and link hops.
Check each traversal, `..`, absolute link target and final object against the allowed roots.
Fail closed on ambiguity. Check the destination parent even when the last name does not exist.

`stat` can follow the final link. `readLink`, unlink and replacement by rename use the entry
itself. Resolve both sides against one root. Revalidate before mutation. Reject directory
cycles and cross-volume links or moves. Report `EXDEV` at the program boundary.

An open file retains its inode. A fresh open allocates another offset. `dup` and inheritance
share the original offset and can only narrow rights. Check generation, rights and current
policy on each use. Retire slots before generation wrap. Reject handles that cannot rebind safely.

Rename replaces an entry atomically. Unlink removes one name. Hard links retain the inode.
Truncate and write change that inode in the active tree. `writeFile` distinguishes create-only
from replacement. Append selects EOF and writes the suffix together. A seek never allocates data.

### Space and lifetime

Start with 4 KiB copy-on-write blocks. A root selects the inode map and block versions.
Copy only touched paths and blocks. Sparse gaps read as zero. Truncation clears the unused
tail before regrowth. A range read stops at EOF. Return actual bytes and advance by that count.

Use checked arithmetic for lengths, offsets and indices. Validate each Wasm buffer by checking
the offset against capacity, then the length against remaining space. Reacquire memory after
growth or yield. Never retain a borrowed guest view across either boundary.

Reserve space for logical size, blocks, names, inodes, slots and retained history before mutation.
Reject capacity exhaustion with `limit` without changing offsets or roots. A published tree omits
orphans. Release storage only after the last name, handle, checkpoint, fork and retained root
release their references. Bound reclamation work per step.

An [attached volume](../034-volume/README.md) keeps its own representation. If it cannot pin
open identities, reject programs that require them. Do not reconstruct a handle from a path.

## Laws and invariants

F1 through F6 constrain reachable states. The model assumes an atomic resolved destination check.
It makes no claim about progress of a host operation.

- **F1. Entry replacement or unlink preserves the open inode.** Inv `Pinned`. Mutation `spec:reopen`.
- **F2. An open handle observes in-place writes.** Inv `Coherent`. Mutation `spec:freeze`.
- **F3. Duplicate descriptors advance one offset.** Inv `Shared`. Mutation `spec:copy`.
- **F4. A separate open advances independently.** Inv `Independent`. Mutation `spec:merge`.
- **F5. A redirected destination cannot escape its root.** Inv `Confined`. Mutation `spec:escape`.
- **F6. Reclamation waits for the last reference.** Inv `Alive`. Mutation `spec:early`.

## Alternatives

A saved path follows a replacement. A frozen byte copy misses an in-place update.
Whole-file serialization charges a metadata lookup for every byte. Block indirection adds
references but bounds copying for a short overwrite.

## Verification

[Files.tla](tla/Files.tla) models two inodes, three descriptors, up to two reads per descriptor,
one overwrite, one rebind, one retained root and two target classes. TLC reached 16,056 states
at depth 15. Witnesses require an open orphan and reclamation with its replacement open.

[Files.lean](lean/Files.lean) proves buffer containment without an overflowing sum and a unique
block address for every natural offset. It also proves that truncation preserves the prefix and
zeroes every later byte on regrowth. It assumes absent blocks read as zero.

```sh
# Check the identity model, its two witnesses and six faults.
zig build spec trace -Dpackets=files -Dtla2tools="$TLA2TOOLS_JAR"
```

| Mandatory host case | Expected result |
| --- | --- |
| Read `al` from `alpha`, rename `bravo` over the path, restore | Old handle reads `pha`. Fresh open reads `bravo`. Earlier fork reads `alpha`. |
| Overwrite `alpha` at offset 2 with `X`, unlink, then read from offset 2 | `Xha` from the handle. A fresh open fails. |
| Duplicate after one byte, read two through the copy, open again | First offset three. Fresh offset zero. A closed slot rejects a stale completion. |
| Write two bytes at 4095, shrink to 4096, grow to 4097 | Preserve byte 4095. Byte 4096 reads zero. A fork keeps both old bytes. |
| Remove a file, close the last descriptor, then release its fork | Reclaim its final block only after the fork releases it. |
| Retarget a link between lookup and commit, or exhaust the last block | No external write. No partial rename. Unchanged root and offsets. |

Run the cases through programs on both hosts. Vary close, unlink, reuse and restore order
in the deterministic simulation. Check reclaimable space against live references after each step.

## References

- [Kernel](../033-kernel/README.md) and [handoff](../036-handoff/README.md)
- [Existing cell filesystem](../../src/lib/fs.js) and [synchronous bridge](../../src/builtins.zig)
- [POSIX open](https://pubs.opengroup.org/onlinepubs/9799919799/functions/open.html) and [dup](https://pubs.opengroup.org/onlinepubs/9799919799/functions/dup.html)

[Specs](../README.md)
