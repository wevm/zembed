# Install tools

The `tools` list at creation decides which namespaces a sandbox holds. A harness keeps the defaults, replaces one of them, or installs an exact list for a narrow task.

`Sandbox.create()` installs JavaScript (`js`) and the [virtual filesystem](#files) (`fs`). Each entry in `tools` replaces the default with the same name and keeps the other default. A list with only `javascript({ lib: ['node'] })` therefore keeps `fs`, and a list with only a custom tool keeps both built-ins.

Rust `Sandbox::with_tool` and Swift `Sandbox.with` register one tool and keep the other defaults. Zig, Rust and Swift pass the same list as `tools` on `Create`.

The lite entry point installs only the listed tools. Use `Sandbox.create` from `zembed/lite`, Zig `Sandbox.createLite`, Rust `Sandbox::create_lite` or Swift `Sandbox.createLite`. An empty lite list grants neither files nor JavaScript. Seeding `files` without `fs` fails creation with `unsupported`.

|Call|Installs|
|---|---|
|`Sandbox.create()`|`js` and `fs`|
|`Sandbox.create({ tools: [market] })`|`js`, `fs` and `market`|
|`Sandbox.create({ tools: [javascript({ lib: ['node'] })] })`|`js` with the Node library, and `fs`|
|Lite `Sandbox.create({ tools: [fs()] })`|`fs` only|
|Lite `Sandbox.create()`|Nothing|

`capabilities.tools` lists only the custom tools. The sandbox in the second example below reports `['market']`, with the working directory `/work`.

Each tool registers once. A duplicate name fails creation with `unsupported`. A custom name is an identifier such as `market`. It cannot be `js`, `fs`, `scope`, `close`, `capabilities`, `id`, `invoke` or `revoke`, and it needs at least one action.

A view keeps a subset by name, as in `scope({ tools: ['js', 'market'] })`. A single run narrows the same way with `js.exec(source, { tools })`. An empty list disables every tool, and a name outside the view fails with `denied`. The TypeScript SDK rejects a leftover `programs` option with `unsupported`.

**Example: store files without an interpreter.** A lite sandbox installs only the filesystem, so the host saves a to-do list and no JavaScript image loads.

```ts
// Install only the filesystem from the lite entry point.
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [fs()] }) // [!code highlight]

await sandbox.fs.writeText('todo.txt', 'ship docs')
const todo = await sandbox.fs.readFile('todo.txt', 'utf8')

console.log(sandbox.capabilities.languages, todo) // [] ship docs
```

```zig
// Install only the filesystem from the lite entry point.
var sandbox = try sdk.Sandbox.createLite(init.gpa, init.io, .{ // [!code highlight:3]
    .tools = &.{sdk.fs(.{})},
});
defer sandbox.deinit();

_ = try sandbox.fs.writeText(.{
    .target = .{ .path = "todo.txt" },
    .text = "ship docs",
});
var buf: [16]u8 = undefined;
const todo = try sandbox.fs.readFile(.{
    .path = "todo.txt",
    .buffer = &buf,
});

std.debug.print("{d} {s}\n", .{
    sandbox.capabilities.languages.len,
    todo,
});
// 0 ship docs
```

```rust
// Install only the filesystem from the lite entry point.
// [!code highlight:3]
let sandbox = Sandbox::create_lite(
    sandbox::Create::default().tools(vec![sandbox::fs()]),
)?;

sandbox
    .fs
    .write_text(
        sandbox::files::Target::Path("todo.txt"),
        "ship docs",
    )
    .await?;

assert!(sandbox.capabilities().languages.is_empty());
assert_eq!(
    sandbox.fs.read_file(b"todo.txt", None).await?,
    b"ship docs"
);
```

```swift
// Install only the filesystem from the lite entry point.
let sandbox = try await Sandbox.createLite(Create(tools: [fs()])) // [!code highlight]

_ = try await sandbox.fs.writeText("todo.txt", "ship docs")

let languages = try sandbox.capabilities().languages
let todo = try await sandbox.fs.readFile("todo.txt")
precondition(languages.isEmpty && todo == Array("ship docs".utf8))
```

The sandbox lists no languages and reads back `ship docs`.

**Example: add the Node library beside a custom tool.** The list configures JavaScript and adds `market`, while the default filesystem stays for the script's write.

```ts
// Replace the default JavaScript and add a custom tool.
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    javascript({ lib: ['node'] }), // [!code highlight:2]
    tool({ name: 'market', actions: { price: () => 21 } }),
  ],
})

await sandbox.js.exec(`
  const price = await tools.market.price()
  require('node:fs').writeFileSync('price.txt', String(price))
`)

console.log(await sandbox.fs.readFile('price.txt', 'utf8')) // 21
```

```zig
// Replace the default JavaScript and add a custom tool.
// Build with -Dlib=node.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.node} }), // [!code highlight:5]
        sdk.tool(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .run = Market.price }},
        }),
    },
});
defer sandbox.deinit();

var run = try sandbox.js.exec(
    \\const price = await tools.market.price()
    \\require('node:fs').writeFileSync('price.txt', String(price))
, .{});
defer run.deinit();

var buf: [8]u8 = undefined;
const price = try sandbox.fs.readFile(.{
    .path = "price.txt",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{price}); // 21
```

```rust
// Replace the default JavaScript and add a custom tool.
// Enable the node feature.
let sandbox =
    Sandbox::create(sandbox::Create::default().tools(vec![
        // [!code highlight:9]
        sandbox::JavaScriptOptions {
            lib: vec![sandbox::Library::Node],
            ..Default::default()
        }
        .into(),
        sandbox::tool("market")
            .action("price", |_, _: zembed::Value| async {
                Ok(zembed::json!(21))
            }),
    ]))?;

sandbox
    .js
    .exec(
        "
    const price = await tools.market.price()
    require('node:fs').writeFileSync('price.txt', String(price))
",
    )
    .await?;

assert_eq!(sandbox.fs.read_file(b"price.txt", None).await?, b"21");
```

```swift
// Replace the default JavaScript and add a custom tool.
// Build the xcframework with -Dlib=node.
let sandbox = try await Sandbox.create(
  Create(tools: [
    // [!code highlight:2]
    javascript(JavaScriptOptions(lib: [.node])),
    tool("market").action("price") { _, _ in 21 },
  ]))

_ = try await sandbox.js.exec(
  """
  const price = await tools.market.price()
  require('node:fs').writeFileSync('price.txt', String(price))
  """)

let price = try await sandbox.fs.readFile("price.txt")
precondition(price == Array("21".utf8))
```

The host reads `21` from the file the script wrote.

> **Native libraries**
>
> A native build links one JavaScript image. Zig and the Swift xcframework select it with `-Dlib`, and Rust with the `web`, `node` and `intl` features. Creation fails with `unsupported` for a library the build lacks.
