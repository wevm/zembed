# 034. Volume commits and file tools

**A proposed volume binds bytes to the revision that supplied them and commits each guarded change against that revision.**

## Motivation

An agent can lose a peer's write even if the store compares revisions. A blob can arrive
after a second job advances the manifest. A counter sampled on delivery can label old bytes
with the new revision. Repeating a stale replacement loses the same write.

## Design

### One authoritative view

The [kernel](../033-kernel/README.md) routes each operation to one volume. Private operations use
the [private tree](../035-files/README.md). Attach a live workspace to its existing worker.
Overlapping jobs observe each committed operation. Do not open a second cache, rewind peers or
defer live writes until job exit.

The provider declares a stable ID, append, links, synchronous access and atomic batch support.
Offer `readVersioned` and `commitIfVersion` together or neither. Refuse an unmet guarantee
before mutation. Return a result immediately or park only the caller until a ticket completes.

Each request carries an effect ID, cancellation signal and permitted read and write roots.
The worker resolves the final targets under those roots at use. Check both parents on moves.
Do not send host credentials or expose a provider handle to a guest.

```text
One volume operation, with both possible blob outcomes:
lookup -> hold (binding, revision, entry) -> fetch by digest -> return bytes + held version
   ^                                            |
   +------- discard the pair and reload <-------+ missing blob
```

`readVersioned(path)` observes one manifest, including absence. Return bytes or null and an opaque
version. Bind the version to the authenticated tenant, workspace, mount incarnation and revision.
Never reuse a revision within a binding. A version neither authorizes work nor names a path.

`commitIfVersion(expected, changes)` validates the binding, permissions, budget and every change.
Compare the original revision and install all changes in one store transition. A conflict
changes nothing. Unrelated writes can cause conflicts. Never refresh the expected value on behalf
of an edit, replacement or reviewed patch.

Send append as a suffix. Within one dispatch a provider may recompute it against fresh bytes
only after a definite stale refusal. Charge each attempt against the operation limit. Never
resubmit a completed or uncertain append. Never substitute blind replacement.

### File surfaces

`fs` exposes byte operations. `files()` adds host operations with the same directory, resolver,
limits and permissions. Reject invalid UTF-8 for text operations. Preserve untouched bytes,
including line endings. Use one-based line numbers and half-open byte ranges.

| Tool | Contract |
| --- | --- |
| `read` | Return a bounded line window, its actual range, truncation and the whole view's version. |
| `glob` | Return paths in byte order. Do not descend through links by default. |
| `grep` | Search for literal text. Order results by path and byte offset. Return line and byte range. |
| `write` | Require create-only or an expected version for replacement. Check absence at commit. |
| `edit` | Require the version and nonempty exact old text. Reject zero or multiple matches unless the latter uses `replaceAll`. |
| `applyPatch` | Resolve all paths on one volume and one revision. Plan every hunk before one atomic commit. |

An edit checks the version before matching and again at commit. Match nonoverlapping occurrences
from left to right on the original input. Distinguish `no-match`, `ambiguous` and `invalid-patch`.
A walk bounds entries, scanned bytes and results separately. Report truncation. A live search
can span revisions and never supplies a commit precondition.

Return `committed` with paths and the new version, `conflict`, `unsupported` or `uncertain`
with the original effect ID. A provider that offers only ordered prefix writes cannot serve
an atomic patch. Do not expose raw writable views to an agent restricted to guarded edits.

### Delivery and recovery

Use the host's [effect journal](../032-sandbox/README.md). Persist the intent and exact input
before dispatch. Persist the outcome before delivery. Reject reuse of an ID with different
input. Preserve exact read bytes, partial results, versions and errors on replay.

After a cut, recover the recorded outcome or report `uncertain` for an unresolved intent.
Even an intent without proof of dispatch cannot justify a retry. A late answer may reconcile
the journal but cannot wake a replacement caller. Cancellation never retracts a live commit.

Nanocode owns `/w`, approvals, transfer streams, prefix writes, routing, Code Mode and replay.
Keep its model schemas, read-first checks and matching rules. Its worker must carry the original
version through the prepared edit. Its public handle alone lacks this guarantee.

