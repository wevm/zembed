# 037. Durable store

**The proposed `Os.Store` persists immutable blocks and atomically selects one machine head.**

## Motivation

A driver can lose a commit reply and wake after another driver advances the head.
The latest bytes no longer identify the earlier winner. Even proof that a dispatch won
cannot authorize a second send.

## Design

### Machine identity

`Os.create()` starts fresh in memory. Pass `store` to recover execution and private `/work`
across owners. With a store, `Os.create` and `Os.restore` select `default` within its tenant
unless the host specifies `id`. The owner exposes the resolved name as read-only `os.id`.

```ts
// Proposed TypeScript API. Hand off a machine in a dedicated local database.
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'
import { sqlite } from 'zembed/stores'

using db = new DatabaseSync('agent.db')
const os = await Os.create({ store: sqlite(db), programs: [javascript()] })
try {
  await os.spawn({ id: 'run-8', command: 'js', args: ['-e', 'text(6 * 7)'] })
  await os.suspend()
} finally {
  await os.close()
}

// The next owner can also open the same file in another process.
const next = await Os.restore({ store: sqlite(db), programs: [javascript()] })
try {
  const job = await next.getJob({ id: 'run-8' })
  console.log((await job.wait()).output)
} finally {
  await next.close()
}
```

To share a store, pass `id: 'project-42'` on both calls. Each machine has its own `/work`,
jobs and receipts. `run-8` identifies one job. Supply the job ID before submission if the
caller must find that job after a lost reply.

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

### A store and a live volume

