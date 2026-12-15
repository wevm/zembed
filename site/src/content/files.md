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

**Example: write and read text on the host.** The host creates a file by a relative path, reads it back as text and resolves its absolute path.

```ts
// Relative paths start in /work.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

await sandbox.fs.writeText('price.txt', '21') // [!code highlight]
const { text } = await sandbox.fs.readText('price.txt')
const path = await sandbox.fs.realpath('price.txt')

console.log(text, path)
```

```zig
// Relative paths start in /work.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
var buf: [64]u8 = undefined;

// [!code highlight:4]
_ = try sandbox.fs.writeText(.{
    .target = .{ .path = "price.txt" },
    .text = "21",
});
const price = try sandbox.fs.readText(.{
    .path = "price.txt",
    .buffer = &buf,
});
const path = try sandbox.fs.realpath(.{ .path = "price.txt" });

std.debug.print("{s} {s}\n", .{ price.text, path });
```

```rust
// Relative paths start in /work.
let sandbox = Sandbox::new()?;
let target = sandbox::files::Target::Path("price.txt");

sandbox.fs.write_text(target, "21")?; // [!code highlight]
let price = sandbox.fs.read_text("price.txt", None)?;
let path = sandbox.fs.realpath(b"price.txt")?;

assert_eq!(price.text, "21");
assert_eq!(path, b"/work/price.txt");
```

The host reads `21` from `/work/price.txt`.

**Example: save a file in a script.** The script creates a directory and writes a total. The host finds the file with `glob` and reads it.

```ts
// The script and the host share one virtual filesystem.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:4]
await sandbox.js.exec(`
  await sandbox.fs.mkdir('report')
  await sandbox.fs.writeFile('report/total.txt', String(2 * 21))
`)

const names = await sandbox.fs.glob('**/*.txt')
const total = await sandbox.fs.readFile('report/total.txt', 'utf8')
console.log(names, total)
```

```zig
// The script and the host share one virtual filesystem.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();

// [!code highlight:4]
var run = try sandbox.js.exec(
    \\await sandbox.fs.mkdir('report')
    \\await sandbox.fs.writeFile('report/total.txt', String(2 * 21))
, .{});
defer run.deinit();

var names: [64]u8 = undefined;
var matches = try sandbox.fs.glob(.{
    .path = "**/*.txt",
    .buffer = &names,
});
var buf: [8]u8 = undefined;
const total = try sandbox.fs.readFile(.{
    .path = "report/total.txt",
    .buffer = &buf,
});
std.debug.print("{s} {s}\n", .{ matches.next().?, total });
```

```rust
// The script and the host share one virtual filesystem.
let sandbox = Sandbox::new()?;

// [!code highlight:5]
let source = "
    await sandbox.fs.mkdir('report')
    await sandbox.fs.writeFile('report/total.txt', String(2 * 21))
";
sandbox.js.exec(source).await?;

let names = sandbox.fs.glob(b"**/*.txt")?;
let total = sandbox.fs.read_file(b"report/total.txt", None)?;
assert_eq!(names, [b"report/total.txt"]);
assert_eq!(total, b"42");
```

`glob` returns `report/total.txt`, and the host reads `42`. The file stays until the sandbox closes, or longer with a [store](#persistence).

> **Bounds**
>
> One virtual filesystem holds up to 16,384 entries. A file holds up to 16 MiB, and a path up to 4,096 bytes.
