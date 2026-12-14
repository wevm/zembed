# Nanocode worker

Run `cargo test --locked -j2` here. The standalone workspace pins Nanocode at
`3bd6e6f9e1b4343e962145e738f57ea18c12ac04`. The [integration cases](tests/worker.rs)
install `Workspace` through the Rust SDK's `Mount` and inspect Nanocode's `MemStore` directly.

## Host contract

Pass `Workspace::new` the live `Arc<dyn Store>`, authenticated binding, Nanocode caps,
grant ceiling and one private local directory. Provision an empty directory once with
`Workspace::provision`. Every later owner opens the same directory without provisioning.

The host must scope the store to the tenant, provider and incarnation. Nanocode's
`Store` accepts only a workspace name. It cannot authenticate a different backend that
claims the same identity. Never reassign an incarnation, roll back the journal or expose
its directory to guests.

Use a local filesystem with exclusive directory locks, atomic rename and file and directory
sync. The adapter holds the lock from epoch validation through receipt publication. Run it
on a blocking worker. It cannot coordinate independent journals or fence other Nanocode clients.

`Op::Create` checks absence in the manifest that supplies the batch base. The store must
compare that base atomically at commit. Any existing entry or stale base causes `Conflict`,
even if another path changed. The worker never retries create as append.

Both journals replay the saved success or conflict without another manifest lookup. If the
commit acknowledgement disappears before the worker records a result, replay returns `Uncertain`.

## Directory listings and file removal

`List` requires `read` and `list`. It returns sorted direct names with a newline after each.
The adapter skips dot names, links and names outside the mount path or listing rules.
Results above 65,536 bytes or the claim limit fail with `Limit` instead of a partial list.

An untouched store has revision zero. Its root listing returns `Unsupported` rather than invent
a revision. An empty directory at a positive revision returns an empty list.

`Remove` requires `read`, `write` and `remove`. It deletes one regular file at the exact
manifest revision and returns empty bytes at the next revision. Both operations use the same
receipts as reads and writes. Claims without the new fields grant neither operation.

## Runtime handoff

Keep one [handoff](../../bench/mounts/sim/stack.rs) per private runtime. Its factory must
open a fresh worker, router and file handles on the same store. Authorize each job separately.
The host callback has direct store access outside the mount grants and receipt protocol.

```rust
// Run an authorized read to completion before the lock drops.
let mut worker = workspace.handoff(|| runtime(store.clone()));
let bytes = worker.run(|files| block_on(files.read(b"/w/file")))??;
```

`run` holds the journal lock across startup and the whole job. A transfer advances the
epoch and fences earlier mounts. A mount claim invalidates the cached worker, even on a
read. A failed job drops the cache. An unresolved intent blocks runtime access.

Every job reopens the claim under the directory lock. If the claim fits in one buffer,
the parser reads it as a slice. Longer claims stream through the same buffer. The worker
reuses the gate session name and hash, then checks the current gate head on every job.

Never reenter the lock or let clones, streams or unfinished work escape. Nanocode's
detached worker offers no drain operation. Dropping a future cannot guarantee cancellation.
If a job may still run, stop the owner before transfer and reconcile its effects separately.

## Journal bounds

`provision_with_budget(bytes)` sets a lifetime effect budget. `provision()` selects 128 MiB.
Both modes reserve the intent and worst-case receipt before dispatch. The fixed claim file
and filesystem metadata sit outside this accounting. Neither mode evicts receipts to free space.

The local mode writes and syncs a full receipt slot before dispatch. It charges each pair
its encoded bytes plus 8 KiB. Gate mode reserves encoded bytes against the local budget.
Nanocode offers no physical space reservation. Storage failures can still leave an unresolved effect.

The claim records a pending guard before dispatch. A bare intent blocks fresh IDs across
claims, even when current bytes resemble success. A definite precommit size refusal permits
an exact retry under a wider grant. A missing or incompatible claim never starts a new journal.

## Gate mode

