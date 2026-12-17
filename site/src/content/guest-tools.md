# Call tools from code

A script calls the same tools as the host, which lets an agent chain several actions in one run. Only the result the script prints returns to the model.

Guest code reaches every granted tool under the global `tools`, as in `tools.market.price()` or `tools.fs.readText(path)`. No tool name becomes a global, so a tool called `fs` or `js` never clashes with a library or a variable.

Each namespace is also callable. A flat call such as `tools.exec_command(input)` creates one call named `exec_command`, beside qualified calls such as `tools.market.price()`. A [manual cell](#manual) receives it as a pending call for the host to settle. Automatic runs route only qualified `tool.action` names.

`tools.js.exec(source, options)` starts a child script and returns its result as JSON. The child starts with fresh globals and inherits the caller's tools.

Its `tools` option keeps a subset, and it cannot add a tool the caller lacks. Its `context` option attaches JSON that the child reads as [`cell.context`](#inputs). Its `bytes` option copies each `Uint8Array` into a [handle](#bytes) of the child. The child's [messages](#messages) reach the host in order. Every child shares the caller's [limits](#limits) and call tree. A tree that passes 256 action calls or 16 levels reports `limited` with limit `operations`.

A child's output belongs to its caller, which decides what to print. Files the child writes stay in the [virtual filesystem](#files), and a failed child does not roll back its writes.

A call to a tool the run lacks stops a fresh run with status `denied`. The result names the refused call in `tool` and keeps the output printed before it. A session turn rejects the same call inside the guest instead.

A file call outside the permission roots is different. It throws an error the script can catch, and the run continues. The message reads `Tool failed` in TypeScript and `Denied` in Zig and Rust.

**Example: share a file between a parent and a child.** The child saves a unit price in `/work`, and the parent reads it to quote two units.

```ts
// Run a child script, then read the file it wrote.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:6]
const result = await sandbox.js.exec(`
  const child = 'await tools.fs.writeFile("price.txt", "21")'
  await tools.js.exec(child)
  const price = await tools.fs.readFile('price.txt', 'utf8')
  text(2 * Number(price))
`)
console.log(result.output) // [{ text: '42', type: 'text' }]
```

```zig
// Run a child script, then read the file it wrote.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();

// [!code highlight:6]
var result = try sandbox.js.exec(
    \\const child = 'await tools.fs.writeFile("price.txt", "21")'
    \\await tools.js.exec(child)
    \\const price = await tools.fs.readFile('price.txt', 'utf8')
    \\text(2 * Number(price))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Run a child script, then read the file it wrote.
let sandbox = Sandbox::new()?;

// [!code highlight:11]
let result = sandbox
    .js
    .exec(
        r#"
    const child = 'await tools.fs.writeFile("price.txt", "21")'
    await tools.js.exec(child)
    const price = await tools.fs.readFile('price.txt', 'utf8')
    text(2 * Number(price))
"#,
    )
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Run a child script, then read the file it wrote.
let sandbox = try await Sandbox.create()

// [!code highlight:7]
let result = try await sandbox.js.exec(
  """
  const child = 'await tools.fs.writeFile("price.txt", "21")'
  await tools.js.exec(child)
  const price = await tools.fs.readFile('price.txt', 'utf8')
  text(2 * Number(price))
  """)
precondition(result.output == [.text("42")])
```

The parent prints `42`. The child printed nothing, so only the total crosses back to the host.

**Example: refuse a call outside the grants.** The run keeps only `js`, so the script prints `start` and then calls `market` outside its grants.

```ts
// Keep only JavaScript for this run, then call the market tool.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:4]
const result = await sandbox.js.exec(
  "text('start'); text(await tools.market.price())",
  { tools: ['js'] },
)

if (result.status === 'denied')
  console.log(result.tool, result.output)
// market.price [{ text: 'start', type: 'text' }]
```

```zig
// Keep only JavaScript for this run, then call the market tool.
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
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Denied, sandbox.js.exec(
    "text('start'); text(await tools.market.price())",
    .{
        .tools = &.{"js"}, // [!code highlight]
        .diagnostics = &diag,
    },
));
std.debug.print("{s} {s}\n", .{ diag.tool.?, diag.output[0].text });
// market.price start
```

```rust
// Keep only JavaScript for this run, then call the market tool.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:7]
let result = sandbox
    .js
    .exec_with(
        "text('start'); text(await tools.market.price())",
        sandbox::Exec::default().tools(vec!["js".into()]),
    )
    .await;

assert_eq!(
    result,
    Err(zembed::RunError::Denied {
        tool: "market.price".into(),
        output: vec![zembed::Output::Text("start".into())],
        stored: Box::default(),
    })
);
```

```swift
// Keep only JavaScript for this run, then call the market tool.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })

do {
  // [!code highlight:3]
  _ = try await sandbox.js.exec(
    "text('start'); text(await tools.market.price())",
    Exec(tools: ["js"]))
} catch let RunError.denied(tool, output, _, _) {
  precondition(tool == "market.price")
  precondition(output == [.text("start")])
}
```

The run stops at `market.price` and reports it as the refused call. The output keeps `start`.

> **Imports**
>
> A script can also import granted tools from `'zembed'`, as [Import tools as modules](#imports) shows. Both forms reach the same objects.
