# Tools

Tools decide what an agent can do inside a sandbox.

```mermaid
flowchart LR
  host["Host<br/>sandbox.market.price()"] --> handler["One handler"]
  guest["Script<br/>tools.market.price()"] --> handler
```

A tool is a named namespace of actions. The host and its scripts call an action by the same name and reach one handler, with the grants of the calling view.

|Tool|Namespace|Installed|
|---|---|---|
|[JavaScript](#javascript)|`js`|By default|
|[Filesystem](#files)|`fs`|By default|
|[Shell](#shell)|`sh`|By the application|
|[Python](#python)|`py`|By the application|
|[Network](#network)|`net`|With a transport|
|[Custom tools](#custom-tools)|Chosen|By the application|

**Example: call one action from two callers.** The host reads the unit price, and a script quotes two units.

```ts
// Register one action, then call it from the host and a script.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:1]
console.log(await sandbox.market.price()) // 21

// [!code highlight:3]
const result = await sandbox.js.exec(
  'text(2 * await tools.market.price())',
)
console.log(result.output) // [{ text: '42', type: 'text' }]
```

```zig
// Register one action, then call it from the host and a script.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer sandbox.deinit();

const answer = try sandbox.invoke(.{ .name = "market.price" }); // [!code highlight]
std.debug.print("{s}\n", .{answer.value}); // 21

// [!code highlight:4]
var result = try sandbox.js.exec(
    "text(2 * await tools.market.price())",
    .{},
);
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Register one action, then call it from the host and a script.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:2]
let price =
    sandbox.invoke("market.price", zembed::json!(null)).await?;
assert_eq!(price, zembed::json!(21));

// [!code highlight:4]
let result = sandbox
    .js
    .exec("text(2 * await tools.market.price())")
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Register one action, then call it from the host and a script.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })

let price = try await sandbox.invoke("market.price") // [!code highlight]
precondition(price == 21)

// [!code highlight:2]
let result = try await sandbox.js.exec(
  "text(2 * await tools.market.price())")
precondition(result.output == [.text("42")])
```

The host reads `21`, and the script prints the quote, `42`.

**Each entry replaces one default.** `Sandbox.create()` installs `js` and `fs`, and a `tools` entry replaces the default of the same name. The lite entry point installs only the listed tools.

**Example: store files without an interpreter.** A lite sandbox installs only the filesystem, so no JavaScript image loads.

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

**Example: add the Node library beside a custom tool.** The list configures JavaScript and adds `market`, and the default filesystem stays.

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
> A native build links one JavaScript image, chosen with `-Dlib` or Rust features. Creation fails with `unsupported` for a library the build lacks.