## Laws and invariants

V1 through V4 constrain reads and commits. V5 and V6 constrain host recovery.
Progress requires a responsive provider or a bounded stop. The model checks safety only.

- **V1. Delivery preserves the lookup revision.** Inv `Paired`. Mutation `spec:retag`.
- **V2. A guarded edit commits only at its original revision.** Inv `Guarded`. Mutation `spec:rebase`.
- **V3. Append preserves the bytes at commit.** Inv `Suffix`. Mutation `spec:replace`.
- **V4. Both patch targets change together.** Inv `Atomic`. Mutation `spec:prefix`.
- **V5. One effect ID permits at most one dispatch.** Inv `Once`. Mutation `spec:retry`.
- **V6. Recovery returns the saved result or uncertainty.** Inv `Receipt`. Mutation `spec:guess`.

## Alternatives

Checking a digest accepts a change followed by a revert. A revision per file reduces conflicts
but needs a validated read set for directory lookup and moves. Start with one workspace revision.

## Verification

[Volume.tla](tla/Volume.tla) models one edit, append or two-file patch, one peer append,
a deferred blob, one reload or internal retry and a cut at any phase. TLC reached 114 states
at depth 11. Witnesses require a stale edit, a successful recomputation and a lost acknowledgment.

[Volume.lean](lean/Volume.lean) proves exact version comparison, rejection across bindings
and suffix preservation for arbitrary byte lists. It assumes one binding, consistent observations
and a stable second attempt for the suffix theorem. Neither model proves store atomicity.

```sh
# Build the native cell and the six Wasm variants for the TypeScript SDK.
zig build install wasm wasm-ts -Dwasm-opt="$WASM_OPT"
for lib in web node; do
  zig build wasm wasm-ts -Dlib="$lib" -p "zig-out/$lib" -Dwasm-opt="$WASM_OPT"
done
pnpm --dir bindings/ts install --frozen-lockfile
pnpm --dir bindings/ts build

# Run all schedules under Node 24, then replay one lost acknowledgment.
node specs/034-volume/dst/worker.ts
node specs/034-volume/dst/worker.ts 16
zig build spec trace -Dpackets=volume -Dtla2tools="$TLA2TOOLS_JAR"
```

The [seeded host](dst/worker.ts) checks the existing cell protocol and a SQLite driver,
not `Os` or Nanocode. Seeds 0 through 11 start native and recover on Wasm. Seeds 12 through
23 reverse the hosts. Each group crosses four peer timings with three `SIGKILL` points.

Seed 5 catches a missing revision guard. Seed 0 catches a guessed result. Seed 16 catches a
second dispatch. Each run checks the pending call, terminal output, dispatch log, bytes and
revision after a fresh open. The host simulates process death, not disk loss.

The [public acceptance test](../../tests/sdk/os.ts) requires the proposed SDK. The first change
that exports `Os` must add these commands to the package check after it installs the tarball.
Run the same transcript through Zig and Rust. The cell test cannot satisfy this gate.

```sh
# From the repository root, with the packed SDK installed in the consumer.
cp tests/sdk/os.ts "$consumer/"
node "$consumer/os.ts"
```

| Mandatory end-to-end test | Required observation after a fresh open |
| --- | --- |
| Prepare `A` to `X`, append `B`, release the edit | `conflict` and `AB`. Only a new read and edit may produce `XB`. |
| Delay `C` before lookup and after fetching `A`. Commit `AB` first. | `ABC` via direct append and real psh `>>`, on native and Wasm. |
| Advance and revert the parent, or switch mounts at equal revisions | No write. The original version no longer applies. |
| Fail hunk two, deny a move target or omit batch support | Neither file changes. No prefix reaches the store. |
| Kill after intent, after mutation or after the durable result | No repeated dispatch. Exact saved outcome or uncertainty with the same ID. |

## References

- [Nanocode worker](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/workspace/src/worker.rs#L102-L162)
- [Lookup and append](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/fs.rs#L590-L695) and [commit](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/workspace-fs/src/fs.rs#L507-L524)
- [Prepared edit](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/backends/claude/src/host_tools.rs#L134-L154)

[Specs](../README.md)
