# 005. Durable store

**`Os.Store` persists immutable blocks and atomically selects one machine head.**

The SDK restores private files and guarded edit and review receipts. The file store excludes
jobs, live mounts and external effects. JavaScript starts fresh after `Os.restore`.

## Motivation

A driver can lose a commit reply and wake after another driver advances the head.
The latest bytes no longer identify the earlier winner. Even proof that a dispatch won
cannot authorize a second send.

## Design

### Machine identity

`Os.create()` starts fresh in memory. Pass `store` to recover private `/work`
across owners. With a store, `Os.create` and `Os.restore` select `default` within its tenant
unless the host specifies `id`. The owner exposes the resolved name as read-only `os.id`.

Each machine in a shared store has its own `/work` and receipts. Use the same machine ID,
working directory and file grants for creation and restore. A new claim invalidates the old
owner's file access. It cannot cancel an external operation.

| Call | Selected machine | Guard |
| --- | --- | --- |
| `Os.create()` | A new private tree on every call | No store, ID or restore handle. |
| `Os.create({ store })` | `default` | Create only. An existing machine returns `already-exists`. |
| `Os.restore({ store })` | `default` | Claim only. Absence returns `not-found`, even with one named machine. |
| Either call with `{ id, store }` | Exactly `id` | Apply the same guard to that name only. |

Resolve the ID before any adapter call. Reject an empty or malformed string, `null` or an ID
without a store. Compare names exactly, without case folding or normalization. A machine ID
never grants ownership. Check [authority and identity][takeover] before takeover.

A driver can die after creation commits but before the caller learns a generated ID.
Selecting the newest machine could claim a peer's work. A stable name lets the host locate
the head without listing machines or retrying creation.

### A store and a live volume (proposal)

