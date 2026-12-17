# Overview

Tools decide what an agent can do inside a sandbox. A harness installs the tools a task needs and grants each view a subset of them.

A tool is a named namespace of actions on the sandbox. The host calls an action as `sandbox.<tool>.<action>()`, and a script calls the same action under the same name. Both callers reach one implementation, with the grants of the view that runs them.

Two tools ship built in. `javascript()` installs the interpreter under the namespace `js`, and `fs()` installs the [virtual filesystem](#files) under `fs`. `sh()` adds the [shell](#shell) under `sh`, and `python()` adds [Python](#python) under `py`. `network()` lets guest `fetch` reach [granted hosts](#network) through the application's transport. The application registers [custom tools](#custom-tools) for its own actions.

|Tool|Namespace|Status|
|---|---|---|
|[JavaScript](#javascript)|`js`|Shipped, installed by default|
|[Filesystem](#files)|`fs`|Shipped, installed by default|
|[Custom tools](#custom-tools)|Chosen by the application|Registered by the application|
|[Network](#network)|`net`|Registered by the application with a transport|
|[Shell](#shell)|`sh`|Registered by the application|
|[Python](#python)|`py`|Registered by the application|

[Install tools](#install-tools) explains the defaults and the lite entry point. [Call tools from code](#guest-tools) covers the guest side, and [permissions](#permissions) covers grants.

**Example: call one action from two callers.** The host reads the unit price, and a script quotes two units through the same `market.price`.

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

> **One grant per caller**
>
> A host call, a JavaScript guest, a shell script and a Python source each run with the grants of the view that started them, so no tool widens another's access.
