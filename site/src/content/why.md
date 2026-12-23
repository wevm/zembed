# Why Zembed

Zembed runs the code an agent writes inside the application, without giving the agent a machine.

```mermaid
flowchart LR
  model["Model"] -->|"script"| run
  subgraph box["Sandbox"]
    run["Run"] --> price["price"]
    run --> tax["tax"]
  end
  run -->|"one number"| model
```

**The harness decides what a script reaches.** Scripts call only installed [tools](#tools). [Permissions](#permissions) grant files, variables and hosts. [Limits](#limits) bound the work.

**The sandbox lives in the process.** TypeScript runs it on WebAssembly. Zig, Rust and Swift run it natively.

**Example: return only the total.** The script looks up a price and a tax rate, then sends one number back.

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
> The application owns model calls, approvals and [external effects](#recovery). The sandbox decides what a script reaches and how much work it does.
