# Persistence

A store keeps the virtual filesystem and edit receipts after the owner closes.

```mermaid
sequenceDiagram
  participant One as Process one
  participant Store as Store
  participant Two as Process two
  One->>Store: create and write
  Note over One: crash
  Two->>Store: restore
  Store-->>Two: files and receipts
```

|Store|What survives|
|---|---|
|None|Nothing after the owner closes|
|`memory()`|A new owner in the same process|
|`sqlite(db, { key })`|A new process with the same database and key|

`Runtime.restore` verifies the files and claims ownership. Restore with the original `id`, working directory and permissions. JavaScript state needs [snapshots](#snapshots).

**Example: retry an edit after a lost reply.** A new owner repeats the lost request.

```ts
// Edit a file, restore the store, then repeat the same edit.
import { Runtime } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using runtime = await Runtime.create({
  files: { '/work/status.md': 'draft' },
  store,
})

const { file } = await runtime.fs.readText('status.md')
const edit = {
  newText: 'final',
  oldText: 'draft',
  request: { sequence: 1, stream: 'review' },
}
await runtime.fs.edit(file, edit)

// [!code highlight:3]
await using next = await Runtime.restore({ store })
await next.fs.appendFile('status.md', ' (approved)')
const retry = await next.fs.edit(file, edit)

const { text } = await next.fs.readText('status.md')
console.log(retry.status, text) // committed final (approved)
```

```zig
// Edit a file, restore the store, then repeat the same edit.
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .store = &store,
    .files = &.{.{ .path = "/work/status.md", .data = "draft" }},
});
defer runtime.deinit();

var buf: [32]u8 = undefined;
const status: sdk.Runtime.Files.Lines = .{
    .path = "status.md",
    .buffer = &buf,
};
const edit: sdk.Runtime.Files.Edit = .{
    .file = (try runtime.fs.readText(status)).file,
    .old_text = "draft",
    .new_text = "final",
    .request = .{ .stream = "review", .sequence = 1 },
};
_ = try runtime.fs.edit(edit);

// [!code highlight:9]
var next = try sdk.Runtime.restore(init.gpa, init.io, .{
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
use zembed::runtime::{
    Create, Store,
    files::{Commit, EditRequest},
};

let store = Store::memory()?;
let runtime = Runtime::create(Create {
    files: vec![("/work/status.md".into(), b"draft".to_vec())],
    store: Some(store.clone()),
    ..Create::default()
})?;

let file = runtime.fs.read_text("status.md", None).await?.file;
let request = Some(EditRequest {
    stream: "review",
    sequence: 1,
});
runtime
    .fs
    .edit_with_request(&file, "draft", "final", false, request)
    .await?;

// [!code highlight:8]
let next = Runtime::restore(Create {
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
let runtime = try await Runtime.create(
  Create(
    store: store, files: [("/work/status.md", Array("draft".utf8))]))

let file = try await runtime.fs.readText("status.md").file
let request = EditRequest(stream: "review", sequence: 1)
_ = try await runtime.fs.edit(
  file, oldText: "draft", newText: "final", request: request)

// [!code highlight:4]
let next = try await Runtime.restore(Create(store: store))
try await next.fs.appendFile("status.md", " (approved)")
let retry = try await next.fs.edit(
  file, oldText: "draft", newText: "final", request: request)

let text = try await next.fs.readText("status.md").text
print(retry, text) // committed final (approved)
```

The retry returns `committed`, and the file holds `final (approved)`. The first owner's calls now fail with `ownership-lost`.

**Example: keep script edits after a crash.** The first owner never checkpoints.

```ts
// Keep shell and Python edits, then read them from a new owner.
import { Runtime } from 'zembed'
import { memory } from 'zembed/stores'
import { fs, javascript, python, sh } from 'zembed/tools'

const store = memory()
const tools = [javascript(), sh(), python(), fs()]
await using runtime = await Runtime.create({ store, tools })
// [!code highlight:4]
await runtime.sh.exec('printf 120 > build')
await runtime.py.exec(`n = int(open('build').read())
open('build', 'w').write(str(n + 8))`)

await using next = await Runtime.restore({ store, tools })
const run = await next.js.exec(
  "text(await tools.fs.readFile('build', 'utf8'))",
)
console.log(run.output) // [{ type: 'text', text: '128' }]
```

```zig
// Keep shell and Python edits, then read them from a new owner.
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
const tools: []const sdk.Runtime.Tool = &.{
    sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{}),
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .store = &store,
    .tools = tools,
});
defer runtime.deinit();
// [!code highlight:7]
var shell = try runtime.sh.exec("printf 120 > build");
shell.deinit();
var python = try runtime.py.exec(
    \\n = int(open('build').read())
    \\open('build', 'w').write(str(n + 8))
, .{});
python.deinit();

var next = try sdk.Runtime.restore(init.gpa, init.io, .{
    .store = &store,
    .tools = tools,
});
defer next.deinit();
var run = try next.js.exec(
    "text(await tools.fs.readFile('build', 'utf8'))",
    .{},
);
defer run.deinit();
std.debug.print("{s}\n", .{run.output[0].text}); // 128
```

```rust
// Keep shell and Python edits, then read them from a new owner.
let store = runtime::Store::memory()?;
let create = || runtime::Create {
    store: Some(store.clone()),
    ..runtime::Create::default().tools(vec![
        runtime::javascript(),
        runtime::sh(),
        runtime::python(),
        runtime::fs(),
    ])
};
let runtime = Runtime::create(create())?;
// [!code highlight:5]
runtime.sh.exec("printf 120 > build").await?;
let options = runtime::PythonOptions::default();
let source = "n = int(open('build').read())
open('build', 'w').write(str(n + 8))";
runtime.py.exec(source, &options).await?;

let next = Runtime::restore(create())?;
let run = next
    .js
    .exec("text(await tools.fs.readFile('build', 'utf8'))")
    .await?;
let Some(Output::Text(build)) = run.output.first() else {
    return Err("expected text".into());
};
writeln!(io::stdout(), "{build}")?; // 128
```

```swift
// Keep shell and Python edits, then read them from a new owner.
let store = try Store.memory()
let tools = [javascript(), sh(), python(), fs()]
let runtime = try await Runtime.create(
  Create(store: store, tools: tools))
// [!code highlight:5]
_ = try await runtime.sh.exec("printf 120 > build")
_ = try await runtime.py.exec("""
  n = int(open('build').read())
  open('build', 'w').write(str(n + 8))
  """)

let next = try await Runtime.restore(
  Create(store: store, tools: tools))
let run = try await next.js.exec(
  "text(await tools.fs.readFile('build', 'utf8'))")
guard case .text(let build) = run.output.first else {
  preconditionFailure("no text")
}
print(build) // 128
```

The new owner reads `128`. A script's edits commit in one swap before its result or wait reaches the host.

**Example: recover a file in a second process.** The first run creates the runtime and the second restores it.

```ts
// Create the runtime on the first run, and restore it after.
// Run `node work.ts create` once, then `node work.ts`.
import { DatabaseSync } from 'node:sqlite'
import { Runtime } from 'zembed'
import { sqlite } from 'zembed/stores'

using db = new DatabaseSync('project.db')
// STORE_KEY holds 64 hex digits.
const store = sqlite(db, {
  key: Buffer.from(process.env.STORE_KEY ?? '', 'hex'),
})

await using runtime =
  process.argv[2] === 'create'
    ? await Runtime.create({
        files: { '/work/status': 'ready' },
        store,
      })
    : await Runtime.restore({ store }) // [!code highlight]

console.log((await runtime.fs.readText('status')).text) // ready
```

```zig
// Create the runtime on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
var store = try sdk.stores.sqlite("project.db", key);
defer store.deinit();

var runtime = if (create)
    try sdk.Runtime.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/status", .data = "ready" }},
        .store = &store,
    })
else
    try sdk.Runtime.restore(init.gpa, init.io, .{ .store = &store }); // [!code highlight]
defer runtime.deinit();

var buf: [16]u8 = undefined;
const status = try runtime.fs.readText(.{
    .path = "status",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{status.text}); // ready
```

```rust
// Create the runtime on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
let store = runtime::Store::sqlite("project.db", &key)?;

let runtime = if create {
    Runtime::create(runtime::Create {
        files: vec![("/work/status".into(), b"ready".to_vec())],
        store: Some(store),
        ..runtime::Create::default()
    })?
} else {
    // [!code highlight:4]
    Runtime::restore(runtime::Create {
        store: Some(store),
        ..runtime::Create::default()
    })?
};

println!("{}", runtime.fs.read_text("status", None).await?.text); // ready
```

```swift
// Create the runtime on the first run, and restore it after.
// `key` holds 32 bytes, and `create` is true only on the first run.
let store = try Store.sqlite(path: "project.db", key: key)

let runtime =
  create
  ? try await Runtime.create(
    Create(store: store, files: [("/work/status", Array("ready".utf8))]))
  : try await Runtime.restore(Create(store: store)) // [!code highlight]

print(try await runtime.fs.readText("status").text) // ready
```

Both runs print `ready`.

|Result|Host action|
|---|---|
|`already-exists`, `not-found`|Check the ID.|
|`ownership-lost`|Stop using the old owner and its views.|
|`uncertain`|Restore, then retry the guarded edit with the original input.|
|`mismatch`, `gap`, `retired`|Check the input and sequence.|
|`corrupt`|Check the key and database.|

**Save before sending.** Save the file, the edit and the request first. The runtime keeps the latest receipt of up to 32 streams.

**Keep the key outside the database.** Use one database and one random 32-byte key per tenant. The key authenticates but does not encrypt.

> **What restore covers**
>
> Restore covers files and edit receipts. Follow [Recovery](#recovery) for calls to external services.
