# Node fs compatibility

The Node library lets scripts written for Node read and write the virtual filesystem.

Enable the `node` [library](#libraries). Then `require('fs')`, `node:fs` and `fs/promises` reach the host's files, in promise, synchronous and callback forms.

|Methods|Behavior|
|---|---|
|`readFile`, `writeFile`, `open`, `mkdir`, `rename`, `rm`, `stat` and the other file calls|Read and change the shared tree|
|`chmod`, `chown`, `utimes`, `lstat`, `link`, `readlink`, `symlink`|Read and change shared [metadata](#files)|
|`glob`, `opendir`, `statfs`, `watch`, `mkdtempDisposable`|Absent. Call `tools.fs.glob` instead.|

**Example: read through Node, write through the tool.** The script reads a price with `node:fs/promises` and saves a total with `tools.fs`.

```ts
// Enable the Node library, then mix Node calls with the fs tool.
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/price': '21' },
  tools: [javascript({ lib: ['node'] })],
})

// [!code highlight:5]
await runtime.js.exec(`
  import { readFile } from 'node:fs/promises'
  const price = await readFile('price', 'utf8')
  await tools.fs.writeFile('total', String(2 * Number(price)))
`)

console.log(await runtime.fs.readFile('total', 'utf8')) // 42
```

```zig
// Build with -Dlib=node, then mix Node calls with the fs tool.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/price", .data = "21" }},
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })},
});
defer runtime.deinit();

// [!code highlight:5]
var result = try runtime.js.exec(
    \\import { readFile } from 'node:fs/promises'
    \\const price = await readFile('price', 'utf8')
    \\await tools.fs.writeFile('total', String(2 * Number(price)))
, .{});
defer result.deinit();

var buf: [8]u8 = undefined;
const total = try runtime.fs.readFile(.{
    .path = "total",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{total}); // 42
```

```rust
// Enable the node feature, then mix Node calls with the fs tool.
let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![
            runtime::JavaScriptOptions {
                lib: vec![runtime::Library::Node],
                ..Default::default()
            }
            .into(),
        ])
        .files(vec![("/work/price".into(), b"21".to_vec())]),
)?;

// [!code highlight:10]
runtime
    .js
    .exec(
        "
    import { readFile } from 'node:fs/promises'
    const price = await readFile('price', 'utf8')
    await tools.fs.writeFile('total', String(2 * Number(price)))
        ",
    )
    .await?;

assert_eq!(runtime.fs.read_file(b"total", None).await?, b"42");
```

```swift
// Build with -Dlib=node, then mix Node calls with the fs tool.
let runtime = try await Runtime.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))],
    files: [("/work/price", Array("21".utf8))]))

// [!code highlight:6]
_ = try await runtime.js.exec(
  """
  import { readFile } from 'node:fs/promises'
  const price = await readFile('price', 'utf8')
  await tools.fs.writeFile('total', String(2 * Number(price)))
  """)

let total = try await runtime.fs.readFile("total")
precondition(total == Array("42".utf8))
```

The host reads `42` from `/work/total`.

**The synchronous bridge caps messages.** Each message holds at most 1 MiB.

> **Fresh globals**
>
> Each fresh run loads the adapter again, so file handles end with the run. File contents persist until the runtime closes.
