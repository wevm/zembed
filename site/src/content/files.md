# Virtual filesystem

The virtual filesystem holds the files a task works on, which the application and its scripts share. A harness can seed inputs, let an agent edit them in a script, and read the results without an interpreter.

Every sandbox with the `fs` tool holds one virtual filesystem, starting in `/work`. The host reaches it through `sandbox.fs`. Scripts reach the same files through `sandbox.fs` and, with the Node library, through `node:fs`, `fs/promises` and `require('fs')`. A write from any of them is visible to the others at once.

No host file is reachable. Every path resolves under `/work`, and a host call outside it fails with `denied`. In a script, the same call throws an error the script can catch.

Relative paths start at the view's `cwd`, which defaults to `/work`. A [scope](#scopes) can move `cwd` and narrow the read and write roots.

The host API needs no interpreter, so a lite sandbox with only `fs()` edits files without loading JavaScript. Seed initial files with `files` at creation, keyed by absolute paths under `/work`. Missing parent directories appear with them.

By default the files live in an in-memory tree that the sandbox owns, and they last until it closes. A [store](#persistence) keeps that tree across owners. A [backend](#backends) replaces the tree with host storage, such as a project directory.

|Operation|TypeScript|Zig|Rust|
|---|---|---|---|
|Read bytes|`readFile(path)`|`readFile(.{ .path, .buffer })`|`read_file(path, range)`|
|Read text lines|`readText(path)`|`readText(.{ .path, .buffer })`|`read_text(path, lines)`|
|Write bytes|`writeFile(path, data)`|`writeFile(.{ .path, .data })`|`write_file(path, data, mode)`|
|Create or replace text|`writeText(path or file, text)`|`writeText(.{ .target, .text })`|`write_text(target, text)`|
|Append|`appendFile(path, data)`|`appendFile(.{ .path, .data })`|`append_file(path, data)`|
|[Guarded edit](#edits)|`edit(file, { oldText, newText })`|`edit(.{ .file, .old_text, .new_text })`|`edit(file, old, new, all)`|
|Inspect|`stat`, `access`, `realpath`|`stat`, `access`, `realpath`|`stat`, `access`, `realpath`|
|List|`readdir`, `glob`|`readdir`, `readdirWithFileTypes`, `glob`|`readdir`, `readdir_with_file_types`, `glob`|
|Change the tree|`mkdir`, `mkdtemp`, `rename`, `copyFile`, `cp`, `rm`, `unlink`, `truncate`|The same, plus `rmdir`|The same in snake case, plus `rmdir`|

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
sandbox.fs.write_text(
    sandbox::files::Target::Path("todo.txt"),
    "ship v2",
)?;
let todo = sandbox.fs.read_text("todo.txt", None)?;
let path = sandbox.fs.realpath(b"todo.txt")?; // [!code highlight]

println!("{} {}", todo.text, String::from_utf8_lossy(&path));
// ship v2 /work/todo.txt
```

The host reads `ship v2` back from `/work/todo.txt`.

**Example: total an invoice in a script.** The script writes the total to a new directory. The host finds the file with `glob` and reads the match.

```ts
// The script and the host share one virtual filesystem.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:5]
await sandbox.js.exec(`
  await sandbox.fs.mkdir('report')
  const cents = 1999 + 2201
  await sandbox.fs.writeFile('report/total.txt', String(cents))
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
    \\await sandbox.fs.mkdir('report')
    \\const cents = 1999 + 2201
    \\await sandbox.fs.writeFile('report/total.txt', String(cents))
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
    await sandbox.fs.mkdir('report')
    const cents = 1999 + 2201
    await sandbox.fs.writeFile('report/total.txt', String(cents))
        ",
    )
    .await?;

let matches = sandbox.fs.glob(b"**/*.txt")?;
let total = sandbox.fs.read_file_utf8(&matches[0])?;
assert_eq!(total, "4200");
```

`glob` finds `report/total.txt`, and the host reads `4200` from it. The file stays until the sandbox closes, or longer with a [store](#persistence).

> **Bounds**
>
> One virtual filesystem holds up to 16,384 entries. A file holds up to 16 MiB, and a path up to 4,096 bytes.