Call `Workspace::new(...).with_gates(store)` before provisioning and on each reconnect.
The host supplies `Arc<dyn GateStore>` and keeps the local directory for grants, epoch,
budget, pending guard and gate position. The directory contains no intent or receipt payloads.

The [adapter](src/journal/gates.rs) claims a dedicated session once. It calls `GateStore::append`
for each `StoredFact::Intent` and `StoredFact::EffectResult` in separate harness input envelopes.
It checks `tip` and streams the full history through `open_live` on each lookup. This restores
SQLite's sole writer slot after restart without a new claim. Cost grows with retained bytes.

Do not share that session with agent turns. The [agent bridge](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/agent/src/gate_log.rs#L53-L66)
uses `GateFactLog`, whose [fold](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/gates/src/facts.rs#L753-L766)
ignores results without a matching model tool use. The adapter uses the lower-level gate API,
not `FactLog::append` or a fabricated model turn.

Gate mode rejects missing sessions, epoch changes, history gaps and compaction. Replay can
recover a confirmed result after a lost acknowledgment. Recovery retains the full reservation.
A pending guard without a matching receipt requires external reconciliation. Never reset it
from workspace contents.

The worker checks the gate epoch and pending sequence again immediately before each conditional
workspace commit. A takeover during a blob read fences the writer. The gate and workspace stores
share no atomic operation. All owners must hold the same directory lock through publication.
Do not allow independent gate claims or remote writers to bypass this lock for takeover.

## Private SQLite gates

Enable `sqlite` only for a dedicated log on a blocking host thread. Open `sqlite::Home`
in an existing private directory and pass `home.store()` to `Workspace::with_gates`.
Use one binding and a stable database path. Never replace the database under open handles.

Run each job to completion under the same journal lock across all processes. Never abandon
a queued operation. Drop all owners and store handles before `home.close()`. If a handle
remains, release it and retry close before reopening. The [simulator](../../bench/mounts/sim/mounts.rs)
shows this lifecycle.

The reader runs Nanocode's standalone tip query on a fresh WAL snapshot per check. It caches
the statement, never the result. SQLite uses a 256 KiB cache target, no mmap and a 10 s busy
timeout. Nanocode still decodes the tip and runs all writes with full synchronization.

## Integration evidence

`cargo test --locked --offline` ran 18 cases on Linux. Two writes produced four
`MemoryGates` appends. Replay returned `AB` at revision 1 without another append. A new
read returned `ABC` at revision 2. A lost intent acknowledgment left the workspace at revision 0.

Both modes refused a fresh ID after an ambiguous workspace commit. Both retried the same
append after a 2-byte grant grew to 1,024 bytes. The cases reopen workers, not processes.
They cover `MemoryGates` and `MemStore`. With `--all-features`, a nineteenth case compares
SQLite tips with a separate Nanocode connection before creation and at heads 0, 2, 4 and 6.
A gate takeover fences the runtime even when
the local claim stays unchanged. The [process checks](../../bench/mounts/sim/) exercise
SQLite persistence and live takeover. Neither suite covers power loss or distributed leases.

## Upstream limits

* [Runtime jobs](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/workspace/src/worker.rs#L23-L39)
  lack versioned reads, conditional writes and effect IDs. A runtime handle alone cannot serve this mount.
* [Append](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/fs.rs#L644-L695)
  awaits a blob before [commit](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/fs.rs#L507-L524)
  samples the mutable manifest. The adapter instead builds a `Batch` from the original manifest.
  It allows one fresh lookup after a missing blob or definite stale append refusal. It rejects links and revision overflow.
* [SharedJournal](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/cell-journal/src/lib.rs#L89-L166)
  publishes in-memory cell events. It cannot fence owners or persist workspace receipts.
  The adapter owns the file-effect journal. No atomic transaction joins that journal and the workspace.

Bulk recovery requires the original ordered requests and stable IDs. The SDK walks the list
again. The worker returns confirmed receipts without dispatch and stops at an unresolved intent.
The mount provides no bulk transaction or batch identity.
