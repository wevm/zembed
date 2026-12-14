# 002. Volume commits and the filesystem program

**The private volume binds bytes to the revision that supplied them and commits each guarded change against that revision.**

## Motivation

An agent can lose a peer's write even if the store compares revisions. A blob can arrive
after a second job advances the manifest. A counter sampled on delivery can label old bytes
with the new revision. Repeating a stale replacement loses the same write.

## Design

### Current SDK

The [private volume](../../../src/files/volume.zig) serves `readFile`, `writeFile`, `appendFile`,
`readText`, `writeText`, `edit`, `glob`, `grep` and `applyPatch`. The default owner installs it.
A lite owner needs `fs()` for direct access.

[File identity](../003-files/README.md) covers open handles and [forks](../007-forks/README.md)
cover publication. `Os.restore` claims stored private files and edit receipts. A separate
[mount session](../008-mounts/README.md) claims the live workspace at `/w`.

Seed absolute paths with `files` at creation. Seeds create their parent directories. Other
writes require an existing parent. Relative names start at `cwd`, which defaults to `/work`.
Reject dot components, empty components, backslashes and NUL.

Omit `permissions` to inherit both grants, initially `/work`. An explicit object grants only
its `read` and `write` roots. A guarded write requires both. A scope cannot expand either.
`writeFile` requires `mode: 'create'` or `mode: 'replace'`. Replacement requires an existing file.

Each successful write returns the absolute path and the new volume version. Byte writes
return paths as bytes, even for names that lack a UTF-8 representation.

One owner serializes access. The native SDKs expose both namespaces and deny uninstalled programs.
TypeScript exposes only installed namespaces. Zig takes caller buffers and lends paths until
`deinit`. Rust and TypeScript return owned bytes. A [store](../005-store/README.md) preserves
the volume identity across claims. Copy borrowed paths before releasing a Zig owner.

### One authoritative view

