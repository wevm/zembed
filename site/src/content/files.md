# Virtual filesystem

The virtual filesystem holds the files a task works on, which the application and its scripts share. A harness can seed inputs, let an agent edit them in a script, and read the results without an interpreter.

Every sandbox with the `fs` tool holds one virtual filesystem, starting in `/work`. The host reaches it through `sandbox.fs`. Scripts reach the same files through `sandbox.fs` and, with the Node library, through `node:fs`, `fs/promises` and `require('fs')`. A write from any of them is visible to the others at once.

No host file is reachable. Every path resolves under `/work`, and a host call outside it fails with `denied`. In a script, the same call throws an error the script can catch.

Relative paths start at the view's `cwd`, which defaults to `/work`. A [scope](#scopes) can move `cwd` and narrow the read and write roots.

The host API needs no interpreter, so a lite sandbox with only `fs()` edits files without loading JavaScript. Seed initial files with `files` at creation, keyed by absolute paths under `/work`. Missing parent directories appear with them.

By default the files live in an in-memory tree that the sandbox owns, and they last until it closes. A [store](#persistence) keeps that tree across owners. A [backend](#backends) replaces the tree with host storage, such as a project directory.

|Operation|TypeScript|Zig|Rust|Swift|
|---|---|---|---|---|
|Read bytes|`readFile(path)`|`readFile(.{ .path, .buffer })`|`read_file(path, range)`|`readFile(path, offset:, length:)`|
|Read text lines|`readText(path)`|`readText(.{ .path, .buffer })`|`read_text(path, lines)`|`readText(path, startLine:, lineCount:)`|
|Write bytes|`writeFile(path, data)`|`writeFile(.{ .path, .data })`|`write_file(path, data, mode)`|`writeFile(path, bytes:, mode:)`|
|Create or replace text|`writeText(path or file, text)`|`writeText(.{ .target, .text })`|`write_text(target, text)`|`writeText(path or file, text)`|
|Append|`appendFile(path, data)`|`appendFile(.{ .path, .data })`|`append_file(path, data)`|`appendFile(path, text)`|
|[Guarded edit](#edits)|`edit(file, { oldText, newText })`|`edit(.{ .file, .old_text, .new_text })`|`edit(file, old, new, all)`|`edit(file, oldText:, newText:)`|
|Inspect|`stat`, `access`, `realpath`|`stat`, `access`, `realpath`|`stat`, `access`, `realpath`|`stat`, `access`, `realpath`|
|Metadata|`lstat`, `chmod`, `chown`, `utimes`, `lutimes`|The same|The same|The same|
|Links|`symlink`, `readlink`, `link`|The same|The same|The same|
|List|`readdir`, `glob`|`readdir`, `readdirWithFileTypes`, `glob`|`readdir`, `readdir_with_file_types`, `glob`|`readdir`, `readdirWithFileTypes`, `glob`|
|Change the tree|`mkdir`, `mkdtemp`, `rename`, `copyFile`, `cp`, `rm`, `unlink`, `truncate`|The same, plus `rmdir`|The same in snake case, plus `rmdir`|The same, plus `rmdir`|

`glob` matches paths within the view. A `*` matches characters within one path component and `?` matches one character. A whole-component `**` matches any number of directories, as in `**/*.txt`.

**Example: write a to-do list on the host.** The host writes a file by a relative path and reads it back with its absolute path.

```ts
// Relative paths start in /work.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

await sandbox.fs.writeText('todo.txt', 'ship v2') // [!code highlight]
const { text } = await sandbox.fs.readText('todo.txt')
const path = await sandbox.fs.realpath('todo.txt') // [!code highlight]

console.log(text, path) // ship v2 /work/todo.txt
```

```zig
// Relative paths start in /work.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
var buffer: [64]u8 = undefined;

// [!code highlight:4]
_ = try sandbox.fs.writeText(.{
    .target = .{ .path = "todo.txt" },
    .text = "ship v2",
});
const todo = try sandbox.fs.readText(.{
    .path = "todo.txt",
    .buffer = &buffer,
});
const path = try sandbox.fs.realpath(.{ .path = "todo.txt" }); // [!code highlight]

std.debug.print("{s} {s}\n", .{ todo.text, path });
// ship v2 /work/todo.txt
```

```rust
// Relative paths start in /work.
let sandbox = Sandbox::new()?;

// [!code highlight:4]
sandbox
    .fs
    .write_text(sandbox::files::Target::Path("todo.txt"), "ship v2")
    .await?;
let todo = sandbox.fs.read_text("todo.txt", None).await?;
let path = sandbox.fs.realpath(b"todo.txt").await?; // [!code highlight]

println!("{} {}", todo.text, String::from_utf8_lossy(&path));
// ship v2 /work/todo.txt
```

```swift
// Relative paths start in /work.
let sandbox = try await Sandbox.create()

_ = try await sandbox.fs.writeText("todo.txt", "ship v2") // [!code highlight]
let todo = try await sandbox.fs.readText("todo.txt")
let path = try await sandbox.fs.realpath("todo.txt") // [!code highlight]

print(todo.text, path) // ship v2 /work/todo.txt
```

The host reads `ship v2` back from `/work/todo.txt`.

**Example: total an invoice in a script.** The script writes the total to a new directory. The host finds the file with `glob` and reads the match.

```ts
// The script and the host share one virtual filesystem.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:5]
await sandbox.js.exec(`
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
`)

const [match] = await sandbox.fs.glob('**/*.txt')
console.log(await sandbox.fs.readFile(match!, 'utf8')) // 4200
```

```zig
// The script and the host share one virtual filesystem.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();

// [!code highlight:5]
var run = try sandbox.js.exec(
    \\await tools.fs.mkdir('report')
    \\const cents = 1999 + 2201
    \\await tools.fs.writeFile('report/total.txt', String(cents))
, .{});
defer run.deinit();

var names: [64]u8 = undefined;
var matches = try sandbox.fs.glob(.{
    .path = "**/*.txt",
    .buffer = &names,
});
var buffer: [8]u8 = undefined;
const total = try sandbox.fs.readFile(.{
    .path = matches.next().?,
    .buffer = &buffer,
});
std.debug.print("{s}\n", .{total}); // 4200
```

```rust
// The script and the host share one virtual filesystem.
let sandbox = Sandbox::new()?;

// [!code highlight:10]
sandbox
    .js
    .exec(
        "
    await tools.fs.mkdir('report')
    const cents = 1999 + 2201
    await tools.fs.writeFile('report/total.txt', String(cents))
        ",
    )
    .await?;

let matches = sandbox.fs.glob(b"**/*.txt").await?;
let total = sandbox.fs.read_file_utf8(&matches[0]).await?;
assert_eq!(total, "4200");
```

```swift
// The script and the host share one virtual filesystem.
let sandbox = try await Sandbox.create()

// [!code highlight:6]
_ = try await sandbox.js.exec(
  """
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
  """)

let matches = try await sandbox.fs.glob("**/*.txt")
let total = try await sandbox.fs.readFile(matches[0], encoding: "utf8")
precondition(total == "4200")
```

`glob` finds `report/total.txt`, and the host reads `4200` from it. The file stays until the sandbox closes, or longer with a [store](#persistence).

**Metadata.** Each file and directory keeps Node's `Stats` fields: `mode`, `nlink`, `uid`, `gid`, `atimeMs`, `mtimeMs`, `ctimeMs` and `birthtimeMs`. The [shell](#shell), `tools.fs` and Node `fs` read the same values, so `ls -l`, `test -x` and `stat` agree.

A write stamps `mtimeMs` and `ctimeMs` from the sandbox's [clock](#clocks). A deterministic cell stamps its own clock, so a replay writes the same times. Reads leave `atimeMs` unchanged. `chown` stores the ids and enforces no ownership.

`symlink(target, path)` stores the target as bytes. Every call except `lstat`, `lutimes`, `readlink`, `unlink` and `rename` follows links, at most 40 in a row, and then fails with `loop`. Each link followed needs the read or write grant for its target too, so a link never leaves a grant or `/work`. `link(path, dest)` adds a second name for the same bytes and metadata.

A [store](#persistence) preserves private files and metadata. A [checkpoint](#manual) records the committed roots or, without a store, copies the private files. A [backend](#backends) keeps no metadata and reports defaults.

**Example: mark a script executable and link to it.**

```ts
// chmod, utimes and links change only metadata.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  files: { '/work/run.sh': 'echo hi' },
})

await sandbox.fs.chmod('run.sh', 0o755) // [!code highlight]
await sandbox.fs.utimes('run.sh', new Date(0), new Date(1_000))
await sandbox.fs.symlink('run.sh', 'latest') // [!code highlight]
const { mode, mtimeMs } = await sandbox.fs.stat('latest')
const { type } = await sandbox.fs.lstat('latest')

console.log(mode.toString(8), mtimeMs, type) // 100755 1000 symlink
```

```zig
// chmod, utimes and links change only metadata.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/run.sh", .data = "echo hi" }},
});
defer sandbox.deinit();

try sandbox.fs.chmod(.{ .path = "run.sh", .mode = 0o755 }); // [!code highlight]
try sandbox.fs.utimes(.{ .path = "run.sh", .atime_ms = 0, .mtime_ms = 1000 });
try sandbox.fs.symlink(.{ .target = "run.sh", .path = "latest" }); // [!code highlight]
const stat = try sandbox.fs.stat(.{ .path = "latest" });
const link = try sandbox.fs.lstat(.{ .path = "latest" });

std.debug.print("{o} {d} {t}\n", .{ stat.mode, stat.mtime_ms, link.type });
// 100755 1000 symlink
```

```rust
// chmod, utimes and links change only metadata.
let sandbox = Sandbox::create(
    sandbox::Create::default()
        .files(vec![("/work/run.sh".into(), b"echo hi".to_vec())]),
)?;

sandbox.fs.chmod(b"run.sh", 0o755).await?; // [!code highlight]
sandbox.fs.utimes(b"run.sh", 0.0, 1000.0).await?;
sandbox.fs.symlink(b"run.sh", b"latest").await?; // [!code highlight]
let stat = sandbox.fs.stat(b"latest").await?;
let link = sandbox.fs.lstat(b"latest").await?;

println!("{:o} {} {:?}", stat.mode, stat.mtime_ms, link.kind);
// 100755 1000 Symlink
```

```swift
// chmod, utimes and links change only metadata.
let sandbox = try await Sandbox.create(
  Create(files: [("/work/run.sh", Array("echo hi".utf8))]))

try await sandbox.fs.chmod("run.sh", mode: 0o755) // [!code highlight]
try await sandbox.fs.utimes("run.sh", atime: 0, mtime: 1)
try await sandbox.fs.symlink("run.sh", path: "latest") // [!code highlight]
let stat = try await sandbox.fs.stat("latest")
let link = try await sandbox.fs.lstat("latest")

print(String(stat.mode, radix: 8), Int(stat.mtimeMs), link.type)
// 100755 1000 symlink
```

The link reports the script's mode and time, and `lstat` describes the link itself.

> **Bounds**
>
> One virtual filesystem holds up to 16,384 entries. A file holds up to 16 MiB, and a path up to 4,096 bytes.
