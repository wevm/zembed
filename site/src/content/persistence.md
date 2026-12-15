# Persistence

A store keeps the virtual filesystem and the results of guarded edits after the owner closes. Without one, closing the owner discards the files. A store never gives a script access to host files.

|Store|What survives|Use it to|
|---|---|---|
|None|Nothing after the owner closes|Run throwaway work|
|`memory()`|A new owner in the same process with the same store object|Hand files to a new owner|
|`sqlite(db, { key })`|A new process with the same database and key|Recover files after a restart|

`Sandbox.create` creates a stored sandbox, and `Sandbox.restore` verifies its files and claims ownership. Both use the ID `default` unless the host passes `id`. Restore with the original ID, working directory and permissions. Only creation accepts seed files. JavaScript state does not survive, so keep [session snapshots](#snapshots) separately.

**Example: retry an edit after a lost reply.** The first owner changes `A` to `B`, and its reply is lost. A new owner appends `C`, then repeats the same request.

```ts
// The receipt answers the retry without applying the edit twice.
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using sandbox = await Sandbox.create({ files: { '/work/log': 'A' }, store })
const { file } = await sandbox.fs.readText('log')
const request = { sequence: 1, stream: 'review' }
await sandbox.fs.edit(file, { newText: 'B', oldText: 'A', request })

await using next = await Sandbox.restore({ store })
await next.fs.appendFile('log', 'C')
const retry = await next.fs.edit(file, { newText: 'B', oldText: 'A', request })
console.log(retry.status, (await next.fs.readText('log')).text)
```

```zig
// The receipt answers the retry without applying the edit twice.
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
try std.testing.expect(retry == .committed);
try std.testing.expectEqualStrings("BC", (try next.fs.readText(log)).text);
```

```rust
// The receipt answers the retry without applying the edit twice.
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

The retry returns `committed` at the original version, and the file holds `BC`. After the claim, the first owner's file calls fail with `ownership-lost`.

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

**Example: recover a file in a second process.** The first run creates the sandbox and the second restores it. Both print `ready`.

```ts
// Run `node work.ts create` once, then `node work.ts`. STORE_KEY holds 64 hex digits.
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from 'zembed'
import { sqlite } from 'zembed/stores'

using db = new DatabaseSync('project.db')
const store = sqlite(db, { key: Buffer.from(process.env.STORE_KEY ?? '', 'hex') })
await using sandbox =
  process.argv[2] === 'create'
    ? await Sandbox.create({ files: { '/work/status': 'ready' }, store })
    : await Sandbox.restore({ store })
console.log((await sandbox.fs.readText('status')).text)
```

```zig
// `key` holds 32 bytes, and `create` is true only on the first run.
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
// `key` holds 32 bytes, and `create` is true only on the first run.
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

Both stores keep old blocks, so long-lived SQLite sandboxes need disk monitoring. Run synchronous database calls off the main event loop.

> **What restore covers**
>
> Restore covers files and edit receipts. Follow [Recovery](#recovery) for calls to external services.
