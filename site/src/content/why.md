# Why Zembed

An agent works best when it writes code. One script can call several actions, filter their results and return only what the model needs. Zembed lets a harness run that code without giving the agent a machine.

**The agent writes the code, and the harness decides what it reaches.** A script calls only the [tools](#tools) the harness installs. [Permissions](#permissions) grant files, environment variables and hosts. A [view](#scopes) narrows them for one task.

**The sandbox runs inside the application.** The TypeScript SDK runs it on WebAssembly. The Zig and Rust SDKs run it natively. The harness creates and closes it like any other object, with no process or service to manage.

**Limits hold whatever the code does.** [Fuel and heap ceilings](#limits) stop a runaway loop or allocation. The harness can [cancel](#cancellation) a run from outside at any time.

**Work resumes without running a tool twice.** A [snapshot](#snapshots) keeps a suspended computation as bytes. Another process can restore it and answer the call it waited on.

**Example: return only the total.** The script calls two application actions and sends one number back. The quote and the tax rate never reach the model.

```ts
// The host registers two actions, and the script combines them.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

const shop = tool({
  name: 'shop',
  actions: { price: () => 40, tax: () => 0.05 },
})
await using sandbox = await Sandbox.create({ tools: [shop] })

// [!code highlight:4]
const result = await sandbox.js.exec(`
  const [price, tax] = await Promise.all([sandbox.shop.price(), sandbox.shop.tax()])
  text(price * (1 + tax))
`)
console.log(result.output)
```

```zig
// The host registers two actions, and the script combines them.
const Shop = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "40" };
    }

    fn tax(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "0.05" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "shop",
        .actions = &.{
            .{ .name = "price", .run = Shop.price },
            .{ .name = "tax", .run = Shop.tax },
        },
    })},
});
defer sandbox.deinit();

// [!code highlight:4]
var result = try sandbox.js.exec(
    \\const [price, tax] = await Promise.all([sandbox.shop.price(), sandbox.shop.tax()])
    \\text(price * (1 + tax))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// The host registers two actions, and the script combines them.
let shop = sandbox::tool("shop")
    .action("price", |_, _| async { Ok(zembed::json!(40)) })
    .action("tax", |_, _| async { Ok(zembed::json!(0.05)) });
let sandbox = Sandbox::with_tool(shop)?;

// [!code highlight:5]
let source = "
    const [price, tax] = await Promise.all([sandbox.shop.price(), sandbox.shop.tax()])
    text(price * (1 + tax))
";
let result = sandbox.js.exec(source).await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The script prints `42`. The model reads one number instead of two tool results.

> **Division of work**
>
> The application owns model calls, approvals and [external effects](#recovery). The sandbox decides what a script can reach and how much work it can do.
