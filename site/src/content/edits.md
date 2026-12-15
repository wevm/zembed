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

The host, guest `sandbox.fs` and every view share one order of commits. Zig and Rust return the same statuses as the tagged unions `Commit` and `files::Commit`.

**Retries with receipts.** With a [store](#persistence), pass `request: { stream, sequence }` to `edit`. A retry with the same observation and request returns the original result instead of applying the edit twice. Zig passes `.request`, and Rust calls `edit_with_request`.

**Example: a successful edit, then a conflict.** The host reads a price and writes an unrelated file. The first edit commits, and a second edit with the same observation fails.

```ts
// An observation stays valid until its own file changes.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
await sandbox.fs.writeText('price.txt', '21')
const { file } = await sandbox.fs.readText('price.txt')
await sandbox.fs.writeText('notes.txt', 'unrelated')
const first = await sandbox.fs.edit(file, { oldText: '21', newText: '24' })
const second = await sandbox.fs.edit(file, { oldText: '24', newText: '30' })
console.log(first.status, second.status, await sandbox.fs.readFile('price.txt', 'utf8'))
```

```zig
// An observation stays valid until its own file changes.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
_ = try sandbox.fs.writeText(.{ .target = .{ .path = "price.txt" }, .text = "21" });
var buf: [64]u8 = undefined;
const read = try sandbox.fs.readText(.{ .path = "price.txt", .buffer = &buf });
_ = try sandbox.fs.writeText(.{ .target = .{ .path = "notes.txt" }, .text = "unrelated" });
const first = try sandbox.fs.edit(.{ .file = read.file, .old_text = "21", .new_text = "24" });
const second = try sandbox.fs.edit(.{ .file = read.file, .old_text = "24", .new_text = "30" });
const price = try sandbox.fs.readFile(.{ .path = "price.txt", .buffer = &buf });
std.debug.print("{t} {t} {s}\n", .{ first, second, price });
```

```rust
// An observation stays valid until its own file changes.
use zembed::sandbox::files::{Commit, Target};
let sandbox = Sandbox::new()?;
sandbox.fs.write_text(Target::Path("price.txt"), "21")?;
let read = sandbox.fs.read_text("price.txt", None)?;
sandbox.fs.write_text(Target::Path("notes.txt"), "unrelated")?;
let first = sandbox.fs.edit(&read.file, "21", "24", false)?;
let second = sandbox.fs.edit(&read.file, "24", "30", false)?;
assert!(matches!(first, Commit::Committed { .. }));
assert_eq!(second, Commit::Conflict);
assert_eq!(sandbox.fs.read_file(b"price.txt", None)?, b"24");
```

The first edit commits and the second reports `conflict`. The file holds `24`.

> **Scripts too**
>
> Guest code gets the same guarantee. `await sandbox.fs.edit(file, { oldText, newText })` in a script returns the same statuses as the host call.
