# Guarded edits

A guarded edit changes a file only if it still matches what the caller read.

```mermaid
flowchart LR
  read["readText<br/>file + version"] --> edit["edit"]
  edit -->|"version matches"| committed["committed"]
  edit -->|"file changed"| conflict["conflict"]
```

`readText` returns the lines and a `file` that records the path, version and range. `edit(file, { oldText, newText })` replaces one exact match within those lines. `writeText(file, text)` replaces the whole observed file.

|Status|Meaning|
|---|---|
|`committed`|Published, with the new `version` and the changed `paths`|
|`conflict`|The file changed since the read, and nothing changed|
|`no-match`|`oldText` is not in the observed lines|
|`ambiguous`|`oldText` occurs more than once without `replaceAll`|

**Example: commit a price edit, then refuse a stale one.** Writes to other files leave the observation valid.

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

**Retries return receipts.** With a [store](#persistence), pass `request: { stream, sequence }`. A retry with the same observation and request returns the original result.

> **Scripts too**
>
> The host, guest `tools.fs` and every view share one order of commits. A script's edit returns the same statuses.
