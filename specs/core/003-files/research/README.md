# A private filesystem should move only the bytes an operation needs

**Keep file identity stable, share unchanged pages and choose the read path by what the caller
needs back.** That lets a small edit stay small even when a job holds an old version open.
It also lets a search skip the cost of exporting the file.

Consider an agent that searches a large log, reads a few matching lines and edits one of them
on a branch. A map from paths to byte arrays makes the first read simple. It makes a rename,
a fork and a one-byte edit surprisingly expensive to implement correctly together.

## Keep a name, an open file and a version distinct

A name selects an inode, the identity of a file. An open file keeps that identity and a
cursor. The active tree selects the inode's current contents. An overwrite changes what the
open reader finds next. Replacing the name leaves the old reader on the old inode.

A branch makes a different promise. It pins a tree, so later edits on either side cannot
change the other's bytes. A page may have only one pointer to it and still belong to both
trees. Check the entire path from the root before writing in place.

## Let ownership and placement solve different problems

Start with 4 KiB pages. A smaller page can save bytes on an edit but takes more references
to cover the same file. A larger page can turn a one-byte change into a large copy after
a fork.

Place many payloads side by side in a larger allocation, with metadata apart. A one-byte
overwrite of a shared page replaces one page. A long read can copy a run of adjacent
payloads at once without changing the unit of ownership.

For a private file, start with a flat index of cumulative byte and line counts. Keep the
counts relative to a movable origin. Growing the first line can move that origin instead
of rewriting every later count. A middle edit still touches up to half the index.

For many retained versions, a tree lets two roots share entire index sections. It adds a
lookup and more code. Measure the cost of the first write after a fork and the frequency of
middle edits before choosing a second level. File size alone predicts neither.

## Choose the smallest result that answers the request

| What the caller needs | Candidate operation | Work it avoids |
| --- | --- | --- |
| A count or matching positions | Scan the pages and return a bounded answer. | Copying every byte into a temporary buffer. |
| Many short excerpts | Resolve one file revision and gather the ranges in request order. | Repeating path checks and host calls for each excerpt. |
| Most of the file | Copy adjacent runs into independent caller memory. | Gathering bytes in Wasm just to copy them again. |

The best choice can change within one search. Count matches inside the volume. If the caller
asks for context, fetch the matching lines together at that revision. If it wants the whole
file, copy directly into its destination. A reusable buffer saves another allocation.

All three paths need the same authority and [revision rules](../../002-volume/research/).
Bound bytes visited as well as bytes returned. If a scan yields, retain the selected version.
Never expose a writable view of the volume to save a copy.

## Publish the result separately from the working layout

An edit builds a private path to the changed page. The [store](../../005-store/research/)
persists the changed data and index nodes before it selects a new root. A durable reference
must survive a different address space. It need not resemble the in-memory pointer.

The biggest open question is how these choices interact. Compare a fragmented workspace with
many pinned roots against an exclusive one. Include allocation, permissions, interrupted reads
and recovery. The prototypes below measure parts of this design independently.

## Evidence

### Identity and retained versions

- [Open files](evidence/open-files.md) distinguish overwrites from replacement and unlink on Linux and Wasm.
- [Page size](evidence/page-layout.md) compares four block sizes and whole files across 53 repository revisions.
- [Copy-on-write](evidence/copy-on-write.md) traces the first edit after a pin. Two versions shared 2,047 of 2,048 pages.

### Index and memory costs

- [Index depth](evidence/file-index.md) compares front and scattered edits in flat and two-level indexes.
- [Wasm capacity](evidence/wasm-memory.md) separates resident data from input and output buffers.
- [Packed pages](evidence/copy-costs.md) reached 22.92 GB/s for native range reads against a 25.64 GB/s copy control.

### Where to do the work

- [Host controls](evidence/host-controls.md) separate path calls, held handles and result ownership.
- [Grouped reads](evidence/vector-reads.md) compare separate calls, direct copies and a single gather across three hosts.
- [Page scans](evidence/page-scans.md) reached about 95% of a contiguous Wasm count on a 96 MiB input set.

The controls measure comparable memory operations on the same host. Neither establishes a
hardware limit or predicts the speed of a durable SDK operation.
