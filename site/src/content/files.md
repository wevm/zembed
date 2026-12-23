# Virtual filesystem

The virtual filesystem holds a task's files in `/work`, where the host and every script read the same bytes.

```mermaid
flowchart LR
  host["Host<br/>sandbox.fs"] --> work["/work"]
  js["JavaScript<br/>tools.fs"] --> work
  shell["Shell"] --> work
  python["Python"] --> work
```

Every sandbox with the `fs` tool holds one tree, and a write from any side is visible to the others at once. No host file is reachable. A path outside `/work` fails with `denied`, and a script can catch the same error. Relative paths start at the view's `cwd`.

|Operation|Calls|
|---|---|
|Read|`readFile`, `readText`|
|Write|`writeFile`, `writeText`, `appendFile`, [`edit`](#edits)|
|Inspect|`stat`, `lstat`, `access`, `realpath`|
|Metadata and links|`chmod`, `chown`, `utimes`, `lutimes`, `symlink`, `readlink`, `link`|
|List|`readdir`, `glob`|
|Change the tree|`mkdir`, `mkdtemp`, `rename`, `copyFile`, `cp`, `rm`, `unlink`, `truncate`, and `rmdir` outside TypeScript|

**Example: write a to-do list on the host.** The host writes by a relative path and reads the absolute path back.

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

**Example: total an invoice in a script.** The script writes a total, and the host finds it with `glob`.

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

The host reads `4200` from `report/total.txt`.

**Files live in memory by default.** They last until the sandbox closes. A [store](#persistence) keeps them across owners, and a [backend](#backends) moves them to host storage.

**Metadata is shared.** Each entry keeps Node's `Stats` fields, so the [shell](#shell), `tools.fs` and Node `fs` agree. Writes stamp times from the sandbox's [clock](#environment), and `chown` stores ids without enforcing them.

**Example: mark a script executable and link to it.** The link reports its target's metadata.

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

The link reports mode `100755` and time `1000`, and `lstat` reports `symlink`.

> **Bounds**
>
> One filesystem holds up to 16,384 entries. A file holds up to 16 MiB, and a path up to 4,096 bytes. Calls follow at most 40 links in a row.
