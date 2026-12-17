# Node fs compatibility

The Node library lets scripts written for Node read and write the virtual filesystem. A harness can run model code that imports `node:fs` without rewriting it for `tools.fs`.

Enable the library with `javascript({ lib: ['node'] })` in TypeScript, `-Dlib=node` in Zig and Swift or the `node` feature in Rust. One adapter then serves `require('fs')`, static imports and dynamic imports, with or without the `node:` prefix. `fs`, `fs/promises` and the callback API all reach the files that the host and `tools.fs` see.

The table compares the promise methods with [Node 26.13.1](https://nodejs.org/download/release/v26.13.1/docs/api/fs.html). The synchronous and callback forms of each method behave the same way.

|`fs/promises` methods|Behavior on the virtual filesystem|
|---|---|
|`access`, `appendFile`, `copyFile`, `cp`, `mkdir`, `mkdtemp`, `open`, `readFile`, `readdir`, `realpath`, `rename`, `rm`, `rmdir`, `stat`, `truncate`, `unlink`, `writeFile`|Read and change the shared files and directories. A handle from `open` belongs to the run that opened it. The synchronous bridge limits each message to 1 MiB.|
|`chmod`, `chown`, `utimes`, `lutimes`, `lstat`, `link`, `readlink`, `symlink`|Read and change the [metadata](#files) that the host and the shell see. A loop of links reports `ELOOP`, and `readlink` on a file reports `EINVAL`.|
|`lchmod`, `lchown`|Follow the link and change its target. `lutimes` sets the times of the link itself.|
|`glob`, `opendir`, `statfs`, `watch`, `mkdtempDisposable`|Absent. Call `tools.fs.glob` for pattern matches.|

Paths follow the [virtual filesystem](#files) rules. Relative paths start at `cwd`. With a TypeScript [store](#persistence), a [manual cell](#manual) waits for writes to commit at `next()`. A deterministic replay reads the original answers without repeating the writes.

**Example: read through Node, write through the tool.** The host seeds a price. The script reads it with `node:fs/promises` and saves a total with `tools.fs`.

```ts
// Enable the Node library, then mix Node calls with the fs tool.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/price': '21' },
  tools: [javascript({ lib: ['node'] })],
})

// [!code highlight:5]
await sandbox.js.exec(`
  import { readFile } from 'node:fs/promises'
  const price = await readFile('price', 'utf8')
  await tools.fs.writeFile('total', String(2 * Number(price)))
`)

console.log(await sandbox.fs.readFile('total', 'utf8')) // 42
```

```zig
// Build with -Dlib=node, then mix Node calls with the fs tool.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/price", .data = "21" }},
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })},
});
defer sandbox.deinit();

// [!code highlight:5]
var result = try sandbox.js.exec(
    \\import { readFile } from 'node:fs/promises'
    \\const price = await readFile('price', 'utf8')
    \\await tools.fs.writeFile('total', String(2 * Number(price)))
, .{});
defer result.deinit();

var buf: [8]u8 = undefined;
const total = try sandbox.fs.readFile(.{
    .path = "total",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{total}); // 42
```

```rust
// Enable the node feature, then mix Node calls with the fs tool.
let sandbox = Sandbox::create(
    sandbox::Create::default()
        .tools(vec![
            sandbox::JavaScriptOptions {
                lib: vec![sandbox::Library::Node],
                ..Default::default()
            }
            .into(),
        ])
        .files(vec![("/work/price".into(), b"21".to_vec())]),
)?;

// [!code highlight:10]
sandbox
    .js
    .exec(
        "
    import { readFile } from 'node:fs/promises'
    const price = await readFile('price', 'utf8')
    await tools.fs.writeFile('total', String(2 * Number(price)))
        ",
    )
    .await?;

assert_eq!(sandbox.fs.read_file(b"total", None).await?, b"42");
```

```swift
// Build with -Dlib=node, then mix Node calls with the fs tool.
let sandbox = try await Sandbox.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))],
    files: [("/work/price", Array("21".utf8))]))

// [!code highlight:6]
_ = try await sandbox.js.exec(
  """
  import { readFile } from 'node:fs/promises'
  const price = await readFile('price', 'utf8')
  await tools.fs.writeFile('total', String(2 * Number(price)))
  """)

let total = try await sandbox.fs.readFile("total")
precondition(total == Array("42".utf8))
```

The host reads `42` from `/work/total`.

> **Fresh globals**
>
> Each fresh run loads the adapter again, so file handles end with the run. File contents and metadata persist in the virtual filesystem until the sandbox closes.
