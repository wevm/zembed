# Copy-on-write pages and range reads in a versioned filesystem

An agent searches a log, reads three matching lines and edits one byte on a branch. The
search may visit every byte. Neither the read nor the edit needs a copy of the whole log.

The proposed filesystem separates three choices. An inode identifies the file across renames.
Pages determine how much data a branch copies on a write. The requested result determines
how much data crosses the host boundary.

In the file prototype, one pointer to a page can serve two versions.

```text
After a pin                         After one byte changes

Pin  ----+                          Pin  --> old root --> old leaf
         |                                                  |
         +--> root --> leaf --> page A                      v
         |                      (one pointer)             page A
File ----+                                                page B
                                                            ^
                                    File --> new root --> new leaf

Change page A in place --> both versions read B at the edited offset
Copy the changed path  --> pin reads A, file reads B
                           2,047 of 2,048 pages still shared
```

## Keep a name, an open file and a version distinct

A name selects an inode, the identity of a file. An open file keeps that identity and a
cursor. The active tree selects the inode's current contents. An overwrite changes what the
open reader finds next. Replacing the name leaves the old reader on the old inode.

A branch makes a different promise. It pins a tree, so later edits on either side cannot
change the other's bytes. A page may have only one pointer to it and still belong to both
trees. Check the entire path from the root before writing in place.

## Small pages can still support long contiguous reads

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

## Charge the index to the operation that needs it

Byte writes can replace a file many times without a text read. Copy adjacent private pages
in runs and defer the line index until the first text operation. Measure that first read
with the write, or a faster write can hide a slower workload.

For a large file, a second pass can fetch the same data from memory twice. If the CPU can
stream writes past the cache, count newlines and check text from the incoming bytes instead.
Reserve any extra pages before changing the first byte.

At the Wasm boundary, a staging buffer costs another copy and can outlive the write.
For whole byte writes, lend the input for one call and copy directly into reserved runs.
Keep staging where the operation must inspect the new text before it can accept it.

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

Cutting pages at absolute offsets changes every digest after a one-byte prepend. Keep an
ordered sequence of variable-length pieces instead. Store byte and newline counts relative
to each parent. Split a full leaf locally and reuse later leaves even when their offsets move.

Use stable inode IDs rather than paths for a future open handle. Keep the memory layout
independent of the persistent encoding. Rebuild the name cache, page ranks and reference
counts from validated objects. A transfer pack need not be the unit of replacement.

The prototypes isolate individual costs. A test of the combined design would compare a
fragmented workspace with many pinned roots against one with a single owner. It would include
allocation, permission checks, interrupted reads and recovery.

## Evidence

### Identity and retained versions

- [Local splits](evidence/splices.md) retained 63 of 64 leaves after a one-byte prepend.
- [Open files](evidence/open-files.md) distinguish overwrites from replacement and unlink on Linux and Wasm.
- [Page size](evidence/page-layout.md) compares four block sizes and whole files across 53 repository revisions.
- [Copy-on-write](evidence/copy-on-write.md) traces the first edit after a pin. Two versions shared 2,047 of 2,048 pages.

### Index and memory costs

- [Native file tools](evidence/native-tools.md) separate owner setup, page residency and handle copies.
- [Native storage](evidence/native-storage.md) compares the private SDKs with LatticeDB, Wasmer and `vfs` on the same bytes.
- [Index depth](evidence/file-index.md) compares front and scattered edits in flat and two-level indexes.
- [Wasm capacity](evidence/wasm-memory.md) separates resident data from input and output buffers.
- [Packed pages](evidence/copy-costs.md) reached 22.92 GB/s for native range reads against a 25.64 GB/s copy control.

### Where to do the work

- [Host controls](evidence/host-controls.md) separate path calls, held handles and result ownership.
- [Grouped reads](evidence/vector-reads.md) compare separate calls, direct copies and a single gather across three hosts.
- [Page scans](evidence/page-scans.md) reached about 95% of a contiguous Wasm count on a 96 MiB input set.

The controls measure memory operations on the same host. They establish neither a hardware
limit nor the speed of a durable SDK operation.
