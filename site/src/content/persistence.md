# Persistence

A store keeps the virtual filesystem and the results of guarded edits after the owner closes. Without one, closing the owner discards the files. A store never gives a script access to host files.

|Store|What survives|Use it to|
|---|---|---|
|None|Nothing after the owner closes|Run throwaway work|
|`memory()`|A new owner in the same process with the same store object|Hand files to a new owner|
|`sqlite(db, { key })`|A new process with the same database and key|Recover files after a restart|

`Sandbox.create` creates a stored sandbox, and `Sandbox.restore` verifies its files and claims ownership. Both use the ID `default` unless the host passes `id`. Restore with the original ID, working directory and permissions. Only creation accepts seed files. JavaScript state does not survive, so keep [session snapshots](#snapshots) separately.

**Example: retry an edit after a lost reply.** The first owner changes `draft` to `final` in a status file, and its reply is lost. A new owner appends ` (approved)`, then repeats the same request.

```ts
// Edit a file, restore the store, then repeat the same edit.
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using sandbox = await Sandbox.create({
  files: { '/work/status.md': 'draft' },
  store,
})

const { file } = await sandbox.fs.readText('status.md')
const edit = {
  newText: 'final',
  oldText: 'draft',
  request: { sequence: 1, stream: 'review' },
}
await sandbox.fs.edit(file, edit)

// [!code highlight:3]
await using next = await Sandbox.restore({ store })
await next.fs.appendFile('status.md', ' (approved)')
const retry = await next.fs.edit(file, edit)

const { text } = await next.fs.readText('status.md')
console.log(retry.status, text) // committed final (approved)
```

```zig
// Edit a file, restore the store, then repeat the same edit.
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .store = &store,
    .files = &.{.{ .path = "/work/status.md", .data = "draft" }},
});
defer sandbox.deinit();

var buf: [32]u8 = undefined;
const status: sdk.Sandbox.Files.Lines = .{
    .path = "status.md",
    .buffer = &buf,
};
const edit: sdk.Sandbox.Files.Edit = .{
    .file = (try sandbox.fs.readText(status)).file,
    .old_text = "draft",
    .new_text = "final",
    .request = .{ .stream = "review", .sequence = 1 },
};
_ = try sandbox.fs.edit(edit);

// [!code highlight:9]
var next = try sdk.Sandbox.restore(init.gpa, init.io, .{
    .store = &store,
});
defer next.deinit();
_ = try next.fs.appendFile(.{
    .path = "status.md",
    .data = " (approved)",
});
const retry = try next.fs.edit(edit);

const text = (try next.fs.readText(status)).text;
std.debug.print("{s} {s}\n", .{ @tagName(retry), text });
// committed final (approved)
```

```rust
// Edit a file, restore the store, then repeat the same edit.
use zembed::sandbox::{
    Create, Store,
    files::{Commit, EditRequest},
};

let store = Store::memory()?;
let sandbox = Sandbox::create(Create {
    files: vec![("/work/status.md".into(), b"draft".to_vec())],
    store: Some(store.clone()),
    ..Create::default()
})?;

let file = sandbox.fs.read_text("status.md", None).await?.file;
let request = Some(EditRequest {
    stream: "review",
    sequence: 1,
});
sandbox
    .fs
    .edit_with_request(&file, "draft", "final", false, request)
    .await?;

// [!code highlight:8]
let next = Sandbox::restore(Create {
    store: Some(store),
    ..Create::default()
})?;
next.fs.append_file(b"status.md", b" (approved)").await?;
let retry = next
    .fs
    .edit_with_request(&file, "draft", "final", false, request)
    .await?;

let text = next.fs.read_text("status.md", None).await?.text;
assert!(matches!(retry, Commit::Committed { .. }));
assert_eq!(text, "final (approved)");
```

```swift
// Edit a file, restore the store, then repeat the same edit.
let store = try Store.memory()
let sandbox = try await Sandbox.create(
  Create(
    store: store, files: [("/work/status.md", Array("draft".utf8))]))

let file = try await sandbox.fs.readText("status.md").file
let request = EditRequest(stream: "review", sequence: 1)
_ = try await sandbox.fs.edit(
  file, oldText: "draft", newText: "final", request: request)

// [!code highlight:4]
let next = try await Sandbox.restore(Create(store: store))
try await next.fs.appendFile("status.md", " (approved)")
let retry = try await next.fs.edit(
  file, oldText: "draft", newText: "final", request: request)

let text = try await next.fs.readText("status.md").text
print(retry, text) // committed final (approved)
```

The retry returns `committed` at the original version, and the file holds `final (approved)`. After the claim, the first owner's file calls fail with `ownership-lost`.

**Retry rules.** Save the file reference, the edit and the request before sending. Start each stream at sequence 1, and save the result before advancing it. The sandbox keeps the latest receipt for each of up to 32 streams. Plain writes and appends have no receipt.

|Result|What the host does|
|---|---|
|`already-exists` or `not-found`|Checks the ID. Creation never replaces a sandbox, and restore never creates one.|
|`ownership-lost`|Stops using the old owner and its views.|
|`uncertain`|Stops using the owner, restores, then retries a guarded edit with the exact original input.|
|`mismatch`, `gap` or `retired`|Checks the input and sequence. A changed, skipped or retired request cannot recover the old result.|
|`corrupt`|Checks the key and database. Restore refuses a damaged file.|

**SQLite.** Give each tenant one database and one random 32-byte key, kept outside the database. The key authenticates the contents but does not encrypt them or detect a rollback to an older valid copy. Keep the database open until every owner closes.

|Host|Open the store|
|---|---|
|Node.js|Pass a `DatabaseSync` from `node:sqlite` to `sqlite(db, { key })` from `zembed/stores`.|
|Zig|Link `sqlite3` and call `try sdk.stores.sqlite(path, key)`. Call `store.deinit()` last.|
|Rust|Enable the `sqlite` feature and call `sandbox::Store::sqlite(path, &key)?`.|
|Swift|Call `try Store.sqlite(path: path, key: key)`. Apple platforms ship `sqlite3`.|

**Example: recover a file in a second process.** The first run creates the sandbox and the second restores it. Both print `ready`.

```ts
// Create the sandbox on the first run, and restore it after.
// Run `node work.ts create` once, then `node work.ts`.
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from 'zembed'
import { sqlite } from 'zembed/stores'

using db = new DatabaseSync('project.db')
// STORE_KEY holds 64 hex digits.
const store = sqlite(db, {
  key: Buffer.from(process.env.STORE_KEY ?? '', 'hex'),
})

await using sandbox =
  process.argv[2] === 'create'
    ? await Sandbox.create({
        files: { '/work/status': 'ready' },
        store,
      })
    : await Sandbox.restore({ store }) // [!code highlight]

console.log((await sandbox.fs.readText('status')).text) // ready
```

```zig
// Create the sandbox on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
var store = try sdk.stores.sqlite("project.db", key);
defer store.deinit();

var sandbox = if (create)
    try sdk.Sandbox.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/status", .data = "ready" }},
        .store = &store,
    })
else
    try sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store }); // [!code highlight]
defer sandbox.deinit();

var buf: [16]u8 = undefined;
const status = try sandbox.fs.readText(.{
    .path = "status",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{status.text}); // ready
```

```rust
// Create the sandbox on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
let store = sandbox::Store::sqlite("project.db", &key)?;

let sandbox = if create {
    Sandbox::create(sandbox::Create {
        files: vec![("/work/status".into(), b"ready".to_vec())],
        store: Some(store),
        ..sandbox::Create::default()
    })?
} else {
    // [!code highlight:4]
    Sandbox::restore(sandbox::Create {
        store: Some(store),
        ..sandbox::Create::default()
    })?
};

println!("{}", sandbox.fs.read_text("status", None).await?.text); // ready
```

```swift
// Create the sandbox on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
let store = try Store.sqlite(path: "project.db", key: key)

let sandbox =
  create
  ? try await Sandbox.create(
    Create(store: store, files: [("/work/status", Array("ready".utf8))]))
  : try await Sandbox.restore(Create(store: store)) // [!code highlight]

print(try await sandbox.fs.readText("status").text) // ready
```

Both stores keep old blocks, so long-lived SQLite sandboxes need disk monitoring. Run synchronous database calls off the main event loop.

> **What restore covers**
>
> Restore covers files and edit receipts. Follow [Recovery](#recovery) for calls to external services.