The host can [combine `store` and `mounts`](../001-kernel/README.md#stores-and-mounts).
The store selects the private root and the continuation. Each provider selects its own live
revision. Neither a head swap nor a private receipt commits a mounted write.

Record the [mount bindings](../004-handoff/README.md#mounts-on-restore) and pending effect IDs
in the authenticated head. Persist each exact outcome or pin an immutable journal reference
through its last possible delivery. A path and the latest revision cannot replace read bytes.

Bind each wait on a live volume to one entry in the host's effect journal. If the provider
already journals dispatches, use that journal. Never copy the live tree or let a second
journal authorize the same call. A files-only host can omit the machine store.

Before dispatch, save the waiting checkpoint and intent. Before delivery, persist the
provider's reply, then commit its reference and delivery position. If the driver dies between
those commits, reconcile by effect ID. Never infer success from a head swap or resend the call.

### Built-in stores

The [`zembed/stores` factories](../../../bindings/ts/src/stores/index.ts) live in the host. Importing `Os` adds
no database driver to the engine or Wasm image. All stores use the same four operations.
The lifetime of the backing data determines which failures a machine can survive.

| Factory | Survives | Write boundary |
| --- | --- | --- |
| `memory()` | A new owner with the same store object, never process loss | Copy bytes and replace the head and witness together without a yield. Each factory call starts empty. |
| `sqlite(db, { key })` | A replacement process with the same local database and key | Lock with `BEGIN IMMEDIATE`, compare and update the head and witness, then acknowledge after `COMMIT`. Use WAL and `synchronous=FULL`. |
| `await indexedDb({ key, name: 'agent' })` | A reload in the same origin and storage partition while the browser retains the database | Use one [read-write transaction][idb] for the head and witness. Request strict durability. Wait for `complete`, never a request's `success`. |

The host dedicates one database and one random 32-byte key to each tenant. Keep the key
outside the database. The MAC authenticates the head but cannot encrypt data or detect
rollback to an earlier valid database. IDs within a tenant do not isolate tenants.

Only the trusted host holds the store. A guest, program or scoped view cannot select a tenant,
read a checkpoint or replace a head. Reserve the SQLite connection for the adapter so no outer
transaction can roll back an acknowledged write.

Keep blocking SQLite calls off the driver loop. A lock holder may need that loop to release
the lock. Bound waits by the remaining deadline. Retry a lock refusal only when the transaction
could not have committed.

`os.close()` never deletes a machine or closes a shared store. After the last owner stops,
the host closes its SQLite connection or calls `store.close()` on the IndexedDB adapter.
On `versionchange`, close old browser connections. Reopen and validate before another claim.

Refuse unavailable storage, quota failures and incompatible schemas. Never switch to memory
or create a replacement during restore. Browser eviction, database rollback and disk loss
lie outside the recovery guarantee. Never infer that an external call did not run from missing data.

Keep the same contract on Zig, Rust and TypeScript. Native hosts can supply SQLite. A Wasm
host can supply browser storage or its own adapter.

For a server, the next candidates are `postgres(pool, { tenant })` and `durableObject(ctx.storage)`.
Postgres needs a transaction lock even for an absent head. A SQLite-backed Durable Object
can use [`transactionSync`][object] and await `sync()` before acknowledgment. Neither belongs
in the first set of factories.

### Four operations

The [adapter types](../../../bindings/ts/src/Os.ts) describe the host boundary. The driver owns the checkpoint
format and recovery decisions. The store sees opaque bytes and tokens. Use the same semantics
in Zig, Rust and TypeScript.

| Operation | Contract |
| --- | --- |
| `load(id)` | Return the latest consistent `{ head, token }` pair. Only absence returns `null`. |
| `writeBlocks({ id, blocks })` | Persist the bounded batch under the driver's digests before acknowledgment. An identical put succeeds. Never overwrite different bytes. |
| `readBlock({ id, digest })` | Return owned bytes or reject a missing block. The driver verifies every digest before use. |
| `compareExchangeHead({ id, expected, expectedHead, head, blocks })` | Compare the token and predecessor bytes inside the transaction. Two nulls require absence. Install the new head and final batch together. |

Scope every lookup to the tenant and instance. Never recycle an instance ID or reset tokens.
Serialize reads and swaps of one head in real time. Return owned copies. Callers keep input
bytes stable until completion. Never retain a borrowed Wasm view across a yield.

Use raw 32-byte SHA-256 digests for blocks. The [private file codec](../../../src/files/storage.zig)
authenticates the `ZFS1` head with HMAC-SHA256. It binds the ID, directory, file grants,
incarnation, owner epoch, revision, catalog digest and receipts under the tenant key.

Limit a head to 4 KiB and a batch to 256 blocks. A `DIR1` catalog maps names to `IDX1` leaves.
Each leaf references up to 32 pieces. Verify every block, byte length and newline count before
claiming ownership. No older root can substitute for missing data.

`DIR2` also preserves empty directories. Rename and removal rewrite only the catalog.
A patch encodes the changed files, then publishes one catalog and revision for all targets.
Scans, handle operations, failed patches and same-name renames leave the head unchanged.

`zig build wasm-fs` produces a 60,313-byte store with file operations (26,931 bytes at gzip
level 9). A lazy load of the separate file image would start at 48,740 bytes and add 40,949
bytes on demand, for 89,689 bytes total (40,544 compressed).

Both standalone modules export their own memory. The split would need another protocol to
share live cursors, detached pages and pending proposals. The combined image keeps one owner
and saves 29,376 bytes once a host uses both features.

The [proposed job checkpoint](../004-handoff/README.md#the-durable-head) must also bind
program images, limits, charges, deadline, journal and job receipts.

Persist bulk data first. A local transaction can include the final batch with the head and
witness. A split store must persist that batch before the swap. Neither may expose a head
with missing data. Never hold the writer lock across guest work, callbacks or remote waits.

| Identity | Changes on |
| --- | --- |
| Volume incarnation | Creation of a distinct private tree, even under the same name in another store |
| Published revision | Each visible mutation, even a return to earlier bytes |
| Owner epoch | Each claim, including takeover after driver loss |
| Store token | Every successful exchange, even a checkpoint or a recorded conflict |

A checkpoint alone cannot invalidate a reviewed edit. Never use a process address or a
fresh owner handle as the identity of a stored file observation.

### The winner at the original token

Freeze the entire proposal before submission, including a distinct claim identity for each
contender. A witness identifies the winning head at one predecessor, including absence.
Commit both logical records below or neither. A witness grants no rights.

```text
One transaction, after the expected token matches:
  (tenant, instance)                  -> fresh token, exact head bytes
  (tenant, instance, previous token)  -> exact head bytes or their SHA-256 digest
```

SQLite retains the current and previous heads in one row. Their tokens advance by one.
The native memory store retains two digests instead and assumes collision resistance.

| Exchange | Evidence | Driver action |
| --- | --- | --- |
| `stored` | This call installed the head. Only this result carries a fresh `token`. | Use that token for the next conditional write. |
| `replayed` | The same bytes won earlier at `expected`. | Reload. The witness grants no work. |
| `conflict` | Different bytes won at `expected`. | Discard the stale plan. Never silently rebase it. |
| `uncertain` | The store lacks evidence of the winner. | Stop and reconcile by job and effect ID. |

Reject invalid input, corruption and exhausted tokens. Never report a timeout as a conflict.
If a write might have committed, stop dispatch. An identical resubmission can still commit
if the first request never arrived. Repeat it only while that exact decision remains authorized.

After driver loss, load the current head and follow the [recovery order](../004-handoff/README.md#recovery-order).
Do not reconstruct a lost proposal from the latest head. A witness proves a storage decision.
A job receipt proves a terminal result. Only exact effect evidence can settle an external call.

### Private edit receipts

[Fork publication](../007-forks/README.md) shares the edit streams. The input digest binds the
machine, `apply` and the complete review. Removing a file cannot retire another stream's edit receipt.

A [direct edit][edit] on `/work` can outlive the comparison witness for its head change.
Keep its answer in the machine head, separate from job receipts. The driver implements this
protocol with the same four store operations. It does not cover effects on live mounts.

The host assigns at most 32 distinct streams per machine and keeps each private to one caller.
Names occupy 1 to 255 UTF-8 bytes without NUL. Sequences fit in 32 bits. Allow one outstanding
request per stream. Start at sequence 1. Before sending N+1, the caller must durably save
result N. Accepting N+1 retires N and replaces its slot in the same head change.

1. Check ownership and current authority over the original target before disclosing a receipt.
2. For the saved sequence, compare the exact input before checking the current file version.
   Bind the operation, volume, original `file` reference, edit bytes and options. Include the
   path, version, byte range and coverage. Return the saved result on a match or reject with `mismatch`.
3. Reject older numbers as `retired` and skipped numbers as `gap`. Never wrap the sequence
   or reassign a stream identity.
4. For the next sequence, require an idle machine. Check the caller's version and stage any new blocks.
5. Publish the root, revision and receipt in one conditional head change. A file conflict saves
   its answer and advances only the store token. A lost swap race commits no receipt for the loser.

If the swap reply disappears, reload and check the slot again. Only a new request can use a
different file reference. Bound the number of streams and bytes per slot. Refuse new work on
exhaustion rather than evict an unacknowledged answer or forget the last sequence.

[Linux NFS][nfs] checks a slot and sequence. [RFC 8881 §2.10.6.5][persistent] requires a
persistent session to store its reply atomically with the operation. Here one slot per stream
bounds retained answers without an extra acknowledgment call.

### Dispatch and takeover

The trusted dispatcher validates the owner epoch, current rights and exact pending effect
against one head. It proposes a change from intent to accepted using that head's token.
Takeover competes for the same token. Only `stored` for that acceptance permits one send.

If takeover wins first, the former driver cannot send. If acceptance wins first, the call may
finish after takeover. A new owner can reconcile a matching provider receipt. An unresolved
intent or acceptance remains `uncertain`, even when the file contains the expected bytes.

A local ownership check followed by an unguarded send leaves a race. Require an equivalent
fence at any separate dispatcher or refuse automatic takeover. The store cannot revoke a
request that already left the host.

Acceptance can precede the send by an arbitrary pause. Before allowing conflicting work,
require the destination to reject the old epoch atomically with its write. Otherwise block
that work until reconciliation rules out a late write. Cancellation alone cannot do this.

### Retention and limits

Bound head size, staged bytes, journal growth, witnesses and receipts. Reserve room before
admission and dispatch. Refuse new work before losing required evidence. Comparison witnesses
may expire into `uncertain`. Required job receipts and unresolved effects must survive eviction.

Reserve recovery space across all machines that share storage. Count abandoned blocks and
the space to publish the outcome. If storage still fails after an external effect, stop dispatch.
Without exact evidence, recover as `uncertain`.

The built-in stores retain old blocks. Memory limits each store to 1,024 machines and
256 MiB of block charges. Each distinct block costs its length plus 64 bytes. SQLite
grows with distinct blocks until the host runs out of space.

A failed proposal may leave unreachable blocks. Start with offline reclamation only. Stop
readers and writers and preserve all roots, including open files, forks, staged changes and
checkpoints. Keep deletion outside the adapter's four operations.

## Laws and invariants

S1 through S6 constrain one instance under serialized exchanges. They assume a surviving
store, trusted drivers and unique tokens. They make no progress guarantee.

- **S1. Only the current predecessor can advance the head.** Inv `Serial`. Mutation `spec:stale`.
- **S2. A swap preserves the winning witnesses in its window.** Inv `Paired`. Mutation `spec:split`.
- **S3. A retained winner decides the retry.** Inv `Historical`. Mutation `spec:latest`.
- **S4. An expired witness leaves uncertainty.** Inv `Expired`. Mutation `spec:guess`.
- **S5. Only a fresh swap issues a token.** Inv `FreshOnly`. Mutation `spec:grant`.
- **S6. The selected head references durable data.** Inv `Reachable`. Mutation `spec:early`.

## Alternatives

Comparing only the current bytes loses the original decision after a second write. A single
success status for both fresh and historical commits lets two dispatchers send one call twice.
Keeping every proposal forever would grow storage with each checkpoint.

One transaction per object adds a durability barrier to each insert. A single unbounded
transaction instead delays competing writers. Use bounded staging and allow small proposals
to fit in the final transaction.

## Verification

The [SDK crash test](research/evidence/publication.md#the-sdk-recovers-the-same-edit-across-three-hosts)
cuts the writer at five points. Zig, Rust and Wasm recover one guarded edit from SQLite.
The probes below also cover proposed contracts beyond private files.

[Store.tla](tla/Store.tla) models three distinct proposals, up to four swaps and the last
two witnesses. Six faults violate their respective laws.
Three witnesses require replay and conflict at the same final head, then uncertainty after eviction.

[Store.lean](lean/Store.lean) proves fresh token issuance and original-winner lookup for
arbitrary finite histories and retention boundaries. The latest token and bytes alone cannot
classify every retry. The proofs assume exact byte comparison and no wrap.

`guardedFresh` requires both the previous token and exact predecessor for a new publication.
The proof covers a replacement with the same token and different bytes. It assumes an atomic
comparison and excludes rollback to an identical predecessor.

```sh
# Check the model and proofs with the pinned tools.
zig build spec trace -Dpackets=store -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"

# Run the storage probes with Node 24 from the repository root.
node specs/core/005-store/dst/run.ts
node specs/core/005-store/dst/edit.ts

# Build the native and Wasm hosts before these two probes.
node specs/core/005-store/dst/cells.ts
node specs/core/005-store/dst/order.ts
```

The [SQLite probe](dst/run.ts) kills a writer after commit but before its caller receives
the reply. At creation, a replacement driver opens the database and creates `project-42`.
Omitting the ID still loads the original `default` head. Neither another tenant nor the
dedicated namespace can read it.

At update, P wins in one run and Q in another. R then wins in both. Both reads return R at
token 3. Retrying P against token 1 returns `replayed` and `conflict`, respectively.

After witness eviction both return `uncertain`. Two competing processes also submit equal
or different bytes. Exactly one receives `stored`. A refused witness insert leaves the head
unchanged. The probe checks isolation and rejects missing or zeroed blocks even when SQLite
reports `integrity_check=ok`.

The [private edit probe](dst/edit.ts) uses two authorized callers in sequence, one slot each.
Both histories write `A`, `X`, `Y`, `A`. Both reach revision 4 and token 4 after the witness
for token 1 expires. The caller retries its request for `A` to `X` at revision 1.

| Writer dies | Who wrote `X` | Answer on retry | Token after retry |
| --- | --- | --- | --- |
| After staging, before commit | Peer | `conflict` at revision 4 | 5, to record the conflict |
| After commit, before reply | Caller | `committed` at revision 2 | 4, from the saved receipt |

Neither retry changes the file. Checking the version first or saving the receipt separately
loses the second answer. Changing the path, version, either byte offset or the whole-file flag
returns `mismatch`. The probe also rejects skipped numbers and retired requests. It does not
exercise authentication, range validation or races between edit submitters.

Build the [native and Wasm hosts](../002-volume/README.md#verification) first. The [cell probe](dst/cells.ts)
saves a JS snapshot at a pending append and kills the driver. Six schedules start on each
host. Only a recorded reply resumes the cell on the opposite host.

| Schedule | Separate file | Recovery |
| --- | --- | --- |
| Kill after takeover blocks the old dispatcher | `A` | `uncertain` |
| Kill after acceptance, before append | `A` | `uncertain` |
| Kill after append, before reply commit | `AB` | `uncertain` |
| Kill after a second dispatcher receives `replayed` | `AB` | `uncertain` |
| Kill after reply commit | `AB` | The cell prints `AB/AB`. |
| Kill after reply commit, then a peer appends `C` | `ABC` | The cell prints `AB/ABC`. |

In the last schedule, the test driver first refuses missing, moved, extra, cross-tenant and
replacement mounts. The token and head stay unchanged. The original binding still works after
the peer write. The probe uses local identity records, not a provider authentication service.

The [delivery probe](dst/order.ts) checks the [next edit after a transfer][order]. The
following separate SQLite experiments define release checks for the production adapter:

| Experiment | Observation | Required behavior |
| --- | --- | --- |
| Pause an accepted append of `B`. Let the new owner write `C`. | The old writer changed `AC` to `ACB` despite losing its head swap. | Check the epoch at the destination or block `C`. The epoch check preserved `AC`. |
| Let a peer stage a block on the last free page. | The append succeeded. `SQLITE_FULL` left only the acceptance. | Protect recovery space from peer writes. With the page free, the reply survived reopening. |
| Queue lock release on the driver's own loop. | A synchronous 5 s busy timeout delayed release by 5,014 ms. Immediate refusal took 0.36 ms. | Keep cancellation and deadlines responsive under contention. |

The [test adapter](dst/sqlite.ts) trusts local fixtures and keeps two witnesses per instance.
These checks cover process loss with a surviving database. They do not cover a production
`Os`, power loss, rollback, replication, remote fencing or portable shell and Python stacks.

## References

- [Private file maps](../003-files/README.md#space-and-lifetime) and [handoff](../004-handoff/README.md)
- [SQLite transactions](https://sqlite.org/lang_transaction.html) and [synchronous mode](https://sqlite.org/pragma.html#pragma_synchronous)
- [Zeptos host adapters](https://github.com/wevm/zeptos/blob/27110553b50951807202c26e2181f8cf8079c08f/bindings/ts/src/Store.ts#L126-L458) for memory, SQLite, Postgres and Durable Objects

[idb]: https://www.w3.org/TR/IndexedDB-3/#transaction-lifetime
[object]: https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/#transactionsync
[edit]: ../002-volume/README.md#direct-private-edits
[nfs]: https://github.com/torvalds/linux/blob/adc218676eef25575469234709c2d87185ca223a/fs/nfsd/nfs4state.c#L3681-L3696
[persistent]: https://www.rfc-editor.org/rfc/rfc8881.html#section-2.10.6.5
[order]: ../004-handoff/README.md#verification
[takeover]: ../004-handoff/README.md#planned-handoff-and-crash-takeover

### Research

[Atomic publication of machine checkpoints with immutable blocks](research/README.md)

[Specs](../../README.md)
