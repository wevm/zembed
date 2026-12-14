# Private branches

Fork the owner's private `/work` tree to try an edit without changing the original. The branch copies the working directory, file grants and ceilings. It has no interpreter, host tools, mounts, credentials, jobs or pending calls.

**Example: publish the reviewed edit.**

Call `diff` once for each review. Inspect the byte paths and before and after bytes. A missing file differs from an empty file. Later writes and branch closure leave the review intact.

```js
// A review keeps X even if another edit changes the branch to Y.
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({ files: { '/work/log': 'A' }, programs: [fs()] })
await using branch = await os.fork()

await branch.fs.writeFile({ path: 'log', data: 'X', mode: 'replace' })
const changes = await branch.diff()
await branch.fs.writeFile({ path: 'log', data: 'Y', mode: 'replace' })

console.log(changes.entries)
console.log(await os.apply({ changes }))
console.log((await os.fs.readText({ path: 'log' })).text)
```

```zig
// Publish only the review of X.
var os = try sdk.Os.createLite(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/log", .data = "A" }},
    .programs = &.{sdk.fs()},
});
defer os.deinit();
var branch = try os.fork();
defer branch.deinit();

_ = try branch.fs.writeFile(.{ .path = "log", .data = "X", .mode = .replace });
var changes = try branch.diff();
defer changes.deinit();
_ = try branch.fs.writeFile(.{ .path = "log", .data = "Y", .mode = .replace });

try std.testing.expect(try os.apply(.{ .changes = changes }) == .committed);
```

```rust
// Publish only the review of X.
use zembed::os::files::{Apply, Mode};
use zembed::{Os, os};

let os = Os::create_lite(os::Create::default().programs(vec![os::fs()]))?;
os.fs.write_file(b"log", b"A", Mode::Create)?;
let branch = os.fork()?;

branch.fs.write_file(b"log", b"X", Mode::Replace)?;
let changes = branch.diff()?;
branch.fs.write_file(b"log", b"Y", Mode::Replace)?;

assert!(matches!(os.apply(&changes)?, Apply::Committed { .. }));
assert_eq!(os.fs.read_file(b"log", None)?, b"X");
```

Pass the original review to its owner. A different owner, a copied JavaScript object or a parent write returns `conflict`. Fork again and review the new result. Never replay a stale write automatically.

A deletion has no `after` bytes. A rename records the source removal and destination change together. Close every parent handle, including duplicates, before publishing a nonempty review. Otherwise `apply` reports `unsupported` and leaves the parent intact.

Each base and review must fit in 16 MiB, including paths and framing. A larger record fails with `limit`. A write grant outside the read roots prevents review, even when the bytes match. This stops a comparison from revealing a hidden value.

**Keep host authority separate.**

Only the host owns the parent. Pass a scope to a caller that needs fewer rights. A scope cannot fork or publish. Limit concurrent branches and release reviews after use. Each branch holds a private copy of the named files.

The branch retains neither [mount sessions](#mounts) nor [network grants](#network). A private review cannot approve an external effect. A [stored job fork](#durable-jobs) copies a checkpoint instead of files.

**Publish to a store.**

The branch stays in memory. The parent publishes every reviewed file and the optional receipt in one transaction. An unrelated parent edit also invalidates the review. A retry with the original request and review returns the saved answer without another write.

```ts
// Keep the exact review until the host records the result.
import { Os } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using os = await Os.create({ store })
await using branch = await os.fork()

await branch.fs.writeText({ path: 'log', text: 'X' })
const changes = await branch.diff()
const publication = { changes, request: { sequence: 1, stream: 'publish' } }
await os.apply(publication)

await using next = await Os.restore({ store })
await next.apply(publication)
```

Use Zig `apply` with `.request` or Rust `apply_with_request` with `Some(EditRequest { ... })`. Edits and publications share the same 32 streams. Start each stream at one. Save each answer before advancing the sequence. Different inputs at the same sequence return `mismatch`.

After `uncertain`, close the owner and restore. Only the original review can recover its receipt. A process restart loses opaque reviews. Inspect the restored files and reconcile the outcome before requesting fresh approval. A receipt cannot recreate a branch or authorize external work.

**Upgrade readers before writers.** A catalog with directory entries uses `DIR2` to preserve empty directories. New readers accept both `DIR1` and `DIR2`. Older readers cannot restore `DIR2`, so upgrade every host that shares the store before publishing directories.

**Recover browser records.**

`indexedDb` from `zembed/stores` opens an explicit database for one trusted tenant. Supply a stable 32-byte key from outside IndexedDB. Keep the store and key away from guests. A database name cannot isolate untrusted scripts on the same origin.

For stored private files, pass the same `store` and machine `id` to `Os.create` and `Os.restore` from `zembed/lite`. Supply the programs, permissions and limits on each open. The Wasm codec authenticates the head. A successful restore fences the previous owner.

An aborted publication returns `uncertain` to the caller. Close the owner and restore before retrying the original edit with its request identity. A read-only scope cannot claim a write receipt. Keep the request in durable host storage before submission. Chrome can lose a `localStorage` write on process death.

For a host-defined record, authenticate the head and bind it to the machine, grants and ceilings. Save immutable blocks by SHA-256 digest. Use `compareExchangeHead` to compare the previous token and head bytes inside the transaction. Only transaction completion acknowledges a write.

The adapter retains the last two winning proposals. An older retry can return `uncertain`. Reconcile the original operation rather than submitting a new one. An in-memory `apply` alone does not persist files. Browser eviction destroys local recovery data.

> **Parent revisions matter.**
>
> A write followed by a revert still invalidates a review. Fork the new revision before another attempt.
