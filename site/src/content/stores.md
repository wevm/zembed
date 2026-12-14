# Private file stores

A store keeps the sandbox’s private `/work` directory and the results of guarded edits. Without a store, closing the owner discards the files. A store never grants guest JavaScript access to files on the host.

|Storage|What survives|When to use it|
|---|---|---|
|Omit `store`|Nothing after the owner closes|Throwaway work|
|`memory()`|A new owner with the same store object|Hand off files within one process|
|`sqlite(db, { key })`|A new process with the same local database and key|Recover files after a restart|

`Sandbox.create` creates a new sandbox. `Sandbox.restore` verifies its files and claims ownership. Both use `id: 'default'` unless the host supplies a name. Restore with the original ID, working directory and file permissions. Only creation accepts seed files.

**Example: recover an edit after a lost reply.** The first owner changes `A` to `B`. The next owner appends `C`, then repeats the original request. A receipt records the edit’s result alongside the file change.

```js
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using sandbox = await Sandbox.create({ files: { '/work/log': 'A' }, store })
const { file } = await sandbox.fs.readText({ path: 'log' })
const request = { sequence: 1, stream: 'review' }
await sandbox.fs.edit({ file, newText: 'B', oldText: 'A', request })

await using next = await Sandbox.restore({ store })
await next.fs.appendFile({ data: 'C', path: 'log' })
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
console.log(retry.status, (await next.fs.readText({ path: 'log' })).text)
```

```zig
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .store = &store,
    .files = &.{.{ .path = "/work/log", .data = "A" }},
});
defer sandbox.deinit();
var buf: [16]u8 = undefined;
const log: sdk.Sandbox.Files.Lines = .{ .path = "log", .buffer = &buf };
const edit: sdk.Sandbox.Files.Edit = .{
    .file = (try sandbox.fs.readText(log)).file,
    .old_text = "A",
    .new_text = "B",
    .request = .{ .stream = "review", .sequence = 1 },
};
_ = try sandbox.fs.edit(edit);
var next = try sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store });
defer next.deinit();
_ = try next.fs.appendFile(.{ .path = "log", .data = "C" });
const retry = try next.fs.edit(edit);
std.debug.assert(retry == .committed);
try std.testing.expectEqualStrings("BC", (try next.fs.readText(log)).text);
```

```rust
use zembed::sandbox::{Create, Store, files::{Commit, EditRequest}};

let store = Store::memory()?;
let sandbox = Sandbox::create(Create {
    files: vec![("/work/log".into(), b"A".to_vec())],
    store: Some(store.clone()),
    ..Create::default()
})?;
let file = sandbox.fs.read_text("log", None)?.file;
let request = Some(EditRequest { stream: "review", sequence: 1 });
sandbox.fs.edit_with_request(&file, "A", "B", false, request)?;

let next = Sandbox::restore(Create { store: Some(store), ..Create::default() })?;
next.fs.append_file(b"log", b"C")?;
let retry = next.fs.edit_with_request(&file, "A", "B", false, request)?;
assert!(matches!(retry, Commit::Committed { .. }));
assert_eq!(next.fs.read_file(b"log", None)?, b"BC");
```

The retry returns `committed` at the original version. The file still contains `BC`. After the claim, the previous owner’s file calls fail with `ownership-lost`.

**Retry rules.** Save the original file reference, edit and request before sending. Start each stream at 1. Save the result before advancing the sequence. The sandbox keeps the latest receipt for each of up to 32 streams. Ordinary writes and appends have no receipt.

|Result|What the host should do|
|---|---|
|`already-exists` or `not-found`|Check the ID. Creation never replaces a sandbox. Restore never creates one.|
|`ownership-lost`|Stop using the old owner and its views. Coordinate with the new owner before another restore.|
|`uncertain`|Stop using the owner. Restore, then retry a guarded edit with the exact original input. Inspect other writes before repeating them.|
|`mismatch`, `gap` or `retired`|Check the input and sequence. A changed, skipped or retired request cannot recover the old result.|
|`corrupt`|Check the key and database. Restore refuses a damaged file even if the next operation reads a different one.|

**SQLite.** Dedicate one local database and one random 32-byte key to each tenant. Keep the key outside the database. It authenticates the contents but does not encrypt them or detect a rollback to a valid older copy. Keep the database open until all owners close.

|Host|Open the store|
|---|---|
|Node.js|Pass a `DatabaseSync` from `node:sqlite` to `sqlite(db, { key })` from `zembed/stores`.|
|Zig|Link `sqlite3` and call `try sdk.stores.sqlite(path, key)`. Call `store.deinit()` last.|
|Rust|Enable the `sqlite` feature and call `zembed::sandbox::Store::sqlite(path, &key)?`.|

**Example: recover a file in a second process.** Start in the same directory with the same key. Both processes print `ready`.

For Node.js, set `STORE_KEY` to the key’s 64 hexadecimal digits. Save the script as `work.mjs`. Run `node work.mjs create` once, then `node work.mjs restore`. For Zig and Rust, supply `key` as 32 bytes and set `create` to true only on the first run.

```js
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from 'zembed'
import { sqlite } from 'zembed/stores'

using db = new DatabaseSync('project.db')
const store = sqlite(db, { key: Buffer.from(process.env.STORE_KEY, 'hex') })
await using sandbox = process.argv[2] === 'create'
  ? await Sandbox.create({ files: { '/work/status': 'ready' }, store })
  : await Sandbox.restore({ store })
console.log((await sandbox.fs.readText({ path: 'status' })).text)
```

```zig
var store = try sdk.stores.sqlite("project.db", key);
defer store.deinit();
var sandbox = if (create)
    try sdk.Sandbox.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/status", .data = "ready" }},
        .store = &store,
    })
else
    try sdk.Sandbox.restore(init.gpa, init.io, .{ .store = &store });
defer sandbox.deinit();
var buf: [16]u8 = undefined;
const status = try sandbox.fs.readText(.{ .path = "status", .buffer = &buf });
std.debug.print("{s}\n", .{status.text});
```

```rust
let store = sandbox::Store::sqlite("project.db", &key)?;
let sandbox = if create {
    Sandbox::create(sandbox::Create {
        files: vec![("/work/status".into(), b"ready".to_vec())],
        store: Some(store),
        ..sandbox::Create::default()
    })?
} else {
    Sandbox::restore(sandbox::Create { store: Some(store), ..sandbox::Create::default() })?
};
println!("{}", sandbox.fs.read_text("status", None)?.text);
```

Both stores retain old blocks. Monitor disk usage for long-lived SQLite sandboxes. Use a dedicated connection and run synchronous database calls off the main event loop.

> **What restore covers**
>
> JavaScript starts fresh. Save [session snapshots](#snapshots) separately. Follow [recovery](#recovery) for external calls. A file receipt records only a private edit.
