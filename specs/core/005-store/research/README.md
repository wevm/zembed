# Atomic publication of machine checkpoints with immutable blocks

How much state must a store replace atomically after a one-byte edit? A checkpoint must pair
the new workspace with the execution state and receipts that produced it. Most file data
remains unchanged.

Use one transaction for a small change. For a large change, stage bulk data first.
In both cases, a crash before the final commit leaves the old head intact.

```text
One byte changes: A -> B                       Reopen after a crash
                                               --------------------
    +-- one transaction --+
    | insert page, leaf   |
    | and root            |-------------------> token 1: A, no receipt
    | replace head        |
    |   (before witness) -+-------------------> token 1: A, no receipt
    | record winner at 1  |
    +----------+----------+
               |
             commit --------------------------> token 2: B, receipt
               |                               and matching witness
             reply
```

## Separate the data from the decision

A single serialized machine makes replacement easy but charges every small edit for all the
unchanged bytes. Independent mutable rows permit cheap changes but can leave a new file length
beside old data. A transaction over every object also ties every driver to one database.

The store keeps immutable blocks under their digests. A small record, the head, selects the
roots. A local database can insert the last batch in the transaction that checks the previous
token and installs the head. A separate object service must finish the upload first.

This design moves work to reclamation. Keep old blocks while a checkpoint, branch or open
file can still reach them. Revisit the split for tiny machines if hashing and retaining
references costs more than replacing the whole record.

## Save progress without exposing an unfinished edit

Suppose a job edits `A` to `B`, then waits on a tool. A proposed job checkpoint selects two
roots. Readers still see `A`. The continuation sees `B`. On normal exit the driver publishes
`B` with the terminal receipt. If cancellation wins, it retains `A` with that receipt.

An idle edit needs only the published root and its own receipt. A later claim changes the
owner, not the file version. A retry can still refer to the original volume and revision.
Look up the authorized request before rejecting a stale revision.

An in-memory owner can overwrite its exclusive page. A stored owner must isolate the candidate
until the store acknowledges publication. Otherwise a refused commit can expose bytes that the
next owner cannot recover. A short read cannot establish the integrity of the other root.

## Keep transfers independent of edits

Start with separate pages. A pack groups adjacent pages for transfer. A changed page can
replace one reference without a chain of deltas. Even one surviving reference keeps the
entire pack alive. Revisit packs only if faster restores pay for retained bytes and repacking.

## The current head cannot identify an earlier winner

Two writers propose different heads at the same token. The winner loses its reply. A third
writer then replaces the disputed file. The current bytes can be identical whichever proposal won.

Record the winning digest at the old token in the same transaction as the new head.
This witness answers which proposal won. A job receipt answers what the program returned.
Neither proves that an external service performed an operation.

Bound the history. If a witness expires, report uncertainty rather than infer a conflict.
Reserve space for outstanding replies before dispatch. Running out of room after an outside
write can turn a known outcome into an unrecoverable one.

## Match the guarantee to the storage boundary

An in-memory store can transfer ownership while the object survives. SQLite can survive a
driver restart. IndexedDB can survive a reload within the same storage partition. Each
adapter must identify the point at which the entire decision commits.

Mounted files remain under their provider's authority. A store can prevent an old driver
from publishing its private root. Only the destination can prevent that driver from finishing
an already accepted write. The [handoff paper](../../004-handoff/research/) covers the resulting pause.

## Evidence

### Commit count and read density

The [publication study](evidence/publication.md) compares five layouts. With the same WAL
volume, one transaction reduced median preparation and publication from 615 to 413 µs.
Packs won all 14 paired reads at 12 changes per group, but only two at 31.

### A small edit and an interrupted publication

The [immutable block experiment](evidence/immutable-blocks.md) changed one byte in 8 MiB.
It added 7,944 logical object bytes and a 132-byte head. Five process cuts selected either
the complete old version or the complete new one. The byte counts exclude SQLite overhead.

### A request can succeed in a transaction that aborts

Open two IndexedDB connections to a fresh database. Create object stores for heads and
witnesses. Start a strict read-write transaction over both. Abort in the first head insert's
success handler. The second connection found neither record.

Race two creates for the same absent key. Check absence inside each transaction and insert
the winner and its witness together. One returned `stored`, the other `conflict`. A fresh
connection read the same winner from both stores.

Wait for [transaction completion](https://w3c.github.io/IndexedDB/#transaction-lifetime),
not request success. This browser probe tested abort and serialization. It did not test
power loss, eviction or a complete adapter.

### A private token cannot fence an outside writer

The [provider experiments](evidence/provider-fencing.md) separate a lost reply, a stale
owner and a full store. An old writer changed `AC` to `ACB` even after it lost publication
rights. A check inside the destination's transaction preserved `AC`.
