# 036. Publication and handoff

**The proposed `Os` recovers a job by ID after driver loss without restarting its command.**

## Motivation

The driver can die before dispatch, after a tool commits or after publication but before the
caller reads the result. All three can look like a disconnect. Recovery needs evidence that
survives the driver, including when the old driver merely paused.

## Design

### The durable head

`Os.create()` starts fresh in memory. `Os.create({ store })` requires an absent head for
the tenant's `default` machine. `Os.restore({ store })` claims that same machine.
Both calls accept an explicit [machine ID](../037-store/README.md#machine-identity).

A memory store supports handoff only while that store survives. A live attached workspace
uses its own [volume protocol](../034-volume/README.md) instead.

The failure boundary is loss of the driver process, including a native host or a Wasm isolate.
Require durable acknowledgments, a linearizable head and an authenticated journal that survives
the driver. The contract assumes the store survives. It does not cover disk loss or rollback.

```text
One durable head per instance, swapped by compareExchange:
writer token -> owner epoch or release
             -> published revision + immutable tree root
             -> active job ID + input + optional checkpoint or no active job
             -> retained receipts + journal cursor + outstanding intents + charges
```

Persist [complete file maps and blocks](../035-files/README.md#space-and-lifetime) first.
Compare the current writer token and replace the head atomically. Never publish a length alone.
The store issues a fresh token on every successful transition. Advance the published revision
only on a visible tree change, even if the tree matches an older revision.

The owner epoch identifies a driver across many head changes. Issue a fresh epoch on each
claim. Never reuse a token, revision or epoch, even after a failed boot. Refuse exhaustion.

On conflict, the losing writer cannot publish. On uncertain acknowledgment, stop dispatch,
reload and reconcile the exact transition before continuing. A newer token alone proves no
particular result. Preserve history or report uncertainty. Retain roots until all references expire.

### Jobs and branches

Admit one top-level job at a time. Persist its ID and exact input before acknowledging admission
or starting work. A caller that could lose this reply supplies the ID in advance. Reuse with
different input fails. Authorized reuse with the same input references the original job or result.

Bind the ID to the tenant and instance. Include program identity, arguments or source, initial
stdin, directory, environment, permissions and limits in the input. Refuse new admissions rather
than discard required evidence or reuse a retired identity.

Descendants share the staged root. Outside reads and forks use the published root. Reject
another job, direct mutation or apply with `busy`. An idle direct mutation publishes separately.
After all descendants stop, commit the terminal receipt and selected root together.

Normal exit publishes staging regardless of code. Every other terminal status drops
staging. A completed publication wins a cancellation race. Journaled external effects survive
either result. Never include job-local `/tmp` in a published tree.

`fork()` pins the parent's identity, revision and published root. The branch receives local
file rights and embedded programs only. No processes, host tools, credentials, live mounts,
journal or pending effects cross. Closing a branch drops its private references.

`diff()` freezes all review entries against the base, including before and after bytes,
metadata, deletes and link groups. Fail on excess size instead of truncating. Retain the
authoritative record outside mutable caller buffers. `apply({ changes })` checks the record,
parent, revision and current rights in one idle publication. Never recompute from the branch.

### Automatic checkpoints

The driver saves checkpoints even without a call to `suspend()`. The host sets a finite work interval
between safe points. At each boundary, stop the entire tree between kernel steps and commit
one checkpoint. Keep the owner and the published root unchanged. A failed save permits no
further work against the proposed state.

Capture every program frame, staged and scratch roots, ready order, descriptor generations,
shared offsets, pipe contents, waits, pending replies, retained output and event cursor.
Include permissions, limits, cumulative charges and the original deadline. Require a portable
continuation from each live adapter, including descendants, before admitting it to durable work.

Each live resource needs one of two representations. Save kernel state by value with internal
references by ID. For an external service, save its binding identity and the exact pending
operation. Never serialize a host descriptor, native stack address, promise or callback.

Distinguish a request that awaits work from a completion that awaits delivery. Capture the
latter with its ticket and result, including a [short write](../033-kernel/README.md) count.
Do not infer progress from the pipe contents. The reader may already have drained them.

Before granting work, durably reserve its bounded allowance. Settle actual use at the next
checkpoint. If a crash loses the count, charge the outstanding reservation in full. Never
reset a deadline on a different clock. Refuse execution if the host cannot bound elapsed time.

| Boundary | Evidence required before crossing it |
| --- | --- |
| Accept stdin or EOF | Save the accepted prefix and stream position before acknowledgment. |
| Expose output | Save the event and continuation first. On redelivery retain the job ID and sequence for deduplication. |
| Dispatch an effect | Commit the waiting tree and intent together. Bind the ID to the job, waiter, provider, operation and exact input. |
| Deliver a reply | Persist the exact outcome first, including failures, partial counts, clock samples and random bytes. |
| Return a terminal result | Commit the receipt, final charges and selected root together. Clear the active job in that transition. |

Only private computation since the last checkpoint may repeat. Bound journal entries and bytes.
Reserve room for the outcome before dispatch. Retire records only once no recoverable state needs
them. A stream observer can receive an event twice.

### Planned handoff and crash takeover

`suspend()` stops admission and atomically releases ownership with its checkpoint. If an adapter
lacks a complete continuation, return `not-checkpointable` and keep the owner active. A cell
snapshot cannot stand in for a shell or Python stack. After release, old waits fail with
`ownership-lost`. Old `close()` releases only local state.

`Os.restore` validates tenant, instance, providers, images, snapshot format, blocks and all
references first. Bind services by identity, never by position. Rebuild shared objects once
before attaching their aliases. Reject a missing binding or an incompatible adapter before
claiming the release. A compatible host can still claim it.

Rebind only current rights within saved rights. Reject unsafe handles. Apply tighter ceilings
to cumulative use. Reject corrupt references or missing blocks as storage errors. Never repair
them by falling back to an older head or by replaying the command.

Claim the validated head once by token before execution. After a crash there is no release.
Require host authorization to replace the owner. Serialize the claim with both head updates
and dispatch admission. If the host cannot fence both, refuse takeover.

Check the epoch and consume the effect's sole dispatch right in one dispatcher operation.
Only [fresh acceptance](../037-store/README.md#dispatch-and-takeover) permits a send.
An earlier dispatch can still complete. Its reply can supply evidence but cannot wake the
former owner.

Keep the effect ID across transfer. Retire old wake tickets and issue replacements in the new
epoch. Deliver each saved completion to its original waiter once. Never match two concurrent
calls by name and arguments alone.

### Recovery order

`job({ id })` recovers the live handle or its retained receipt. Reconcile the journal before
new dispatch. Consult provider evidence only for the exact saved operation. Apply the first
matching row to a validated head.

| Durable evidence | Decision |
| --- | --- |
| Terminal receipt, even if its acknowledgment vanished | Return it unchanged. Never publish again. |
| Any unresolved intent, even without proof of dispatch | Stop with `uncertain` and the effect IDs. Never send those calls again. |
| No usable continuation, for example before the first checkpoint | Stop with `interrupted`. Never start the command again. |
| Checkpoint with recorded outcomes | Supply the exact replies to their saved waiters and continue. |
| Checkpoint without outstanding work | Resume the saved ready queue under the remaining limits. |

Recheck the head and journal cursor when committing a decision. Late evidence may settle the
effect journal but cannot rewrite a terminal receipt. At most one dispatch can mean none.

## Laws and invariants

H1 through H8 constrain reachable heads and admission of an idle review. H9 through H12
constrain the cut around a single effect. Both models check safety, not eventual recovery.

- **H1. A checkpoint does not publish staging.** Inv `Visible`. Mutation `spec:publish`.
- **H2. A terminal transition retains its receipt.** Inv `Paired`. Mutation `spec:split`.
- **H3. A fork starts at a published root.** Inv `Isolated`. Mutation `spec:leak`.
- **H4. Apply uses only reviewed bytes.** Inv `Reviewed`. Mutation `spec:live`.
- **H5. Reverting bytes never revives a stale review.** Inv `Fresh`. Mutation `spec:digest`.
- **H6. A token change alone cannot stale a review.** Inv `NoFalseConflict`. Mutation `spec:stamp`.
- **H7. At most one restore claims a release.** Inv `Exclusive`. Mutation `spec:double`.
- **H8. A former writer cannot publish.** Inv `Fenced`. Mutation `spec:unfenced`.
- **H9. An intent pins its checkpoint.** Inv `Checkpointed`. Mutation `spec:gap`.
- **H10. A former owner cannot dispatch.** Inv `Authorized`. Mutation `spec:dispatch`.
- **H11. Takeover preserves the charge.** Inv `Debited`. Mutation `spec:refund`.
- **H12. Only a recorded reply permits normal exit past a call.** Inv `Evidence`. Mutation `spec:guess`.

## Alternatives

One counter rejects valid reviews after a handoff. A content hash misses intervening writes.
Separate updates to files and results allow a crash to expose one without the other.
Cloning a running job duplicates authority over pending effects.

[agentOS v0.4.9][chunked] saves a large file's size before its block map. Its [SQLite backend][save]
persists both updates separately. In an embedded Linux run, `SIGKILL` between those saves left
262,147 zero bytes instead of the nonzero replacement. SQLite reported `integrity_check=ok`.
The unit of publication must cover the entire logical operation.

[Monty][monty] pairs a suspension reason with [interpreter state][snapshot]. [Eryx][replay]
instead reruns source and matches recorded callbacks. Two identical concurrent calls can
return different results. Zembed needs both a continuation and distinct effect IDs to preserve
which caller received which answer.

[gVisor][gofer] rebinds its filesystem by ID and reconstructs deleted open files separately.
Zembed restores private open files from the checkpoint. A live Nanocode workspace keeps its
own history and never joins a private restore.

## Verification

[Handoff.tla](tla/Handoff.tla) checks two values, one branch, seven head advances, three
visible changes, one release, two rival claimants and one old ticket. TLC reached 5,644 states
at depth 12. Witnesses require transfer with exit 7 and a change followed by a revert.

The `Recovery` walk cuts one job with two possible staged roots, one charged poll, one effect
and two takeover candidates. TLC reached 45 states at depth 7. Witnesses require a lost reply
and a provider result that arrives after takeover. The model treats a checkpoint as one value.

[Handoff.lean](lean/Handoff.lean) proves the exact token and revision increments after every
finite history. It assumes serialized updates, no wrap and correct classification of tree changes.
Neither check validates a production checkpoint codec or a remote store.

```sh
# Check publication, handoff and crash takeover.
zig build spec trace -Dpackets=handoff -Dtla2tools="$TLA2TOOLS_JAR"
node specs/036-handoff/dst/head.ts
```

The [SQLite probe](dst/head.ts) kills the publisher during staging, after staging, after each
uncommitted update and after commit. The first four cuts preserve `old` with no receipt.
The last preserves all 262,147 replacement bytes and exit 7. This checks one storage protocol,
not a running `Os` or a power failure.

| Mandatory end-to-end test | Required observation |
| --- | --- |
| Fork during staging, exit 7 or cancel | The fork always reads the old file. Only exit publishes the new file. |
| Review `X`, edit the branch to `Y`, apply | Parent reads `X`. Another review at the old base conflicts after any change and revert. |
| Race two restores against a late old exit | One winner, no old publication, one retained result. |
| Transfer an open orphan and a blocked pipe | Preserve offsets, queued bytes, pending calls and charges across all nine SDK pairs. |
| Transfer after the reader consumes `A` but before the writer receives its count | Deliver the count once. Continue `AB` at `B` without resending `A`. |
| Resume identical calls with distinct answers in reverse order | Each waiter receives its own answer. Neither call runs again. |
| Restore with the wrong service, then the right one | The first attempt dispatches nothing and leaves the release available. |
| Launch a nonportable child or revoke a handle | Refuse the child before it runs. Never resume with wider rights. |
| Kill around head replacement and before acknowledgment | Reopen the old pair or the new pair. Never split files from the receipt. |
| Lose admission or result acknowledgment, then reuse the ID | The same request finds one job. Different input fails. |
| Pause after intent, replace the owner, wake the old driver | Reject the old publication and dispatch, even if nobody sent the call. |
| Kill after a charge, before the next checkpoint | Keep the reservation and original deadline. No free work on repeated crashes. |
| Delete a referenced block or damage a checkpoint | Refuse recovery. Never substitute zeros, a stale root or a fresh job. |

Seed the simulation with cuts before and after each store transition. Reopen on a distinct
driver. Compare files, job IDs, dispatch counts and charges against the uncut history.
Run the [cell transfer suite](../../tests/sdk/parity.ts) separately from machine acceptance.

## References

- [Cell snapshots](../015-snapshots/README.md) and [restore validation](../030-restore-validation/README.md)
- [Job receipts](../033-kernel/README.md) and [private references](../035-files/README.md)
- [Sandbox identity and effects](../032-sandbox/README.md)

[monty]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L33-L51
[snapshot]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L824-L866
[replay]: https://github.com/eryx-org/eryx/blob/7396f792dbdc4863efd58959596d131089e62313/crates/eryx/src/replay.rs#L96-L106
[gofer]: https://github.com/gvisor/gvisor/blob/fd71ae9235f9c2e1aaf24aa2e1ab2f4076fc32b9/pkg/sentry/fsimpl/gofer/save_restore.go#L291-L327
[chunked]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/vfs/src/engine/engines/chunked.rs#L147-L181
[save]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/native-sidecar/src/plugins/chunked_sqlite.rs#L701-L723

[Specs](../README.md)
