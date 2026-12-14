# Private files

`os.fs` exposes a private, in-memory volume rooted at `/work` to the host. The owner and its views share changes. A new machine starts with its own files. JavaScript [snapshots](#snapshots) do not include this volume.

Seed `files` with absolute paths and contents at creation. Relative paths start at `cwd`, which defaults to `/work`. Seed paths establish parent directories. Later writes need an existing parent. Use canonical paths without `.` or `..` components.

The owner defaults to read and write access under `/work`. A [view](#permissions) inherits the parent’s permissions unless it specifies its own. An explicit `permissions` object grants only the listed `read` and `write` roots and their descendants. An empty object denies both.

**Bytes.** `readFile` copies arbitrary bytes, up to the end of the file. For a range, pass `range: { offset: 1n, length: 64 }` in JavaScript or `Some((1, 64))` in Rust. Zig uses `offset` and the caller’s buffer length.

`writeFile` requires a mode. Use `create` to refuse an existing file or `replace` to overwrite an existing file without a version check. `appendFile` adds bytes at the end and creates a missing file. Each file can hold up to 16 MiB.

**Text.** `readText` returns complete UTF-8 lines with their endings. Line numbers start at one. The returned `file` records the absolute path, volume version and byte range, excluding the end offset. It grants no access.

`edit` needs read and write access. It replaces one exact match inside the observed range. A whole-file observation also permits `replaceAll` or replacement through `writeText`. Check `file.whole` before either operation. Passing a path to `writeText` creates a new file instead.

|Result|Meaning|
|---|---|
|`committed`|The change took effect at a new volume version.|
|`conflict`|The target already exists on creation, or the observation belongs to another machine or revision.|
|`no-match`|The observed range lacks the requested text.|
|`ambiguous`|A single replacement would have several possible targets.|

Every commit invalidates previous observations, even for other paths. On conflict, read again and check whether the change still makes sense. A refusal leaves the volume unchanged.

File errors travel separately from these results. In JavaScript, check `Os.HostError.code` for `not-found`, `invalid-path`, `invalid-range`, `invalid-text`, `denied`, `limit` or `closed`. Zig returns `error.Limit` if the requested lines exceed the caller’s buffer.

**Example: edit only the second line.** A files-only machine needs no interpreter. Both lines contain `A`, so a single replacement across the whole file would be ambiguous.

```js
// Read one line and pass its observation to the edit.
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/lines': 'A\nA' },
  programs: [fs()],
})
const { file } = await os.fs.readText({ path: 'lines', startLine: 2, lineCount: 1 })
const change = { file, oldText: 'A', newText: 'X' }
const result = await os.fs.edit(change)
console.log(result.status, (await os.fs.readText({ path: 'lines' })).text)
console.log((await os.fs.edit(change)).status)
```

```zig
// The read borrows the caller's buffer.
var os = try sdk.Os.createLite(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/lines", .data = "A\nA" }},
    .programs = &.{sdk.fs()},
});
defer os.deinit();
var buf: [64]u8 = undefined;
const line = try os.fs.readText(.{
    .path = "lines",
    .start_line = 2,
    .line_count = 1,
    .buffer = &buf,
});
const change: sdk.Os.Files.Edit = .{ .file = line.file, .old_text = "A", .new_text = "X" };
try std.testing.expect(try os.fs.edit(change) == .committed);
const bytes = try os.fs.readFile(.{ .path = "lines", .buffer = &buf });
try std.testing.expectEqualStrings("A\nX", bytes);
try std.testing.expect(try os.fs.edit(change) == .conflict);
```

```rust
// The line window is (first line, count).
let os = Os::create_lite(
    os::Create::default()
        .programs(vec![os::fs()])
        .files(vec![("/work/lines".into(), b"A\nA".to_vec())]),
)?;
let line = os.fs.read_text("lines", Some((2, 1)))?;
let result = os.fs.edit(&line.file, "A", "X", false)?;
assert!(matches!(result, os::files::Commit::Committed { .. }));
assert_eq!(os.fs.read_file(b"lines", None)?, b"A\nX");
let retry = os.fs.edit(&line.file, "A", "X", false)?;
assert!(matches!(retry, os::files::Commit::Conflict));
```

The edit commits `A\nX`. The first line stays intact. Reusing the same observation now returns `conflict`.

> **Guest access**
>
> Installing `fs` does not connect the volume to a guest’s `require('fs')`. A Node guest needs a separate [workspace provider](#workspace) or a [host tool](#tools).
