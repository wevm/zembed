# Virtual filesystem

The virtual filesystem holds a task's files in `/work`, where the host and every script read the same bytes.

```mermaid
flowchart LR
  host["Host<br/>runtime.fs"] --> work["/work"]
  js["JavaScript<br/>tools.fs"] --> work
  shell["Shell"] --> work
  python["Python"] --> work
```

Every runtime with the `fs` tool holds one tree, and a write from any side is visible to the others at once. No host file is reachable. A path outside `/work` fails with `denied`, and a script can catch the same error. Relative paths start at the view's `cwd`.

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
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

await runtime.fs.writeText('todo.txt', 'ship v2') // [!code highlight]
const { text } = await runtime.fs.readText('todo.txt')
const path = await runtime.fs.realpath('todo.txt') // [!code highlight]

console.log(text, path) // ship v2 /work/todo.txt
```

```zig
// Relative paths start in /work.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
defer runtime.deinit();
var buffer: [64]u8 = undefined;

// [!code highlight:4]
_ = try runtime.fs.writeText(.{
    .target = .{ .path = "todo.txt" },
    .text = "ship v2",
});
const todo = try runtime.fs.readText(.{
    .path = "todo.txt",
    .buffer = &buffer,
});
const path = try runtime.fs.realpath(.{ .path = "todo.txt" }); // [!code highlight]

std.debug.print("{s} {s}\n", .{ todo.text, path });
// ship v2 /work/todo.txt
```

```rust
// Relative paths start in /work.
let runtime = Runtime::new()?;

// [!code highlight:4]
runtime
    .fs
    .write_text(runtime::files::Target::Path("todo.txt"), "ship v2")
    .await?;
let todo = runtime.fs.read_text("todo.txt", None).await?;
let path = runtime.fs.realpath(b"todo.txt").await?; // [!code highlight]

println!("{} {}", todo.text, String::from_utf8_lossy(&path));
// ship v2 /work/todo.txt
```

```swift
// Relative paths start in /work.
let runtime = try await Runtime.create()

_ = try await runtime.fs.writeText("todo.txt", "ship v2") // [!code highlight]
let todo = try await runtime.fs.readText("todo.txt")
let path = try await runtime.fs.realpath("todo.txt") // [!code highlight]

print(todo.text, path) // ship v2 /work/todo.txt
```

The host reads `ship v2` back from `/work/todo.txt`.

**Example: total an invoice in a script.** The script writes a total, and the host finds it with `glob`.

```ts
// The script and the host share one virtual filesystem.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// [!code highlight:5]
await runtime.js.exec(`
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
`)

const [match] = await runtime.fs.glob('**/*.txt')
console.log(await runtime.fs.readFile(match!, 'utf8')) // 4200
```

```zig
// The script and the host share one virtual filesystem.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
defer runtime.deinit();

// [!code highlight:5]
var run = try runtime.js.exec(
    \\await tools.fs.mkdir('report')
    \\const cents = 1999 + 2201
    \\await tools.fs.writeFile('report/total.txt', String(cents))
, .{});
defer run.deinit();

var names: [64]u8 = undefined;
var matches = try runtime.fs.glob(.{
    .path = "**/*.txt",
    .buffer = &names,
});
var buffer: [8]u8 = undefined;
const total = try runtime.fs.readFile(.{
    .path = matches.next().?,
    .buffer = &buffer,
});
std.debug.print("{s}\n", .{total}); // 4200
```

```rust
// The script and the host share one virtual filesystem.
let runtime = Runtime::new()?;

// [!code highlight:10]
runtime
    .js
    .exec(
        "
    await tools.fs.mkdir('report')
    const cents = 1999 + 2201
    await tools.fs.writeFile('report/total.txt', String(cents))
        ",
    )
    .await?;

let matches = runtime.fs.glob(b"**/*.txt").await?;
let total = runtime.fs.read_file_utf8(&matches[0]).await?;
assert_eq!(total, "4200");
```

```swift
// The script and the host share one virtual filesystem.
let runtime = try await Runtime.create()

// [!code highlight:6]
_ = try await runtime.js.exec(
  """
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
  """)

let matches = try await runtime.fs.glob("**/*.txt")
let total = try await runtime.fs.readFile(matches[0], encoding: "utf8")
precondition(total == "4200")
```

The host reads `4200` from `report/total.txt`.

**Files live in memory by default.** They last until the runtime closes. A [store](#persistence) keeps them across owners, and a [backend](#backends) moves them to host storage.

**Metadata is shared.** Each entry keeps Node's `Stats` fields, so the [shell](#shell), `tools.fs` and Node `fs` agree. Writes stamp times from the runtime's [clock](#environment), and `chown` stores ids without enforcing them.

**Example: mark a script executable and link to it.** The link reports its target's metadata.

```ts
// chmod, utimes and links change only metadata.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create({
  files: { '/work/run.sh': 'echo hi' },
})

await runtime.fs.chmod('run.sh', 0o755) // [!code highlight]
await runtime.fs.utimes('run.sh', new Date(0), new Date(1_000))
await runtime.fs.symlink('run.sh', 'latest') // [!code highlight]
const { mode, mtimeMs } = await runtime.fs.stat('latest')
const { type } = await runtime.fs.lstat('latest')

console.log(mode.toString(8), mtimeMs, type) // 100755 1000 symlink
```

```zig
// chmod, utimes and links change only metadata.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/run.sh", .data = "echo hi" }},
});
defer runtime.deinit();

try runtime.fs.chmod(.{ .path = "run.sh", .mode = 0o755 }); // [!code highlight]
try runtime.fs.utimes(.{ .path = "run.sh", .atime_ms = 0, .mtime_ms = 1000 });
try runtime.fs.symlink(.{ .target = "run.sh", .path = "latest" }); // [!code highlight]
const stat = try runtime.fs.stat(.{ .path = "latest" });
const link = try runtime.fs.lstat(.{ .path = "latest" });

std.debug.print("{o} {d} {t}\n", .{ stat.mode, stat.mtime_ms, link.type });
// 100755 1000 symlink
```

```rust
// chmod, utimes and links change only metadata.
let runtime = Runtime::create(
    runtime::Create::default()
        .files(vec![("/work/run.sh".into(), b"echo hi".to_vec())]),
)?;

runtime.fs.chmod(b"run.sh", 0o755).await?; // [!code highlight]
runtime.fs.utimes(b"run.sh", 0.0, 1000.0).await?;
runtime.fs.symlink(b"run.sh", b"latest").await?; // [!code highlight]
let stat = runtime.fs.stat(b"latest").await?;
let link = runtime.fs.lstat(b"latest").await?;

println!("{:o} {} {:?}", stat.mode, stat.mtime_ms, link.kind);
// 100755 1000 Symlink
```

```swift
// chmod, utimes and links change only metadata.
let runtime = try await Runtime.create(
  Create(files: [("/work/run.sh", Array("echo hi".utf8))]))

try await runtime.fs.chmod("run.sh", mode: 0o755) // [!code highlight]
try await runtime.fs.utimes("run.sh", atime: 0, mtime: 1)
try await runtime.fs.symlink("run.sh", path: "latest") // [!code highlight]
let stat = try await runtime.fs.stat("latest")
let link = try await runtime.fs.lstat("latest")

print(String(stat.mode, radix: 8), Int(stat.mtimeMs), link.type)
// 100755 1000 symlink
```

The link reports mode `100755` and time `1000`, and `lstat` reports `symlink`.

> **Bounds**
>
> One filesystem holds up to 16,384 entries. A file holds up to 16 MiB, and a path up to 4,096 bytes. Calls follow at most 40 links in a row.
