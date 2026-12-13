# 036. Publication and handoff

**A proposed private owner forks published files, transfers live work and publishes a terminal result with its files.**

## Motivation

A review must survive a checkpoint but fail after a conflicting publication. A checkpoint
must preserve a running job without publishing it. A delayed answer from the previous driver
must never give it a second chance to publish.

## Design

### Two kinds of identity

`Os.create()` uses memory by default. `persistence: { id, store }` names a private durable
instance in the authenticated tenant. Creation requires an absent head. A live attached
workspace uses its own [volume protocol](../034-volume/README.md) instead.

```text
One durable head per instance, swapped by compareExchange:
writer token -> published revision + immutable tree root
             -> active job ID + private root + continuation or no active job
             -> retained receipts + journal cursor + cumulative charges
```

Persist immutable blocks first. Compare the current writer token and replace the head atomically.
The store issues a fresh token on every successful transition. Advance the published revision
only on a visible tree change, even if the tree matches an older revision. Never wrap either ID.

On conflict, the losing writer cannot publish. On uncertain acknowledgment, stop dispatch,
reload and reconcile the exact transition before continuing. A newer token alone proves no
particular result. Preserve history or report uncertainty. Retain roots until all references expire.

### Jobs and branches

Admit one top-level job at a time. Bind its ID to its exact input before dispatch. Reuse with
different input fails. Reuse with the same input references the original job or result.
Refuse new admissions rather than discard required evidence or reuse a retired identity.

Descendants share the staged root. Outside reads and forks use the published root. Reject
another job, direct mutation or apply with `busy`. An idle direct mutation publishes separately.
After all descendants stop, commit the terminal receipt and selected root together.

Normal exit publishes staging regardless of code. Cancellation, fault or interruption drops
staging. A completed publication wins a cancellation race. Journaled external effects survive
either result. Never include job-local `/tmp` in a published tree.

`fork()` pins the parent's identity, revision and published root. The branch receives local
file rights and embedded programs only. No processes, host tools, credentials, live mounts,
journal or pending effects cross. Closing a branch drops its private references.

`diff()` freezes all review entries against the base, including before and after bytes,
metadata, deletes and link groups. Fail on excess size instead of truncating. Retain the
authoritative record outside mutable caller buffers. `apply({ changes })` checks the record,
parent, revision and current rights in one idle publication. Never recompute from the branch.

### Transfer and recovery

`suspend()` first stops admission at a safe boundary. Capture all process continuations,
staged and scratch roots, ready order, descriptor generations, shared offsets, pipes, waits,
pending effect IDs, event cursor, permissions, consumed limits and remaining deadline.

Each live resource needs one of two representations. Save kernel state by value with internal
references by ID. For an external service, save its binding identity and the exact pending
operation. Never serialize a host descriptor, native stack address, promise or callback.

Distinguish a request that awaits work from a completion that awaits delivery. Capture the
latter with its ticket and result, including a [short write](../033-kernel/README.md) count.
Do not infer progress from the pipe contents. The reader may already have drained them.

If any adapter lacks a complete continuation, return `not-checkpointable` and keep the owner
active. A cell snapshot cannot stand in for a shell or Python stack. Success atomically
releases ownership. Old waits fail with `ownership-lost`. Old `close()` releases only local state.

`Os.restore` validates tenant, instance, providers, images, snapshot format, blocks and all
references first. Bind services by identity, never by position. Rebuild shared objects once
before attaching their aliases. Reject a missing binding or an incompatible adapter before
claiming the release. A compatible host can still claim it.

Rebind only current rights within saved rights. Reject unsafe handles. Apply tighter ceilings
to cumulative use. Never replenish time on transfer.

Claim the released token once before any execution. Crash takeover requires the host to fence
the previous driver at both the store and effect dispatcher. A token comparison on file writes
alone cannot prevent duplicate external effects.

Keep the effect ID across transfer. Retire old wake tickets and issue replacements in the new
epoch. Deliver each saved completion to its original waiter once. Never match two concurrent
calls by name and arguments alone.

`job({ id })` recovers the live handle or its retained receipt. Reconcile the durable journal
before any new dispatch. Return `uncertain` for unresolved intent. Otherwise return `interrupted`
for lost execution without a usable checkpoint. Never restart at the command entry point.

## Laws and invariants

H1 through H8 constrain reachable heads and admission of an idle review. No liveness claim
assumes recovery from permanent loss of the store or its journal.

- **H1. A checkpoint does not publish staging.** Inv `Visible`. Mutation `spec:publish`.
- **H2. A terminal transition retains its receipt.** Inv `Paired`. Mutation `spec:split`.
- **H3. A fork starts at a published root.** Inv `Isolated`. Mutation `spec:leak`.
- **H4. Apply uses only reviewed bytes.** Inv `Reviewed`. Mutation `spec:live`.
- **H5. Reverting bytes never revives a stale review.** Inv `Fresh`. Mutation `spec:digest`.
- **H6. A token change alone cannot stale a review.** Inv `NoFalseConflict`. Mutation `spec:stamp`.
- **H7. At most one restore claims a release.** Inv `Exclusive`. Mutation `spec:double`.
- **H8. A former writer cannot publish.** Inv `Fenced`. Mutation `spec:unfenced`.

## Alternatives

One counter rejects valid reviews after a handoff. A content hash misses intervening writes.
Separate updates to files and results allow a crash to expose one without the other.
Cloning a running job duplicates authority over pending effects.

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

[Handoff.lean](lean/Handoff.lean) proves the exact token and revision increments after every
finite history. It assumes serialized updates, no wrap and correct classification of tree changes.
Neither check validates a production checkpoint codec or a remote store.

```sh
# Check the private head, including both positive witnesses.
zig build spec trace -Dpackets=handoff -Dtla2tools="$TLA2TOOLS_JAR"
```

| Mandatory end-to-end test | Required observation |
| --- | --- |
| Fork during staging, exit 7 or cancel | The fork always reads the old file. Only exit publishes the new file. |
| Review `X`, edit the branch to `Y`, apply | Parent reads `X`. Another review at the old base conflicts after any change and revert. |
| Race two restores against a late old exit | One winner, no old publication, one retained result. |
| Transfer an open orphan and a blocked pipe | Preserve offsets, queued bytes, pending calls and charges across all nine SDK pairs. |
| Transfer after the reader consumes `A` but before the writer receives its count | Deliver the count once. Continue `AB` at `B` without resending `A`. |
| Resume identical calls with distinct answers in reverse order | Each waiter receives its own answer. Neither call runs again. |
| Restore with the wrong service, then the right one | The first attempt dispatches nothing and leaves the release available. |
| Suspend a nonportable child or revoke a handle | Refuse incomplete transfer. Never resume with wider rights. |
| Kill around head replacement and before acknowledgment | Reopen the old pair or the new pair. Never split files from the receipt. |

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

[Specs](../README.md)
