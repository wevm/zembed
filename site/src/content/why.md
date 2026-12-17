# Why Zembed

An agent works best when it writes code. One script can call several actions, filter their results and return only what the model needs. Zembed lets a harness run that code without giving the agent a machine.

**The agent writes the code, and the harness decides what it reaches.** A script calls only the [tools](#tools) the harness installs. [Permissions](#permissions) grant files, environment variables and hosts. A [view](#scopes) narrows them for one task.

**The sandbox runs inside the application.** The TypeScript SDK runs it on WebAssembly. The Zig, Rust and Swift SDKs run it natively. The harness creates and closes it like any other object, with no process or service to manage.

**Limits hold whatever the code does.** [Fuel and heap ceilings](#limits) stop a runaway loop or allocation. The harness can [cancel](#cancellation) a run from outside at any time.

**Work resumes without running a tool twice.** A [snapshot](#snapshots) keeps a suspended computation as bytes. Another process can restore it and answer the call it waited on.

**Example: return only the total.** The script looks up a price and a tax rate, then sends one number back. Neither tool result reaches the model.

```ts
// The script prices an order and returns only the total.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({
      name: 'shop',
      actions: { price: () => 40, taxRate: () => 0.05 },
    }),
  ],
})

// [!code highlight:5]
const quote = await sandbox.js.exec(`
  const price = await tools.shop.price()
  const taxRate = await tools.shop.taxRate()
  text(price * (1 + taxRate))
`)
console.log(quote.output) // [{ text: '42', type: 'text' }]
```

```zig
// The script prices an order and returns only the total.
const Shop = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "40" };
    }

    fn taxRate(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "0.05" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "shop",
        .actions = &.{
            .{ .name = "price", .run = Shop.price },
            .{ .name = "taxRate", .run = Shop.taxRate },
        },
    })},
});
defer sandbox.deinit();

// [!code highlight:5]
var quote = try sandbox.js.exec(
    \\const price = await tools.shop.price()
    \\const taxRate = await tools.shop.taxRate()
    \\text(price * (1 + taxRate))
, .{});
defer quote.deinit();
std.debug.print("{s}\n", .{quote.output[0].text}); // 42
```

```rust
// The script prices an order and returns only the total.
let sandbox = Sandbox::with_tool(
    sandbox::tool("shop")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(40))
        })
        .action("taxRate", |_, _: zembed::Value| async {
            Ok(zembed::json!(0.05))
        }),
)?;

// [!code highlight:10]
let quote = sandbox
    .js
    .exec(
        "
    const price = await tools.shop.price()
    const taxRate = await tools.shop.taxRate()
    text(price * (1 + taxRate))
",
    )
    .await?;
assert_eq!(quote.output, [zembed::Output::Text("42".into())]);
```

```swift
// The script prices an order and returns only the total.
let sandbox = try await Sandbox.with(
  tool("shop")
    .action("price") { _, _ in 40 }
    .action("taxRate") { _, _ in 0.05 })

// [!code highlight:6]
let quote = try await sandbox.js.exec(
  """
  const price = await tools.shop.price()
  const taxRate = await tools.shop.taxRate()
  text(price * (1 + taxRate))
  """)
precondition(quote.output == [.text("42")])
```

The script prints `42`. The model reads one number instead of two tool results.

> **Division of work**
>
> The application owns model calls, approvals and [external effects](#recovery). The sandbox decides what a script can reach and how much work it can do.