The host can [combine `store` and `mounts`](../033-kernel/README.md#stores-and-mounts).
The store selects the private root and the continuation. Each provider selects its own live
revision. Neither a head swap nor a private receipt commits a mounted write.

Record the [mount bindings](../036-handoff/README.md#mounts-on-restore) and pending effect IDs
in the authenticated head. Persist each exact outcome or pin an immutable journal reference
through its last possible delivery. A path and the latest revision cannot replace read bytes.

For Nanocode, use its existing journal as the authority for `/w`. Bind the machine's wait to
that journal entry. Do not copy the live tree or open another journal that can authorize the
same call. A files-only host can omit the machine store entirely.

Before dispatch, save the waiting checkpoint and intent. Before delivery, persist the
provider's reply, then commit its reference and delivery position. If the driver dies between
those commits, reconcile by effect ID. Never infer success from a head swap or resend the call.

### Built-in stores

The proposed [`zembed/stores` factories](stores.d.ts) live in the host. Importing `Os` adds
no database driver to the engine or Wasm image. All stores use the same four operations.
The lifetime of the backing data determines which failures a machine can survive.

| Factory | Survives | Write boundary |
| --- | --- | --- |
| `memory()` | A new owner with the same store object, never process loss | Copy bytes and replace the head and witness together without a yield. Each factory call starts empty. |
| `sqlite(db)` | A replacement process on the same local database | Lock with `BEGIN IMMEDIATE`, compare and update both rows, then acknowledge after `COMMIT`. Use WAL and `synchronous=FULL`. |
| `await indexedDb({ name: 'agent' })` | A reload in the same origin and storage partition while the browser retains the database | Use one [read-write transaction][idb] for the head and witness. Request strict durability. Wait for `complete`, never a request's `success`. |

The host binds each store to one authenticated tenant. Use `sqlite(db, { tenant })` on a
shared database. Omission selects a separate namespace for a dedicated file. Reject an empty
tenant. A browser database name alone cannot isolate scripts on the same origin.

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

The [adapter types](Os.d.ts) describe the host boundary. The driver owns the checkpoint
format and recovery decisions. The store sees opaque bytes and tokens. Use the same semantics
in Zig, Rust and TypeScript.

| Operation | Contract |
| --- | --- |
| `load(id)` | Return the latest consistent `{ head, token }` pair. Only absence returns `null`. |
| `writeBlock({ id, digest, data })` | Verify the digest and persist immutable bytes before acknowledgment. An identical put succeeds. Never overwrite different bytes. |
| `readBlock({ id, digest })` | Verify and return the bytes. Reject missing or damaged data. Only the file map can declare a sparse range. |
| `compareExchange({ id, expected, head })` | Install the exact bytes if the token matches. Explicit `null` requires absence. Return an `Exchange` below. |

Scope every lookup to the tenant and instance. Never recycle an instance ID or reset tokens.
Serialize reads and swaps of one head in real time. Return owned copies. Callers keep input
bytes stable until completion. Never retain a borrowed Wasm view across a yield.

Use lowercase SHA-256 hex for blocks. Authenticate the versioned head separately. Bind it to
the tenant, instance, owner, program images, grants, limits, charges and deadline. Its roots
select the [published tree, checkpoint, journal and receipts](../036-handoff/README.md#the-durable-head).

Persist every referenced block before the swap. Keep large values outside the bounded head.
The token changes on every swap. The owner epoch changes on a claim. Only a visible private
tree change advances the private revision. A checkpoint alone cannot invalidate a reviewed edit.

### The winner at the original token

Freeze the entire proposal before submission, including a distinct claim identity for each
contender. A witness records which head digest won at one predecessor, including absence.
Commit both rows below or neither. The digest assumes collision resistance and grants no rights.

```text
One transaction, after the expected token matches:
  (tenant, instance)                  -> fresh token, exact head bytes
  (tenant, instance, previous token)  -> SHA-256 of those bytes
```

| Exchange | Evidence | Driver action |
| --- | --- | --- |
| `stored` | This call installed the head. Only this result carries a fresh `token`. | Use that token for the next conditional write. |
| `replayed` | The same bytes won earlier at `expected`. | Reload. The witness grants no work. |
| `conflict` | Different bytes won at `expected`. | Discard the stale plan. Never silently rebase it. |
| `uncertain` | The store lacks evidence of the winner. | Stop and reconcile by job and effect ID. |

Reject invalid input, corruption and exhausted tokens. Never report a timeout as a conflict.
If a write might have committed, stop dispatch. An identical resubmission can still commit
if the first request never arrived. Repeat it only while that exact decision remains authorized.

After driver loss, load the current head and follow the [recovery order](../036-handoff/README.md#recovery-order).
Do not reconstruct a lost proposal from the latest head. A witness proves a storage decision.
A job receipt proves a terminal result. Only exact effect evidence can settle an external call.

### Private edit receipts

A [direct edit][edit] on `/work` can outlive the comparison witness for its head change.
Keep its answer in the machine head, separate from job receipts. The driver implements this
protocol with the same four store operations. It does not cover live `/w` effects.

Scope each stream to the authenticated tenant, machine and caller. Allow one outstanding
request per stream. Start at sequence 1. Before sending N+1, the caller must durably save
result N. Accepting N+1 retires N and replaces its slot in the same head change.

1. Check ownership and current authority over the original target before disclosing a receipt.
2. For the saved sequence, compare the exact input before checking the current file version.
   Bind the operation, volume, path, original `ifVersion`, edit bytes and options. Return the
   saved result on a match or reject with `mismatch`.
3. Reject older numbers as `retired` and skipped numbers as `gap`. Never wrap the sequence
   or reassign a stream identity.
4. For the next sequence, require an idle machine. Check the caller's version and stage any new blocks.
5. Publish the root, revision and receipt in one conditional head change. A file conflict saves
   its answer and advances only the store token. A lost swap race commits no receipt for the loser.

If the swap reply disappears, reload and check the slot again. Only a new request can use a
new `ifVersion`. Bound the number of streams and bytes per slot. Refuse new work on exhaustion
rather than evict an unacknowledged answer or forget the last sequence.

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

A failed proposal may leave unreachable blocks. Start with offline reclamation only. Stop
readers and writers and preserve all roots, including open files, forks, staged changes and
checkpoints. Keep deletion outside the adapter's four operations.

## Laws and invariants

S1 through S5 constrain one instance under serialized exchanges. They assume a surviving
store, trusted drivers and unique tokens. They make no progress guarantee.

- **S1. Only the current predecessor can advance the head.** Inv `Serial`. Mutation `spec:stale`.
- **S2. A swap preserves the winning witnesses in its window.** Inv `Paired`. Mutation `spec:split`.
- **S3. A retained winner decides the retry.** Inv `Historical`. Mutation `spec:latest`.
- **S4. An expired witness leaves uncertainty.** Inv `Expired`. Mutation `spec:guess`.
- **S5. Only a fresh swap issues a token.** Inv `FreshOnly`. Mutation `spec:grant`.

## Alternatives

Comparing only the current bytes loses the original decision after a second write. A single
success status for both fresh and historical commits lets two dispatchers send one call twice.
Keeping every proposal forever would grow storage with each checkpoint.

Nanocode's SQL adapter [stages objects][stage] before a [conditional transaction][commit].
The private machine also needs a durable witness because it can lose the transaction reply.
It does not need a database transaction around the guest or a remote tool.

## Verification

[Store.tla](tla/Store.tla) models three distinct proposals, up to four swaps and the last
two witnesses. TLC reached 1,399 states at depth 6. Five faults violate their respective laws.
Three witnesses require replay and conflict at the same final head, then uncertainty after eviction.

[Store.lean](lean/Store.lean) proves fresh token issuance and original-winner lookup for
arbitrary finite histories and retention boundaries. It also proves that the latest token and
bytes alone cannot classify every retry. The proofs assume exact byte comparison and no wrap.

```sh
# Check the model and proofs with the pinned tools.
zig build spec trace -Dpackets=store -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"

# Run the storage probes with Node 24 from the repository root.
node specs/037-store/dst/run.ts
node specs/037-store/dst/edit.ts

# Build the native and Wasm hosts before these two probes.
node specs/037-store/dst/cells.ts
node specs/037-store/dst/order.ts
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
loses the second answer. The probe also rejects changed input, skipped numbers and retired requests.
It does not exercise authentication or races between edit submitters.

Build the [native and Wasm hosts](../034-volume/README.md#verification) first. The [cell probe](dst/cells.ts)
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

- [Private file maps](../035-files/README.md#space-and-lifetime) and [handoff](../036-handoff/README.md)
- [SQLite transactions](https://sqlite.org/lang_transaction.html) and [synchronous mode](https://sqlite.org/pragma.html#pragma_synchronous)
- [Zeptos host adapters](https://github.com/wevm/zeptos/blob/27110553b50951807202c26e2181f8cf8079c08f/bindings/ts/src/Store.ts#L126-L458) for memory, SQLite, Postgres and Durable Objects

[idb]: https://www.w3.org/TR/IndexedDB-3/#transaction-lifetime
[object]: https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/#transactionsync
[edit]: ../034-volume/README.md#direct-private-edits
[nfs]: https://github.com/torvalds/linux/blob/adc218676eef25575469234709c2d87185ca223a/fs/nfsd/nfs4state.c#L3681-L3696
[persistent]: https://www.rfc-editor.org/rfc/rfc8881.html#section-2.10.6.5
[order]: ../036-handoff/README.md#verification
[takeover]: ../036-handoff/README.md#planned-handoff-and-crash-takeover
[stage]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/sql.rs#L651-L704
[commit]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/sql.rs#L758-L805

[Specs](../README.md)