The [kernel](../001-kernel/README.md#stores-and-mounts) routes each operation to one volume.
Every machine has a [private tree](../003-files/README.md) at `/work`. A host may also mount
live volumes. Attach a live workspace to its existing worker. Do not open a second cache.

Freeze the mount table at creation. Require canonical absolute paths without `.` or `..`.
Reject overlapping roots, including `/work` and `/tmp`, before creating the machine.
Compare path components, so `/w` and `/work` remain distinct. Reject seeds outside `/work`.

A job can stage a private edit and commit a live append. Peers observe the append immediately.
Cancellation drops the staged edit but leaves the append intact. Changing a live file never
advances the private revision or invalidates an unrelated private review.

Reject a cross-volume patch with `unsupported` before the first write. Even two live roots on
the same backend cannot share a patch. Cross-volume links and renames return `EXDEV`.
There is no transaction across volumes.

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
leaves the tree and file revision unchanged. Unrelated writes can cause conflicts.

Keep the caller's expected version separate from the worker's lookup. A missing blob can force a
second lookup. It cannot change the caller's condition. If a peer appends `B` to `A` before
that lookup, an edit prepared against `A` must return `conflict` and leave `AB` intact.

Send append as a suffix. A worker that builds a replacement blob must submit the revision
from lookup as its base, even if the manifest advances during the fetch. After a definite
stale refusal, the worker may repeat lookup and append within the original dispatch.

Charge each attempt against the operation limit. Never resubmit a completed or uncertain
append. If a peer advances the revision during a guarded edit, return `conflict` instead.

### Live workspaces

Attach `os.fs`, JavaScript, shell utilities and Python to the same live provider. Support
creation, replacement, append, directory walks, metadata, links, rename, removal, transfers
and ordered bulk writes. Keep file data as bytes. Verify transfer digests before publication.
Refuse operations the provider cannot guarantee.

Each operation can complete immediately or later. On a wait, save the request, instruction,
open handle, offset and partial progress. Resume that operation once, including inside a
synchronous guest API. Never restart a script, copy a workspace to discover missing paths or
block the driver. Reject incompatible adapters [before admission](../001-kernel/README.md#program-admission).

Each command starts with its own directory, environment, stdin, deadline and cancellation
signal. Other jobs can run while one waits. All jobs on a live workspace share one worker
and one journal, even across a change of scheduler.

### File surfaces

Register `fs()` from `zembed/programs` to expose `os.fs` to the harness. Its
[byte operations](../003-files/README.md#addressing-and-rights) and text methods share
one directory, resolver, budget and permission policy. Neither path needs an interpreter.

`readFile` returns bytes. `readText` returns `{ file, text, startLine, lineCount, truncated }`.
Use one-based lines and half-open byte ranges. Reject invalid UTF-8 for text operations.
Preserve untouched bytes, including line endings.

`file` records the absolute virtual path, volume version and returned range as `path`, `version`,
`startByte` and `endByte`. It carries no text, handle or authority. The harness can save it
across turns. A different working directory cannot redirect the edit.

`file.whole` means the range covers the entire file. `truncated` means a limit cut the requested
range short. A successful one-line read can have both flags false. Validate the range and
coverage against the original revision. Never trust a flag as proof of a prior read.

| `os.fs` method | Contract |
| --- | --- |
| `readText({ path, startLine, lineCount })` | Return a bounded window. Omit both line options to request the whole file. |
| `edit({ file, oldText, newText })` | Replace one nonempty exact match within the returned range. Only a whole file permits `replaceAll: true`. |
| `writeText({ path, text })` | Create only. If the path exists at commit, return `conflict`. |
| `writeText({ file, text })` | Replace only after a whole-file read at the same version. |
| `applyPatch({ path, ifVersion, patch })` | Use `file.version` for the entire volume. Resolve all paths and plan every hunk before one atomic commit. |
| `glob` | Return paths in byte order. Do not descend through links by default. |
| `grep` | Search for literal text. Order results by path and byte offset. Return line and byte range. |

Reject a second path or version alongside `file`. Check the calling view's permissions on the
resolved target at use. For a new edit, check `file.version` before matching and again at commit.
Never refresh it implicitly.

Match nonoverlapping occurrences from left to right on the original range. Return `no-match`
for none and `ambiguous` for multiple matches without `replaceAll`. A malformed patch returns
`invalid-patch`. Reject incomplete references for whole-file operations before mutation.

A walk bounds entries, scanned bytes and results separately. Report truncation. A live search
can span revisions and never supplies a commit precondition.

Return `committed` with paths and the new version, `conflict`, `unsupported` or `uncertain`
with the original effect ID. A provider that offers only ordered prefix writes cannot serve
an atomic patch. Do not expose raw writable views to an agent restricted to guarded edits.

### Direct private edits

For a recoverable edit on an idle stored machine, the host saves the input and request identity
before submission. The machine ID selects the workspace. The `request` field of `os.fs.edit`
identifies the request across owners by `stream` and `sequence`. Neither grants access.

Authorize the caller and target before disclosing any result. Match the [private receipt][slot]
before checking the current file revision. On an exact retry, return the original result
even if a peer changed the file. Without a request identity, a lost reply has no replay guarantee.

### Live delivery and recovery

Use the host's [effect journal](../../javascript/032-sandbox/README.md). Persist the intent and exact input
before dispatch. Persist the outcome before delivery. Reject reuse of an ID with different
input. Preserve exact read bytes, partial results, versions and errors on replay.

With a machine store, [bind the checkpoint](../004-handoff/README.md#mounts-on-restore) to
the same effect ID. The provider owns the live commit. Only its reply or matching receipt
can establish that outcome. Without a store, the host can recover its log but cannot resume
the machine through `Os.restore`.

After a cut, recover the recorded outcome or report `uncertain` for an unresolved intent.
Even an intent without proof of dispatch cannot justify a retry. A late answer may reconcile
the journal but cannot wake a replacement caller. Cancellation never retracts a live commit.

To resolve a lost reply, the provider can commit an effect receipt with the version-checked
change. Match the binding, job, effect ID, operation and exact input before accepting it.
A trailing `B` cannot prove which caller appended it. Never infer success from current bytes.

On [takeover](../004-handoff/README.md#planned-handoff-and-crash-takeover), the worker must
reject new dispatches from the old owner. A manifest version checks file freshness alone.
It cannot prevent a stale driver from submitting the first append at a still-current version.

The harness can require a prior read or apply stricter matching rules. Pass the version from
that read through every layer of a prepared edit. A worker that accepts only a path and
replacement bytes cannot enforce the caller's condition.

Keep three results distinct. A [pipe write](../001-kernel/README.md#pipes-and-output) returns
a byte count. An ordered bulk write returns the count of complete files and the entries it
created. An atomic patch returns one result for the whole change set.

For a bulk write, record the exact prefix before sending any remaining files. A resumed
transfer skips that prefix. If the count is unknown, stop with `uncertain`. Never use a
prefix write to implement `commitIfVersion`.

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

Sampling the revision after a blob fetch can pair old bytes `A` with the revision of `AB`.
An append of `C` could then commit `AC` and lose the peer's `B`. A shared worker alone cannot
prevent this race if another command runs during the fetch.

## Verification

[Volume.tla](tla/Volume.tla) models one edit, append or two-file patch, one peer append,
a deferred blob, one reload or internal retry and a cut at any phase. TLC reached 144 states
at depth 11. Witnesses include a fresh edit and refusal after a reload at revision 2.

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
node specs/core/002-volume/dst/worker.ts
node specs/core/002-volume/dst/worker.ts 16
zig build spec trace -Dpackets=volume -Dtla2tools="$TLA2TOOLS_JAR"
```

The [seeded host](dst/worker.ts) checks the existing cell protocol and a SQLite driver.
It does not exercise the proposed `Os` filesystem. Seeds 0 through 11 start native and recover
on Wasm. Seeds 12 through 23 reverse the hosts. Each group crosses four peer timings with
three `SIGKILL` points.

Seeds 24 and 25 change the owner on a second SQLite connection between intent and dispatch,
once in each direction. The original revision still matches. Both reject the stale dispatch,
preserve `AB` and report `uncertain:2`. The test cell prints that value. A durable job must
stop with the corresponding status.

Seed 5 catches a missing revision guard. Seed 0 catches a guessed result. Seed 16 catches a
second dispatch. Each run checks the pending call, terminal output, dispatch log, bytes and
revision after a fresh open. The host simulates process death, not disk loss.

The [public acceptance test](../../../tests/sdk/os.ts) runs on the packed SDK without an interpreter.
[Zig](../../../tests/sdk/examples/files.zig) and [Rust](../../../bindings/rust/tests/os.rs) run the same
transcript, including a stale edit after the bytes revert.

```sh
# From the repository root, with the packed SDK installed in the consumer.
cp tests/sdk/os.ts "$consumer/files.ts"
node "$consumer/files.ts"
```

| Mandatory end-to-end test | Required observation after a fresh open |
| --- | --- |
| Read only line two of `A\nA`, then edit `A` to `X` | Only `A\nX`. Refuse whole-file replacement and `replaceAll` with the partial reference. |
| Read `log` in one directory and submit the reference from another | Only the original path can change. A read-only view cannot use the reference to write. |
| Two callers create the same path with `writeText` | One commit and one conflict. Preserve the winner's bytes. |
| Prepare `A` to `X`, append `B`, release the edit | `conflict` and `AB`. Only a new read and edit may produce `XB`. |
| Lose a private edit reply, change the file twice, then retry | Return the original result. Deny a revoked caller. Reject the same identity with changed input. |
| Pause the blob request before and after it obtains `A`. Commit `AB` before release. | A reload returns `AB` at the new revision. A held `A` retains the old revision. |
| Repeat both schedules for append `C` | `ABC` via direct append and Zembed's shell `>>`, on native and Wasm. |
| Append once, then delay a read in each program | A peer can write during the wait. The first append occurs once. No source restarts. |
| Cancel one of two overlapping commands, then deliver its late reply | The peer keeps its own directory, environment and input. Only its own ticket can wake it. |
| Transfer a binary file with one changed byte under the original digest | Reject the upload before commit. The previous file remains intact. |
| Journal a one-file result for a three-file bulk write, then cut delivery | Resume at file two with the original creation records. No duplicate writes. |
| Advance and revert the parent, or switch mounts at equal revisions | No write. The original version no longer applies. |
| Fail hunk two, deny a move target or omit batch support | Neither file changes. No prefix reaches the store. |
| Patch `/work/a` and `/w/b` together | `unsupported` before either volume changes. No fallback to sequential writes. |
| Seed `/w/log` or mount over `/work`, `/tmp` or another root | Reject creation without a head or any provider mutation. |
| Kill after intent, after mutation or after the durable result | No repeated dispatch. Exact saved outcome or uncertainty with the same ID. |

## References

- [Open files and cursors](../003-files/README.md#open-files-and-cursors)
- [Live volumes and machine storage](../005-store/README.md#a-store-and-a-live-volume)

[slot]: ../005-store/README.md#private-edit-receipts

### Research

[Lost updates from revision checks at read completion](research/README.md)

[Specs](../../README.md)
