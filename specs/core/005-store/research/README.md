# One small decision can publish a large machine

**Write immutable data first, then atomically choose which version counts.** The machine
needs to recover a coherent workspace, execution state and receipts after the driver dies.
It should not rewrite a large workspace on every checkpoint.

## Separate the data from the decision

A single serialized machine makes replacement easy but charges every small edit for all the
unchanged bytes. Independent mutable rows permit cheap changes but can leave a new file length
beside old data. A transaction over every object also ties every driver to one database.

Instead, stage immutable blocks under their digests. A small record, the head, identifies
the selected roots and the job state. Compare its previous token and install the new head
in one transaction. A crash before that decision can strand blocks without publishing them.

This design moves work to reclamation. Keep old blocks while a checkpoint, branch or open
file can still reach them. Revisit the split for tiny machines if hashing and retaining
references costs more than replacing the whole record.

## Remember a winner even after the head moves

Two writers propose different heads at the same token. One wins but loses its reply. A
third write advances the machine. Both histories can now have identical current bytes.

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
