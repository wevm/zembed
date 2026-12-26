# Tools

Tools are what a runtime holds: languages, files, network and the application's own actions.

```mermaid
flowchart LR
  host["Host<br/>runtime.tool.action()"] --> handler["One handler"]
  guest["Script<br/>tools.tool.action()"] --> handler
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
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:1]
console.log(await runtime.market.price()) // 21

// [!code highlight:3]
const result = await runtime.js.exec(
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer runtime.deinit();

const answer = try runtime.invoke(.{ .name = "market.price" }); // [!code highlight]
std.debug.print("{s}\n", .{answer.value}); // 21

// [!code highlight:4]
var result = try runtime.js.exec(
    "text(2 * await tools.market.price())",
    .{},
);
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Register one action, then call it from the host and a script.
let runtime = Runtime::with_tool(
    runtime::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:2]
let price =
    runtime.invoke("market.price", zembed::json!(null)).await?;
assert_eq!(price, zembed::json!(21));

// [!code highlight:4]
let result = runtime
    .js
    .exec("text(2 * await tools.market.price())")
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Register one action, then call it from the host and a script.
let runtime = try await Runtime.with(
  tool("market").action("price") { _, _ in 21 })

let price = try await runtime.invoke("market.price") // [!code highlight]
precondition(price == 21)

// [!code highlight:2]
let result = try await runtime.js.exec(
  "text(2 * await tools.market.price())")
precondition(result.output == [.text("42")])
```

The host reads `21`, and the script prints the quote, `42`.

**Each entry replaces one default.** `Runtime.create()` installs `js` and `fs`, and a `tools` entry replaces the default of the same name. The lite entry point installs only the listed tools.

**Example: store files without an interpreter.** A lite runtime installs only the filesystem, so no JavaScript image loads.

```ts
// Install only the filesystem from the lite entry point.
import { Runtime } from 'zembed/lite'
import { fs } from 'zembed/tools'

await using runtime = await Runtime.create({ tools: [fs()] }) // [!code highlight]

await runtime.fs.writeText('todo.txt', 'ship docs')
const todo = await runtime.fs.readFile('todo.txt', 'utf8')

console.log(runtime.capabilities.languages, todo) // [] ship docs
```

```zig
// Install only the filesystem from the lite entry point.
var runtime = try sdk.Runtime.createLite(init.gpa, init.io, .{ // [!code highlight:3]
    .tools = &.{sdk.fs(.{})},
});
defer runtime.deinit();

_ = try runtime.fs.writeText(.{
    .target = .{ .path = "todo.txt" },
    .text = "ship docs",
});
var buf: [16]u8 = undefined;
const todo = try runtime.fs.readFile(.{
    .path = "todo.txt",
    .buffer = &buf,
});

std.debug.print("{d} {s}\n", .{
    runtime.capabilities.languages.len,
    todo,
});
// 0 ship docs
```

```rust
// Install only the filesystem from the lite entry point.
// [!code highlight:3]
let runtime = Runtime::create_lite(
    runtime::Create::default().tools(vec![runtime::fs()]),
)?;

runtime
    .fs
    .write_text(
        runtime::files::Target::Path("todo.txt"),
        "ship docs",
    )
    .await?;

assert!(runtime.capabilities().languages.is_empty());
assert_eq!(
    runtime.fs.read_file(b"todo.txt", None).await?,
    b"ship docs"
);
```

```swift
// Install only the filesystem from the lite entry point.
let runtime = try await Runtime.createLite(Create(tools: [fs()])) // [!code highlight]

_ = try await runtime.fs.writeText("todo.txt", "ship docs")

let languages = try runtime.capabilities().languages
let todo = try await runtime.fs.readFile("todo.txt")
precondition(languages.isEmpty && todo == Array("ship docs".utf8))
```

The runtime lists no languages and reads back `ship docs`.

**Example: add the Node library beside a custom tool.** The list configures JavaScript and adds `market`, and the default filesystem stays.

```ts
// Replace the default JavaScript and add a custom tool.
import { Runtime } from 'zembed'
import { javascript, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    javascript({ lib: ['node'] }), // [!code highlight:2]
    tool({ name: 'market', actions: { price: () => 21 } }),
  ],
})

await runtime.js.exec(`
  const price = await tools.market.price()
  require('node:fs').writeFileSync('price.txt', String(price))
`)

console.log(await runtime.fs.readFile('price.txt', 'utf8')) // 21
```

```zig
// Replace the default JavaScript and add a custom tool.
// Build with -Dlib=node.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.node} }), // [!code highlight:5]
        sdk.tool(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .run = Market.price }},
        }),
    },
});
defer runtime.deinit();

var run = try runtime.js.exec(
    \\const price = await tools.market.price()
    \\require('node:fs').writeFileSync('price.txt', String(price))
, .{});
defer run.deinit();

var buf: [8]u8 = undefined;
const price = try runtime.fs.readFile(.{
    .path = "price.txt",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{price}); // 21
```

```rust
// Replace the default JavaScript and add a custom tool.
// Enable the node feature.
let runtime =
    Runtime::create(runtime::Create::default().tools(vec![
        // [!code highlight:9]
        runtime::JavaScriptOptions {
            lib: vec![runtime::Library::Node],
            ..Default::default()
        }
        .into(),
        runtime::tool("market")
            .action("price", |_, _: zembed::Value| async {
                Ok(zembed::json!(21))
            }),
    ]))?;

runtime
    .js
    .exec(
        "
    const price = await tools.market.price()
    require('node:fs').writeFileSync('price.txt', String(price))
",
    )
    .await?;

assert_eq!(runtime.fs.read_file(b"price.txt", None).await?, b"21");
```

```swift
// Replace the default JavaScript and add a custom tool.
// Build the xcframework with -Dlib=node.
let runtime = try await Runtime.create(
  Create(tools: [
    // [!code highlight:2]
    javascript(JavaScriptOptions(lib: [.node])),
    tool("market").action("price") { _, _ in 21 },
  ]))

_ = try await runtime.js.exec(
  """
  const price = await tools.market.price()
  require('node:fs').writeFileSync('price.txt', String(price))
  """)

let price = try await runtime.fs.readFile("price.txt")
precondition(price == Array("21".utf8))
```

The host reads `21` from the file the script wrote.

> **Native libraries**
>
> A native build links one JavaScript image, chosen with `-Dlib` or Rust features. Creation fails with `unsupported` for a library the build lacks.
