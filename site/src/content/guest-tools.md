# Call tools from code

A script calls the same tools as the host, so an agent chains several actions in one run.

```mermaid
sequenceDiagram
  participant M as Model
  participant S as Script
  participant T as Tools
  M->>S: code
  S->>T: first call
  T-->>S: result
  S->>T: second call
  T-->>S: result
  S-->>M: printed text
```

Guest code reaches each granted tool under the global `tools`, or imports it from `'zembed'`. No tool name becomes a global, except `search` from [`search()`](#custom-tools), which `tools.search` also calls. `tools.js.exec(source)` starts a child script with fresh globals and the caller's tools, limits and call tree.

**Example: share a file between a parent and a child.** The child saves a unit price, and the parent quotes two units.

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

**Example: import a custom tool and the filesystem.** The script saves the market price to a file and reads it back.

```ts
// Import the granted tools by name in a script.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:6]
const result = await sandbox.js.exec(`
  import { fs, market } from 'zembed'
  await fs.writeFile('price.txt', String(await market.price()))
  const price = await fs.readFile('price.txt', 'utf8')
  text([market === tools.market, price])
`)
console.log(result.output)
// [{ text: '[true,"21"]', type: 'text' }]
```

```zig
// Import the granted tools by name in a script.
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

// [!code highlight:6]
var result = try sandbox.js.exec(
    \\import { fs, market } from 'zembed'
    \\await fs.writeFile('price.txt', String(await market.price()))
    \\const price = await fs.readFile('price.txt', 'utf8')
    \\text([market === tools.market, price])
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // [true,"21"]
```

```rust
// Import the granted tools by name in a script.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:11]
let result = sandbox
    .js
    .exec(
        "
    import { fs, market } from 'zembed'
    await fs.writeFile('price.txt', String(await market.price()))
    const price = await fs.readFile('price.txt', 'utf8')
    text([market === tools.market, price])
",
    )
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text(r#"[true,"21"]"#.into())]
);
```

```swift
// Import the granted tools by name in a script.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })

// [!code highlight:7]
let result = try await sandbox.js.exec(
  """
  import { fs, market } from 'zembed'
  await fs.writeFile('price.txt', String(await market.price()))
  const price = await fs.readFile('price.txt', 'utf8')
  text([market === tools.market, price])
  """)
precondition(result.output == [.text(#"[true,"21"]"#)])
```

The script prints `[true,"21"]`, since the import and the global name the same tool.

**Example: refuse a call outside the grants.** The run keeps only `js`, so its call to `market` stops it after it prints `start`.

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

The run reports `market.price` as the refused call, and the output keeps `start`.

**Imports follow the grants.** A static import of a tool outside the grants fails before the script starts, with status `failed`.

**A promise in an input settles first.** A call waits for each promise in its input's arrays and plain objects, so `tools.market.quote({ units: tools.cart.count() })` sends the count, not `{}`. A rejected promise rejects the call before the tool runs. A synchronous tool throws a `TypeError` instead, since it cannot wait.

**A child's writes stay.** Files a child writes stay in the [virtual filesystem](#files), and a failed child does not roll them back.

> **Refused files**
>
> A file call outside the permission roots throws an error the script can catch, and the run continues.
