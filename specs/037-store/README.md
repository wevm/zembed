# 037. Durable store

**The proposed `Os.Store` persists immutable blocks and atomically selects one machine head.**

## Motivation

A driver can lose a commit reply and wake after another driver advances the head.
The latest bytes no longer identify the earlier winner. Even proof that a dispatch won
cannot authorize a second send.

## Design

### The host supplies the store

The application chooses the instance and job IDs before submission. It binds the store to
one authenticated tenant. Only the trusted host holds this capability. A guest, program or
scoped view cannot select a tenant, read a checkpoint or replace a head.

```ts
// Proposed TypeScript API. The application supplies a tenant-bound store.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const config = { id: 'project-42', store, programs: [javascript()] }
const os = await Os.create(config)
await os.spawn({ id: 'run-8', language: 'js', source: 'text(6 * 7)' })

// In a replacement driver after an authorized takeover or handoff:
const next = await Os.restore(config)
const job = await next.job({ id: 'run-8' })
const result = await job.wait()
```

Pass `id` and `store` together or omit both for an in-memory machine. `Os.restore` requires
both. The machine ID selects a private `/work` tree and its jobs. The job ID selects one run.

Closing an owner never deletes its durable head. Nanocode's live `/w` keeps its own worker,
[volume protocol](../034-volume/README.md) and journal outside this transaction.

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
The token changes on every swap. The owner epoch changes on a claim. Only a visible tree
change advances the file revision. A checkpoint alone cannot invalidate a reviewed edit.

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

### Retention and limits

Bound head size, staged bytes, journal growth, witnesses and receipts. Reserve room before
admission and dispatch. Refuse new work before losing required evidence. Comparison witnesses
may expire into `uncertain`. Required job receipts and unresolved effects must survive eviction.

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

# Run with Node 24 from the repository root. The second probe needs the cell hosts.
node specs/037-store/dst/run.ts
node specs/037-store/dst/cells.ts
```

The [SQLite probe](dst/run.ts) kills a writer after commit but before its caller receives
the reply. P wins in one run and Q in another. R then wins in both. Both reads return R at
token 3. Retrying P against token 1 returns `replayed` and `conflict`, respectively.

After witness eviction both return `uncertain`. Two competing processes also submit equal
or different bytes. Exactly one receives `stored`. A refused witness insert leaves the head
unchanged. The probe checks isolation and rejects missing or zeroed blocks even when SQLite
reports `integrity_check=ok`.

Build the [native and Wasm hosts](../034-volume/README.md#verification) first. The [cell probe](dst/cells.ts)
saves a real JS snapshot at a pending append and kills the driver at each cut below.
Each host starts once per cut. Only a recorded reply resumes the cell on the opposite host.

| `SIGKILL` after | Separate file | Recovery |
| --- | --- | --- |
| Takeover blocks the old dispatcher | `A` | `uncertain` |
| Acceptance, before append | `A` | `uncertain` |
| Append, before reply commit | `AB` | `uncertain` |
| A second dispatcher receives `replayed` after the append | `AB` | `uncertain` |
| Reply commit | `AB` | The cell prints `appended at 1`. |

The [test adapter](dst/sqlite.ts) trusts local fixtures and keeps two witnesses per instance.
These checks cover process loss with a surviving database. They do not cover a production
`Os`, power loss, rollback, replication, remote fencing or portable shell and Python stacks.

## References

- [Private file maps](../035-files/README.md#space-and-lifetime) and [handoff](../036-handoff/README.md)
- [SQLite transactions](https://sqlite.org/lang_transaction.html) and [synchronous mode](https://sqlite.org/pragma.html#pragma_synchronous)

[stage]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/sql.rs#L651-L704
[commit]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/sql.rs#L758-L805

[Specs](../README.md)
