# 008. Live mounts

**One external worker owns `/w`, its revisions and its effect journal independently of the private machine head.**

## Motivation

Restoring private files must never rewind another owner's workspace. A reply describes one operation, even if the file changes before the caller reads it.

## Design

```text
Os + fs + grant -> claim(binding, grants) -> epoch
                  execute(epoch, effect) -> worker transaction
                                            | saved  -> original reply
                                            | intent -> uncertain
                                            | fresh  -> conditional commit
```

Installation claims nothing. A claim compares tenant, provider, workspace and incarnation against the authenticated provider before it advances the epoch. A revision change alone does not change identity. A worker must reject exhausted epochs without wrapping.

Every scope inherits or reduces read, write, remove, list and byte grants. Removing `fs` removes the mount. Read requires read access. Append, replace and create require read and write because their replies contain file bytes. Neither private permissions nor a tool name grants a mount.

The wire assigns read `0`, append `1`, replace `2`, create `3`, remove `4` and list `5`. A `Worker` must explicitly opt in with `supports_create`. Otherwise the host rejects create as unsupported before dispatch.

The [guard](../../../src/mount/root.zig) accepts canonical UTF-8 paths below `/w/` up to 4096 bytes. It rejects empty, dot and parent components, NUL and backslash. A positive cap up to 16 MiB bounds each request body and reply. Replace and remove require a positive expected revision.

List requires read and list. Only list accepts `/w` itself. Return each visible direct child once in UTF-8 byte order with a final LF per name. Return zero bytes for an empty directory. Reject overflow beyond the grant or 64 KiB without truncation.

Remove requires read, write and remove. Return zero bytes on success. Never reuse a revision after removal. For `rm -f`, only a missing file at the initial lookup counts as success without publication. The [finite walk](lean/namespace.zig) checks the request masks and bounds.

The worker checks its own authority and the epoch at publication and receipt lookup. Key each effect by binding and nonempty ID. Match path, operation, bytes and expected revision exactly. Never equate two requests by file contents alone.

Carry the lookup revision through the blob wait. Publish conditionally at that revision. Only a definite stale refusal permits a new append lookup. Never infer refusal from a lost response. A worker that cannot fence publication must refuse writes.

Create takes the whole file, even an empty one. After journal lookup, check absence and the lookup revision in the same transaction as publication. An empty file counts as present. An exact saved create replays even when the path now exists.

Journal a missing read as `NotFound` before delivery. If a peer creates the file before recovery, the original read ID still returns `NotFound` under M5. Only a fresh read may observe the new file. Otherwise recovery could turn a conditional create into a replacement.

Bulk executes in order with stable per-file IDs. On recovery, reconcile the same ordered list. Confirm the saved prefix before dispatch of the next fresh file. Stop at a conflict or bare intent. Bulk promises no multi-file atomicity or handle pinning.

## Laws and invariants

M denotes one worker decision on an authorized request. Progress requires a responsive worker and a stable revision within the retry bound.

- **M1. Reject a different binding before any other check.** Inv `BindingFirst`. Mutation `spec:skip_binding`, `code:skip_binding`. Test `example:mounts`.
- **M2. Fence a stale epoch even on an exact replay.** Inv `EpochFirst`. Mutation `spec:skip_epoch`, `code:skip_epoch`. Test `example:mounts`.
- **M3. Reject reuse of a journal key for a different request.** Inv `ExactOnly`. Mutation `spec:alias`, `code:alias`. Test `example:mounts`.
- **M4. Report an exact intent without a saved result as uncertain.** Inv `NoRepeat`. Mutation `spec:repeat`, `code:repeat`. Test `example:mounts`.
- **M5. Replay an exact saved result even after the revision changes.** Inv `SavedWins`. Mutation `spec:forget`, `code:forget`. Test `example:mounts`.
- **M6. Retry a fresh append on a stale revision.** Inv `AppendRetries`. Mutation `spec:drop_append`, `code:drop_append`. Test `example:mounts`.
- **M7. Reject a fresh replacement on a stale revision.** Inv `ReplacementConflicts`. Mutation `spec:overwrite`, `code:overwrite`. Test `example:mounts`.
- **M8. Commit a fresh append or replacement at the current revision.** Inv `FreshCommits`. Mutation `spec:stall`, `code:stall`. Test `example:mounts`.

jxom approved M9 and the clarifications to M5 and M8 on 14 December 2026.

- **M9. A fresh create conflicts on a present path or stale revision and commits otherwise.** Inv `CreateExclusive`. Mutation `spec:clobber`, `code:clobber`. Test `example:mounts`.

## Alternatives

A private receipt cannot fence an external commit. An unconditional append after a delayed blob read can drop a peer's bytes. Conditional publication costs another lookup under contention but preserves the peer's write.

## Verification

The [Lean model](lean/Mounts.lean) proves that a successful retry preserves every peer append. A fresh create commits exactly on absence at the lookup revision. Replay preserves live bytes for every confirmed prefix. No accepted chain of scopes widens either right or the byte cap.

These claims assume authenticated observations and exact journal matches. The [model](tla/Mounts.tla) covers all 288 observations, not the host's transaction implementation. The [lab](../../../tests/labs/mounts_lab.zig) walks 576 edges. The [Zig test](../../../tests/sdk/examples/mounts.zig) crosses three peer positions with three delivery cuts and checks the resulting bytes and revision.

```sh
# Run the decision lab and the integration mutations separately.
zig build spec lab mutate trace -Dpackets=mounts -Dtla2tools="$JAR"
zig build mutants -Dpackets=mounts
zig build proofs -Dlean="$(which lean)"
zig build test:sdk:conformance
```

## References

- **Identity.** [Handoff](../004-handoff/README.md#mounts-on-restore) defines the binding across owners.
- **Storage.** [The private head](../005-store/README.md) cannot establish external completion.
- **Costs.** [Mount admission](../../../bench/mounts/README.md) isolates the guard from transport and storage.

### Prior art

[RFC 9110 section 13.1.1](https://www.rfc-editor.org/rfc/rfc9110#section-13.1.1) describes conditional writes that prevent lost updates.
