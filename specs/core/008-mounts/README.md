# 008. Live mounts

**One outside worker owns a live mount's files, revisions and effect journal, independently of the runtime's private head.**

## Motivation

Restoring private files must never rewind another owner's workspace. A reply describes one effect, even if the file changes before the caller reads it. A lost reply must never run an effect twice.

## Design

```text
fs({ mounts: { '/w': live } })   guest and Node calls -> Denied
runtime.fs.claim('/w')  -> binding check -> worker.claim(binding, grants) -> epoch
session.execute(effect) -> guard -> binding check -> worker.execute(epoch, effect)
                                                     | saved  -> original reply
                                                     | intent -> uncertain
                                                     | vacant -> conditional commit
```

A live mount sits in `fs({ mounts })` beside backends, so one routing rule applies. A rename into or out of it fails with `EXDEV`, and removing its mount point fails with `EBUSY`. Guest calls, Node `fs` and the shell never reach the worker: each fails with `Denied`. Only the host's `runtime.fs.claim(mount)` returns a session.

Creation claims nothing. A claim compares tenant, provider, workspace and incarnation against the worker's binding before and after the worker advances the epoch. A revision change alone does not change identity. A worker must reject exhausted epochs without wrapping.

A worker needs only `execute`, and the mount's binding is optional. A mount without a binding, a worker without `binding`, or one that answers it with `Unsupported` skips the identity check, and a claim then receives no expected binding. A worker without `claim` takes the core's epochs: the core counts past the last epoch it saw, refuses an exhausted counter with `Limit`, and fails an older session's effect with `Fenced` before it reaches the worker. That fencing holds within one runtime. The core keeps each `Unsupported` answer per mount, so it asks each hook at most once.

The claiming view's own permissions grant the mount. A read needs a read grant on the file. An append or a replacement needs read and write grants, since its reply holds the file's bytes. A view without the fs tool claims nothing. A scope only narrows permissions, and the mount's byte cap never grows.

The [guard](../../../src/files/live.zig) accepts canonical UTF-8 paths below the mount point, up to 4096 bytes. It rejects empty, dot and parent components, NUL and backslash. A positive cap up to 16 MiB bounds each request body and reply. Only a replacement takes a positive expected revision. The worker receives each path below the mount point, so `/w/log` reaches it as `/log`.

The worker checks its own authority and the epoch at publication and at receipt lookup. It keys each effect by binding and nonempty ID, and matches path, operation, bytes and expected revision exactly. It never equates two requests by file contents alone.

The worker carries the lookup revision through the blob wait and publishes conditionally at that revision. Only a definite stale refusal permits a new append lookup. It never infers refusal from a lost response. A worker that cannot fence publication must refuse writes.

A bulk call runs in order with stable per-file IDs and stops at the first failure. On recovery, the host runs the same ordered list: the saved prefix replays before the next fresh effect. A bulk call promises no multi-file atomicity.

A worker that answers later replies `Pending` through the backend callback, as an async fs backend does. The claim or effect fails with `Pending`, and the same call retried after the answer lands continues from the recorded answers. The worker sees each request once.

A backend without change calls mounts under a copy-on-write overlay that keeps the runtime's edits in memory. A directory made where the backend holds nothing is opaque, as a pure upper directory in Linux overlayfs. No lookup at or below it reaches the backend, so files the backend gains there later stay hidden. A copied-up directory still shows the backend's entries. A redirect below an opaque directory maps its own subtree to the backend.

## Laws and invariants

M1 to M8 denote one worker decision on an authorized request. Progress requires a responsive worker and a stable revision within the retry bound. M9 governs the overlay of a read-only backend.

- **M1. Reject a different binding before any other check.** Inv `BindingFirst`. Mutation `spec:skip_binding`, `code:skip_binding`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M2. Fence a stale epoch even on an exact replay.** Inv `EpochFirst`. Mutation `spec:skip_epoch`, `code:skip_epoch`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M3. Reject reuse of a journal key for a different request.** Inv `ExactOnly`. Mutation `spec:alias`, `code:alias`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M4. Report an exact intent without a saved result as uncertain.** Inv `NoRepeat`. Mutation `spec:repeat`, `code:repeat`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M5. Replay an exact saved result even after the revision changes.** Inv `SavedWins`. Mutation `spec:forget`, `code:forget`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M6. Retry a fresh append on a stale revision.** Inv `AppendRetries`. Mutation `spec:drop_append`, `code:drop_append`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M7. Reject a fresh replacement on a stale revision.** Inv `ReplacementConflicts`. Mutation `spec:overwrite`, `code:overwrite`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M8. Commit a fresh request at the current revision.** Inv `FreshCommits`. Mutation `spec:stall`, `code:stall`. Test `example:live`, `blood:files/live_tests#the shipped decision follows each edge of the packet`.
- **M9. A directory made where the backend holds nothing hides what the backend later holds below it.** Inv `OpaqueHides`. Mutation `spec:reach`, `code:reach`. Test `example:files`, `blood:files/overlay_tests#a mounted overlay follows each edge of the packet`.

## Alternatives

A private receipt cannot fence an outside commit. An unconditional append after a delayed blob read can drop a peer's bytes. Conditional publication costs another lookup under contention but preserves the peer's write.

Mapping guest `writeFile` onto effects would need IDs that survive a restarted run and a revision for every replacement. The host names both, so only the host's session reaches the worker.

## Verification

The [Lean model](lean/Mounts.lean) proves three claims. A successful retry preserves every peer append. Replay preserves live bytes for every confirmed prefix. No accepted chain of scopes widens either right or the byte cap. These claims assume authenticated observations and exact journal matches.

The [model](tla/Mounts.tla) covers all 96 observations, not the worker's transaction. Its overlay config walks one directory and one child under a backend that grows and shrinks between lookups. The [lab](../../../tests/labs/mounts_lab.zig) walks 192 edges. [`examples/files.zig`](../../../examples/files.zig) writes below an opaque directory, counts the backend's answers and reads a file the backend gained there. The [Zig example](../../../examples/live.zig) crosses three peer positions with three delivery cuts and checks the resulting bytes and revision. `tests/sdk/parity.ts` runs one transcript through TypeScript, Zig, Rust and Swift.

```sh
# Run the decision lab, the planted bugs and the proofs.
zig build spec lab mutate trace -Dpackets=mounts -Dtla2tools="$JAR"
zig build mutants -Dpackets=mounts
zig build proofs -Dlean="$(which lean)"
```

## References

- **Identity.** [Handoff](../004-handoff/README.md#mounts-on-restore) defines the binding across owners.
- **Storage.** [The private head](../005-store/README.md) cannot establish outside completion.
- **Routing.** [Files](../003-files/README.md) routes each path to its longest whole-segment mount.

### Prior art

[RFC 9110 section 13.1.1](https://www.rfc-editor.org/rfc/rfc9110#section-13.1.1) describes conditional writes that prevent lost updates.
