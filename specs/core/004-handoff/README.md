# 004. Publication and handoff

**This proposal extends private file recovery to an interrupted run without restarting its command.**

Only [private files and edit receipts](../005-store/README.md) survive a change of owner today.
In this proposal, a job denotes one durable run and its descendants. The SDK exposes no job handle.

## Motivation

The driver can die before dispatch, after a tool commits or after publication but before the
caller reads the result. All three can look like a disconnect. Recovery needs evidence that
survives the driver, including when the old driver merely paused.

## Design

### The durable head

`Sandbox.create()` starts fresh in memory. `Sandbox.create({ store })` requires an absent head for
the tenant's `default` machine. `Sandbox.restore({ store })` claims that same machine.
Both calls accept an explicit [machine ID](../005-store/README.md#machine-identity).

A memory store supports handoff only while that store survives. The SDK recovers private files
and edit receipts. The proposed [mounts](#mounts-on-restore) and job checkpoint extend that
head to execution. Live files follow their provider's
[volume protocol](../002-volume/README.md#live-delivery-and-recovery).

The failure boundary is loss of the driver process, including a native host or a Wasm isolate.
Require durable acknowledgments, a linearizable head and an authenticated journal that survives
the driver. The contract assumes the store survives. It does not cover disk loss or rollback.

```text
One durable head per instance, swapped by compareExchange:
writer token -> owner epoch or release
             -> volume incarnation + private revision + published root
             -> mount paths + authenticated binding identities
             -> active job ID + input + staged root + checkpoint or no job
             -> job receipts + private request slots + outstanding intents + charges
             -> ordered completions + next delivery position
```

Persist [complete private maps and blocks](../003-files/README.md#space-and-lifetime)
before or with the swap. A checkpoint can select a staged root without publishing it.
Compare the current writer token and replace the head atomically. Never publish a length alone.
The store issues a fresh token on every successful transition. Advance the published revision
only on a visible private change, even if the tree matches an older revision.

The owner epoch identifies a driver across many head changes. Issue a fresh epoch on each
claim. Never reuse a token, revision or epoch, even after a failed boot. Refuse exhaustion.

On conflict, the losing writer cannot publish. On uncertain acknowledgment, stop dispatch,
reload and reconcile the exact transition before continuing. A newer token alone proves no
particular result. Preserve history or report uncertainty. Retain roots until all references expire.

### Jobs and branches

Admit one top-level job per stored machine at a time. Other machines can use the same live
worker concurrently. Persist the job ID and exact input before acknowledging admission or
starting work. A caller that could lose this reply supplies the ID in advance.

Bind the ID to the tenant and instance. Include program and tool identities, arguments or source,
initial stdin, directory, environment, permissions and limits in the input. Refuse new admissions rather
than discard required evidence or reuse a retired identity.

Reuse with different input fails. Authorized reuse with the same input references the original
job or result.

Descendants share the staged private root. Outside reads of `/work` and forks use the published
root. Reject another job, direct private mutation or apply with `busy`. An idle
[private edit][edit] publishes its own receipt.

After all descendants stop, commit the job receipt and selected root together. Normal exit
publishes staging regardless of code. Every other terminal status drops staging. A completed
publication wins a cancellation race. External effects survive either result. Never include
job-local `/tmp` in a published tree.

`fork()` pins the parent's identity, revision and published root. The branch receives local
file rights and embedded programs only. No processes, host tools, credentials, live mounts,
journal or pending effects cross. Closing a branch drops its private references.

Even with mounts, `fork`, `diff` and `apply` cover `/work` alone. Start the branch in `/work`
without adding rights if the parent's `cwd` names a mount. Exclude all mounted paths from
review. A branch cannot publish into a provider.

`diff()` freezes all review entries against the base, including before and after bytes,
metadata, deletes and link groups. Fail on excess size instead of truncating. Retain the
authoritative record outside mutable caller buffers. `apply({ changes })` checks the record,
parent, revision and current rights in one idle publication. Never recompute from the branch.

### Automatic checkpoints

The driver saves checkpoints even without a call to `suspend()`. The host sets a finite work interval
between safe points. At each boundary, stop the entire tree between execution steps and commit
one checkpoint. Keep the owner and the published root unchanged. A failed save permits no
further work against the proposed state.

Capture every program frame, staged and scratch roots, ready order, descriptor generations,
shared offsets, pipe contents, waits, pending replies, retained output and event cursor.
Include the effective program and tool lists, resource permissions, limits, cumulative charges
and the original deadline. Require a portable continuation from each live adapter, including
descendants, before admitting it to durable work.

Each live resource needs one of two representations. Save shared state by value with internal
references by ID. For an external service, save its binding identity and the exact pending
operation. Never serialize a host descriptor, native stack address, promise or callback.

Distinguish a request that awaits work from a completion that awaits delivery. Capture the
latter with its ticket and result, including a [short write](../../shell/000-overview/README.md#pipes-and-output) count.
Do not infer progress from the pipe contents. The reader may already have drained them.

Before delivery, persist the order the guest must observe. Save the next delivery position
with the continuation that consumed the prefix. On restore, supply only the remaining suffix.
Keep the original order even if call IDs, arrival times or the next host's queue disagree.

For example, three calls return `A`, `B` and `C` by ID. Delivering `C` first makes it win
`Promise.race` even though `Promise.all` returns `ABC`. If a synchronous call blocks the
guest, deliver its reply first. Preserve the order of all other replies across the transfer.

Before granting work, durably reserve its bounded allowance. Settle actual use at the next
checkpoint. If a crash loses the count, charge the outstanding reservation in full. Never
reset a deadline on a different clock. Refuse execution if the host cannot bound elapsed time.

| Boundary | Evidence required before crossing it |
| --- | --- |
| Accept streamed stdin or EOF | Require a recoverable offset and EOF. Save both before acknowledgment. Otherwise allow only initial input. |
| Expose output | Save the event and continuation first. On redelivery retain the job ID and sequence for deduplication. |
| Dispatch an effect | Commit the waiting tree and intent together. Bind the ID to the job, waiter, provider, operation and exact input. |
| Deliver a reply | Persist its position and exact outcome first, including failures, partial counts, clock samples and random bytes. |
| Return a terminal result | Commit the receipt, final charges and selected root together. Clear the active job in that transition. |

Only private computation since the last checkpoint may repeat. Bound journal entries and bytes.
Reserve room for the outcome before dispatch. Retire records only once no recoverable state needs
them. A stream observer can receive an event twice.

### Mounts on restore

For a machine with mounts, pass `store`, the same `mounts` and explicit `permissions` to
`Sandbox.restore`. The host can supply new adapters. Before claiming the head, match the table by virtual
path, authenticated tenant, provider, workspace and incarnation. Never match by position,
file contents or revision.

Refuse missing, extra or substituted bindings before any claim or dispatch. Check retained
handles and required capabilities against current rights. Leave the head available to a
compatible host. A new revision on the original volume alone does not block restore.

Reconcile each pending operation by its original binding, effect ID and exact input. Deliver
the recorded reply at its saved position. A new read uses the current volume. Never write
checkpoint bytes back to a mount, even on cancellation or recovery of an older private root.

For example, an append returns `AB`. A peer commits `ABC` before delivery. The resumed
caller receives `AB` and a fresh read returns `ABC`. Without an exact reply or provider
receipt, report `uncertain`. Neither case dispatches the append again.

### Planned handoff and crash takeover

`suspend()` stops admission and atomically releases ownership with its checkpoint. If an adapter
lacks a complete continuation, return `not-checkpointable` and keep the owner active. A cell
snapshot cannot stand in for a shell or Python stack. After release, old waits fail with
`ownership-lost`. Old `close()` releases only local state.

`Sandbox.restore` validates tenant, instance, providers, images, blocks and references first. Version
the machine envelope separately from each program snapshot. Validate both before claiming
ownership. Bind services by identity, never by position. Rebuild shared objects once
before attaching their aliases. Reject a missing binding or an incompatible adapter before
claiming the release. A compatible host can still claim it.

Intersect saved program and tool lists with current registrations by identity. A new callback
cannot replace a pending binding by name. Reject a missing required binding before claiming
ownership. A larger registry cannot grant new access to a resumed job.

Rebind only current resource rights within saved rights. Reject unsafe handles. Apply tighter ceilings
to cumulative use. Reject corrupt references or missing blocks as storage errors. Never repair
them by falling back to an older head or by replaying the command.

Claim the validated head once by token before execution. After a crash there is no release.
Require host authorization to replace the owner. Serialize the claim with both head updates
and dispatch admission. If the host cannot fence both, refuse takeover.

Check the epoch and consume the effect's sole dispatch right in one dispatcher operation.
Only [fresh acceptance](../005-store/README.md#dispatch-and-takeover) permits a send.
An earlier dispatch can still complete. Its reply can supply evidence but cannot wake the
former owner.

Keep the effect ID across transfer. Retire old wake tickets and issue replacements in the new
epoch. Deliver each saved completion to its original waiter once. Never match two concurrent
calls by name and arguments alone.

### Recovery order

`sandbox.getJob({ id })` recovers the live handle or its retained receipt. Reconcile the journal before
new dispatch. Consult provider evidence only for the exact saved operation. Apply the first
matching row to a validated head.

| Durable evidence | Decision |
| --- | --- |
| Terminal receipt, even if its acknowledgment vanished | Return it unchanged. Never publish again. |
| Any unresolved intent, even without proof of dispatch | Stop with `uncertain` and the effect IDs. Never send those calls again. |
| No usable continuation, for example before the first checkpoint | Stop with `interrupted`. Never start the command again. |
| Any local wait without a recoverable producer or completion | Stop with `interrupted`, even if other waiters have replies. |
| Checkpoint with recorded outcomes | Resume at the next delivery position. Supply the exact replies in order to their saved waiters. |
| Other checkpoint | Resume the saved ready queue and local producers under the remaining limits. |

Recheck the head and journal cursor when committing a decision. Late evidence may settle the
effect journal but cannot rewrite a terminal receipt. At most one dispatch can mean none.

## Laws and invariants

H1 through H8 constrain publication and review. H9 through H12 and H18 through H20 cover
one mounted effect. H13 through H17 and H7 cover a pipeline after two recorded replies.
Only H15 requires progress, under weak fairness of the finite driver. Assume atomic checkpoints
and ownership claims.

- **H1. A checkpoint does not publish staging.** Inv `Visible`. Mutation `spec:publish`.
- **H2. A terminal transition retains its receipt.** Inv `Paired`. Mutation `spec:split`.
- **H3. A fork starts at a published root.** Inv `Isolated`. Mutation `spec:leak`.
- **H4. Apply uses only reviewed bytes.** Inv `Reviewed`. Mutation `spec:live`.
- **H5. Reverting bytes never revives a stale review.** Inv `Fresh`. Mutation `spec:digest`.
- **H6. A token change alone cannot stale a review.** Inv `NoFalseConflict`. Mutation `spec:stamp`.
- **H7. At most one restore claims a head.** Inv `Exclusive`. Mutation `spec:double`, `spec:dual`.
- **H8. A former writer cannot publish.** Inv `Fenced`. Mutation `spec:unfenced`.
- **H9. An intent pins its checkpoint.** Inv `Checkpointed`. Mutation `spec:gap`.
- **H10. A former owner cannot dispatch.** Inv `Authorized`. Mutation `spec:dispatch`.
- **H11. Takeover preserves the charge.** Inv `Debited`. Mutation `spec:refund`.
- **H12. Only a recorded reply permits normal exit past a call.** Inv `Evidence`. Mutation `spec:guess`.
- **H13. A restored guest observes the recorded reply order.** Inv `Ordered`. Mutation `spec:sort`.
- **H14. Drained and queued bytes count each accepted byte once.** Inv `Credit`. Mutation `spec:drop`.
- **H15. The finite pipeline reaches a terminal receipt.** Property `Settles`. Mutation `spec:stranded`.
- **H16. Only the current owner publishes the pipeline.** Inv `Current`. Mutation `spec:old`.
- **H17. Only exit publishes the complete stream.** Inv `Published`. Mutation `spec:partial`.
- **H18. A claim preserves the mount binding.** Inv `Bound`. Mutation `spec:redirect`.
- **H19. Recovery never rewinds a live volume.** Inv `Live`. Mutation `spec:rewind`.
- **H20. Replay delivers the original reply.** Inv `Original`. Mutation `spec:reread`.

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
Zembed restores private open files from the checkpoint. It reattaches each live volume at
the provider's current revision without replacing any files.

## Verification

[Handoff.tla](tla/Handoff.tla) checks two values, one branch, seven head advances, three
visible changes, one release, two rival claimants and one old ticket. TLC reached 5,644 states
at depth 12. Witnesses require transfer with exit 7 and a change followed by a revert.

The `Recovery` walk cuts one job with two possible staged roots, one charged poll, one
mounted append, one peer append and two takeover candidates. TLC reached 73 states at depth 8.
The model treats a checkpoint as one value and the first append as atomic at dispatch.

Witnesses require a lost reply, a provider result after takeover and delivery of `AB` while
the mount holds `ABC`. Three faults substitute a different binding, rewind the mount or
deliver current bytes instead of the recorded reply.

The `Pipeline` walk crosses two reply orders, a one-byte pipe, at most one driver loss,
two claimants, late publication and cancellation. TLC reached 1,420 states at depth 20 and
caught six faults. Witnesses require recovery after drain before acknowledgment and cancellation
after a claim. This walk starts after both external outcomes exist.

[Handoff.lean](lean/Handoff.lean) proves the exact token and revision increments after every
finite history. It assumes serialized updates, no wrap and correct classification of tree changes.
Neither check validates a production checkpoint codec or a remote store.

```sh
# Check publication, handoff and crash takeover.
zig build spec trace -Dpackets=handoff -Dtla2tools="$TLA2TOOLS_JAR"
node specs/core/004-handoff/dst/head.ts

# After the native and Wasm builds, compare the next edit with an uninterrupted run.
node specs/core/005-store/dst/order.ts
```

The [SQLite probe](dst/head.ts) kills the publisher during staging, after staging, after each
uncommitted update and after commit. The first four cuts preserve `old` with no receipt.
The last preserves all 262,147 replacement bytes and exit 7. This checks one storage protocol,
not a running `Sandbox` or a power failure.

The [delivery probe](../005-store/dst/order.ts) kills the driver after SQLite saves a real
cell snapshot, three fixture replies and a cursor. Six orders, three cursor positions and
both native/Wasm directions yield 36 cases. Every restored cell proposed the same next edit
as its uninterrupted run.

Sorting the remaining replies by ID changed 16 proposals, including eight race winners.
This planted driver fault preserves each call's value. The probe stops before dispatching the edit.

| Mandatory end-to-end test | Required observation |
| --- | --- |
| Fork during staging, exit 7 or cancel | The fork always reads the old file. Only exit publishes the new file. |
| Review `X`, edit the branch to `Y`, apply | Parent reads `X`. Another review at the old base conflicts after any change and revert. |
| Race two restores against a late old exit | One winner, no old publication, one retained result. |
| Transfer an open orphan and a blocked pipe | Preserve offsets, queued bytes, pending calls and charges across all nine SDK pairs. |
| Transfer after the reader consumes `A` but before the writer receives its count | Deliver the count once. Continue `AB` at `B` without resending `A`. |
| Transfer identical calls after each possible reply prefix | Preserve the winner, settlement order and next edit. No call runs again. |
| Restore with the wrong service, then the right one | The first attempt dispatches nothing and leaves the release available. |
| Replace a mount at the same path and revision, then supply the original at a newer revision | Refuse the replacement without claiming. Resume with the original. |
| Cut after saving `AB`, then append `C` through a peer | Deliver `AB` once. A fresh read returns `ABC`. Without a receipt or saved result, stop with `uncertain`. |
| Stage a private change, commit a live append, then fork and cancel | The fork omits the mount. Cancellation discards only the private change. |
| Launch a nonportable child or revoke a handle | Refuse the child before it runs. Never resume with wider rights. |
| Kill around head replacement and before acknowledgment | Reopen the old pair or the new pair. Never split files from the receipt. |
| Lose admission or result acknowledgment, then reuse the ID | The same request finds one job. Different input fails. |
| Pause after intent, replace the owner, wake the old driver | Reject the old publication and dispatch, even if nobody sent the call. |
| Kill after a charge, before the next checkpoint | Keep the reservation and original deadline. No free work on repeated crashes. |
| Delete a referenced block or damage a checkpoint | Refuse recovery. Never substitute zeros, a stale root or a fresh job. |

Seed the simulation with cuts before and after each store transition. Reopen on a distinct
driver. Compare files, job IDs, dispatch counts and charges against the uncut history.
Run the [cell transfer suite](../../../tests/sdk/parity.ts) separately from machine acceptance.

### Recovery across programs

Run each proposed workload on native and Wasm with identical initial files, grants, replies
and seeds. Compare events, errors, dispatch counts and reopened files against an uninterrupted
run. Never send a live effect twice for comparison. Report differences and skipped cases separately.

| Boundary | Required observation |
| --- | --- |
| [JavaScript](../../javascript/000-overview/README.md#host-calls-and-replay) | Preserve call identity, timer order, output and the next request. |
| [Live workspaces](../002-volume/README.md#live-workspaces) | Preserve peer writes during waits, cancellation and recovery. |
| [Shell](../../shell/000-overview/README.md#script-inspection) | Inspect the complete script before dispatch. Never reroute a prefix. |
| [HTTP](../../shell/000-overview/README.md#http-transport) | Check each hop. Preserve binary transfers. Never repeat an unresolved request. |
| [Python](../../python/000-overview/README.md#compatibility-levels) | Resume imports and writes in the same workspace. |

Start with `[31,11]` in `input.json` and no log. From JavaScript, request one shell script.
Run `jq -r '.[]' input.json | sort -n > numbers`. Use Python to append the sum without a
newline to `log`, then return `cat log`. Require `11\n31\n` in `numbers`.

Cut delivery after the journal saves `42`. Let a peer append `B`. Restore on the other target
and emit the saved answer and a fresh read. Require `42/42B` and one script dispatch.
Repeating the script produces `42B42/42B42`.

Repeat the cut after the append but before the journal saves the result. Without a matching
receipt, require `uncertain` and leave `42B` intact.

## References

- [Cell snapshots](../../javascript/015-snapshots/README.md) and [restore validation](../../javascript/030-restore-validation/README.md)
- [Fresh run results](../001-execution/README.md#results) and [private references](../003-files/README.md)
- [Sandbox identity and effects](../../javascript/032-sandbox/README.md)

[edit]: ../005-store/README.md#private-edit-receipts
[monty]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L33-L51
[snapshot]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L824-L866
[replay]: https://github.com/eryx-org/eryx/blob/7396f792dbdc4863efd58959596d131089e62313/crates/eryx/src/replay.rs#L96-L106
[gofer]: https://github.com/gvisor/gvisor/blob/fd71ae9235f9c2e1aaf24aa2e1ab2f4076fc32b9/pkg/sentry/fsimpl/gofer/save_restore.go#L291-L327
[chunked]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/vfs/src/engine/engines/chunked.rs#L147-L181
[save]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/native-sidecar/src/plugins/chunked_sqlite.rs#L701-L723

### Research

[Reply order can change the next file edit after recovery](research/README.md)

[Specs](../../README.md)
