# Guarded edits

A guarded edit changes a file only if it still matches what the caller read. A harness uses it to apply an agent's edit without overwriting a change it never saw.

`readText(path)` returns the requested lines and a `file`. The `file` is an observation: the absolute path, the version of the file at the read, and the byte range the lines cover. It grants nothing, and a host can serialize it and pass it on.

`edit(file, { oldText, newText })` replaces one exact match of `oldText` within the observed lines. `replaceAll: true` replaces every match, and it requires an observation of the whole file. `writeText(file, text)` replaces the whole observed file in one step.

|Status|Meaning|
|---|---|
|`committed`|The change is published, with the new `version` and the changed `paths`|
|`conflict`|The file changed or was replaced since the read, and nothing changed|
|`no-match`|`oldText` does not occur in the observed lines|
|`ambiguous`|`oldText` occurs more than once and `replaceAll` is off|

An edit fails with `conflict` when the file changed after the read, through any caller. Writes to other files leave the observation valid. After a `conflict`, read the file again and decide whether the edit still applies.

The host, guest `tools.fs` and every view share one order of commits. Zig and Rust return the same statuses as the tagged unions `Commit` and `files::Commit`, and Swift as the `Commit` enum.

**Retries with receipts.** With a [store](#persistence), pass `request: { stream, sequence }` to `edit`. A retry with the same observation and request returns the original result instead of applying the edit twice. Zig passes `.request`, and Rust calls `edit_with_request`.

**Example: commit a price edit, then refuse a stale one.** The host reads a price and writes an unrelated file. The first edit commits, and a second edit with the same observation fails.

```ts
// An observation stays valid until its own file changes.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const fs = sandbox.fs
await fs.writeText('price.txt', '21')
const { file } = await fs.readText('price.txt')
await fs.writeText('notes.txt', 'unrelated')

// [!code highlight:2]
const first = await fs.edit(file, { oldText: '21', newText: '24' })
const second = await fs.edit(file, { oldText: '24', newText: '30' })
console.log(first.status, second.status) // committed conflict
```

```zig
// An observation stays valid until its own file changes.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
const fs = &sandbox.fs;
var buffer: [64]u8 = undefined;
_ = try fs.writeText(.{
    .target = .{ .path = "price.txt" },
    .text = "21",
});
const read = try fs.readText(.{
    .path = "price.txt",
    .buffer = &buffer,
});
_ = try fs.writeText(.{
    .target = .{ .path = "notes.txt" },
    .text = "unrelated",
});

// [!code highlight:10]
const first = try fs.edit(.{
    .file = read.file,
    .old_text = "21",
    .new_text = "24",
});
const second = try fs.edit(.{
    .file = read.file,
    .old_text = "24",
    .new_text = "30",
});
std.debug.print("{t} {t}\n", .{ first, second });
// committed conflict
```

```rust
// An observation stays valid until its own file changes.
use zembed::sandbox::files::{Commit, Target};
let sandbox = Sandbox::new()?;
let fs = &sandbox.fs;
fs.write_text(Target::Path("price.txt"), "21").await?;
let read = fs.read_text("price.txt", None).await?;
fs.write_text(Target::Path("notes.txt"), "unrelated")
    .await?;

// [!code highlight:2]
let first = fs.edit(&read.file, "21", "24", false).await?;
let second = fs.edit(&read.file, "24", "30", false).await?;
assert!(matches!(
    (first, second),
    (Commit::Committed { .. }, Commit::Conflict)
));
```

```swift
// An observation stays valid until its own file changes.
let sandbox = try await Sandbox.create()
let fs = sandbox.fs
_ = try await fs.writeText("price.txt", "21")
let read = try await fs.readText("price.txt")
_ = try await fs.writeText("notes.txt", "unrelated")

// [!code highlight:2]
let first = try await fs.edit(read.file, oldText: "21", newText: "24")
let second = try await fs.edit(read.file, oldText: "24", newText: "30")
print(first, second) // committed conflict
```

The first edit commits and the second reports `conflict`, so the file keeps `24`.

> **Scripts too**
>
> Guest code gets the same guarantee. `await sandbox.fs.edit(file, { oldText, newText })` in a script returns the same statuses as the host call.
