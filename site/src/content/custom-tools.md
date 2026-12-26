# Custom tools

A custom tool exposes application actions to the host and to scripts in every language, one handler per action.

```mermaid
flowchart LR
  input["Caller input"] --> check["Input type"]
  check -->|"valid"| handler["Handler"]
  handler -->|"JSON value"| caller["Caller"]
  check -->|"wrong shape"| rejected["Rejected"]
```

A handler runs with the host's authority, outside the runtime. Its input is JSON from the caller, often model-written code. Give each action an input type, so the SDK rejects a wrong shape before the handler runs.

**Example: type the input.** `quote` accepts a whole number of units, and the script catches the rejection of a string.

```ts
// Parse the input before the handler uses it.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using runtime = await Runtime.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        quote: {
          input: z.number().int().nonnegative(), // [!code highlight]
          run: (units) => units * 21,
        },
      },
    }),
  ],
})

const result = await runtime.js.exec(`
  text(await tools.market.quote(2))
  try {
    await tools.market.quote('two')
  } catch {
    text('rejected')
  }
`)
console.log(result.output)
// [{ text: '42', type: 'text' }, { text: 'rejected', type: 'text' }]
```

```zig
// Parse the input before the handler uses it.
const Market = struct {
    fn quote(_: ?*anyopaque, _: std.Io, _: sdk.Invocation, units: u32) std.Io.Cancelable!sdk.Answer {
        return .{ .value = if (units == 2) "42" else "0" };
    }
};

var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{
            .name = "quote",
            .run = sdk.action(u32, Market.quote), // [!code highlight]
        }},
    })},
});
defer runtime.deinit();

var result = try runtime.js.exec(
    \\text(await tools.market.quote(2))
    \\try {
    \\  await tools.market.quote('two')
    \\} catch {
    \\  text('rejected')
    \\}
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
std.debug.print("{s}\n", .{result.output[1].text}); // rejected
```

```rust
// Parse the input before the handler uses it.
let runtime = Runtime::with_tool(runtime::tool("market").action(
    "quote",
    |_, units: u64| async move { Ok(zembed::json!(units * 21)) }, // [!code highlight]
))?;

let result = runtime
    .js
    .exec(
        "
    text(await tools.market.quote(2))
    try {
      await tools.market.quote('two')
    } catch {
      text('rejected')
    }
",
    )
    .await?;
assert_eq!(
    result.output,
    [
        zembed::Output::Text("42".into()),
        zembed::Output::Text("rejected".into()),
    ]
);
```

```swift
// Parse the input before the handler uses it.
let runtime = try await Runtime.with(
  tool("market").action("quote") { _, input in
    // [!code highlight:3]
    guard let units = input.number else {
      throw ToolError("Invalid input: expected a number")
    }
    return .number(units * 21)
  })

let result = try await runtime.js.exec(
  """
  text(await tools.market.quote(2))
  try {
    await tools.market.quote('two')
  } catch {
    text('rejected')
  }
  """)
precondition(result.output == [.text("42"), .text("rejected")])
```

The script prints `42`, then `rejected`. The handler never sees the string.

**Example: run a script from a handler.** `bundle` starts a script through its invocation's `runtime`, a view with the caller's grants.

```ts
// Run a nested script through the invocation's view, not the owner.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        price: () => 21,
        async bundle(_, invocation) {
          // [!code highlight:3]
          const result = await invocation.runtime.js.exec(
            'text(2 * await tools.market.price())',
          )
          const [item] = result.output
          return item?.type === 'text' ? Number(item.text) : null
        },
      },
    }),
  ],
})

console.log(await runtime.market.bundle()) // 42
```

```zig
// Run a nested script through the invocation's view, not the owner.
const Market = struct {
    reply: [32]u8 = undefined,

    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }

    fn bundle(context: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const market: *@This() = @ptrCast(@alignCast(context.?));
        var result = call.runtime.js.exec( // [!code highlight:7]
            "text(2 * await tools.market.price())",
            .{},
        ) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return .{ .message = @errorName(err) };
        };
        defer result.deinit();

        const text = result.output[0].text;
        if (text.len > market.reply.len)
            return .{ .message = "Reply too long" };
        @memcpy(market.reply[0..text.len], text);
        return .{ .value = market.reply[0..text.len] };
    }
};
var market: Market = .{};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{
            .{ .name = "price", .run = Market.price },
            .{
                .name = "bundle",
                .run = Market.bundle,
                .context = &market,
            },
        },
    })},
});
defer runtime.deinit();

const answer = try runtime.invoke(.{ .name = "market.bundle" });
std.debug.print("{s}\n", .{answer.value}); // 42
```

```rust
// Run a nested script through the invocation's view, not the owner.
let runtime = Runtime::with_tool(
    runtime::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        })
        .action("bundle", |call, _: zembed::Value| async move {
            // [!code highlight:7]
            let output = call
                .runtime
                .js
                .exec("text(2 * await tools.market.price())")
                .await
                .map_err(|e| e.to_string())?
                .output;
            match output.first() {
                Some(zembed::Output::Text(text)) => {
                    Ok(zembed::json!(text.parse::<u64>().ok()))
                }
                _ => {
                    Err(zembed::ActionError::from("No text output"))
                }
            }
        }),
)?;

let bundle =
    runtime.invoke("market.bundle", zembed::json!(null)).await?;
assert_eq!(bundle, zembed::json!(42));
```

```swift
// Run a nested script through the invocation's view, not the owner.
let runtime = try await Runtime.with(
  tool("market")
    .action("price") { _, _ in 21 }
    .action("bundle") { call, _ in
      // [!code highlight:2]
      let run = try await call.runtime.js.exec(
        "text(2 * await tools.market.price())")
      guard case .text(let text)? = run.output.first,
        let total = Double(text)
      else { throw ToolError("No text output") }
      return .number(total)
    })

let bundle = try await runtime.invoke("market.bundle")
print(bundle) // 42
```

The host receives the bundle price, `42`. The nested script shares the action's call tree.

**Example: answer without `await`.** A `sync` tool answers during the guest's step, so the script reads each ledger entry number at once. Sync tools need the `web` or `node` library.

```ts
// Answer each call during the guest's step, without a promise.
import { Runtime } from 'zembed'
import { javascript, tool } from 'zembed/tools'

const entries: string[] = []
await using runtime = await Runtime.create({
  tools: [
    javascript({ lib: ['web'] }),
    tool({
      name: 'ledger',
      sync: true, // [!code highlight]
      actions: { record: (item: string) => entries.push(item) - 1 },
    }),
  ],
})

const result = await runtime.js.exec(`
  const coffee = tools.ledger.record('coffee')
  text([coffee, tools.ledger.record('tea')].join())
`)
console.log(result.output) // [{ text: '0,1', type: 'text' }]
```

```zig
// Answer each call during the guest's step, without a promise.
// Build with the web or node library.
const Ledger = struct {
    entries: u8 = 0,
    reply: [4]u8 = undefined,

    fn record(context: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const ledger: *@This() = @ptrCast(@alignCast(context.?));
        const reply = std.fmt.bufPrint(&ledger.reply, "{d}", .{ledger.entries});
        const text = reply catch unreachable;
        ledger.entries += 1;
        return .{ .value = text };
    }
};
var ledger: Ledger = .{};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "ledger",
        .sync = true, // [!code highlight]
        .actions = &.{.{
            .name = "record",
            .run = Ledger.record,
            .context = &ledger,
        }},
    })},
});
defer runtime.deinit();

var result = try runtime.js.exec(
    \\const coffee = tools.ledger.record('coffee')
    \\text([coffee, tools.ledger.record('tea')].join())
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 0,1
```

```rust
// Answer each call during the guest's step, without a promise.
// Enable the web or node feature.
let entries = std::sync::Mutex::new(Vec::<String>::new());
let runtime = Runtime::with_tool(
    // [!code highlight:9]
    runtime::tool("ledger").sync_action(
        "record",
        move |item: String| {
            let mut list =
                entries.lock().map_err(|_| "Lock poisoned")?;
            list.push(item);
            Ok(zembed::json!(list.len() - 1))
        },
    ),
)?;

let result = runtime
    .js
    .exec(
        "
    const coffee = tools.ledger.record('coffee')
    text([coffee, tools.ledger.record('tea')].join())
",
    )
    .await?;
assert_eq!(result.output, [zembed::Output::Text("0,1".into())]);
```

```swift
// Answer each call during the guest's step, without a promise.
// Build the xcframework with -Dlib=web or -Dlib=node.
import Foundation

final class Ledger: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []

  func record(_ item: String) -> Int {
    lock.withLock {
      items.append(item)
      return items.count - 1
    }
  }
}
let entries = Ledger()
let runtime = try await Runtime.with(
  // [!code highlight:3]
  tool("ledger").syncAction("record") { item in
    .number(Double(entries.record(item.string ?? "")))
  }
)

let result = try await runtime.js.exec(
  """
  const coffee = tools.ledger.record('coffee')
  text([coffee, tools.ledger.record('tea')].join())
  """)
precondition(result.output == [.text("0,1")])
```

The script prints `0,1`, the entry numbers of `coffee` and `tea`. A throw, a promise or an invalid value raises `Tool failed` in the guest.

**Example: declare the tools to a model.** `declarations()` returns one TypeScript declaration of the granted tools. Each description becomes a doc comment, and each JSON Schema becomes an input type.

```ts
// Declare the market tool from its schema and description.
import { Runtime } from 'zembed/lite'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using runtime = await Runtime.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        quote: {
          // [!code highlight:3]
          description:
            'Returns the price of `units` units in cents.',
          input: z.object({ units: z.number().int() }),
          run: (input) => input.units * 21,
        },
      },
    }),
  ],
})

console.log(await runtime.declarations()) // [!code highlight]
```

```zig
// Declare the market tool from its schema and description.
const Market = struct {
    fn quote(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "42" };
    }
};

var runtime = try sdk.Runtime.createLite(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{
            .name = "quote",
            // [!code highlight:4]
            .description = "Returns the price of `units` units in cents.",
            .schema =
            \\{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}
            ,
            .run = Market.quote,
        }},
    })},
});
defer runtime.deinit();

const declarations = try runtime.declarations(init.gpa); // [!code highlight]
defer init.gpa.free(declarations);
std.debug.print("{s}", .{declarations});
```

```rust
// Declare the market tool from its schema and description.
let runtime =
    Runtime::create_lite(runtime::Create::default().tools(vec![
        runtime::tool("market")
            .action("quote", |_, _: zembed::Value| async {
                Ok(zembed::json!(42))
            })
            // [!code highlight:4]
            .description("Returns the price of `units` units in cents.")
            .schema(
                r#"{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}"#,
            ),
    ]))?;

println!("{}", runtime.declarations()?); // [!code highlight]
```

```swift
// Declare the market tool from its schema and description.
let runtime = try await Runtime.createLite(
  Create(tools: [
    tool("market").action(
      "quote",
      // [!code highlight:6]
      description: "Returns the price of `units` units in cents.",
      schema: """
        {"type": "object",
         "properties": {"units": {"type": "integer"}},
         "required": ["units"]}
        """
    ) { _, _ in 42 }
  ]))

print(try runtime.declarations()) // [!code highlight]
```

Each tab prints the same declaration:

```text
declare const tools: {
  market: {
    /** Returns the price of `units` units in cents. */
    quote(input: { units: number; }): Promise<unknown>;
  };
};
```

A [view](#scopes) declares only the tools it keeps. Cells erase types, so the host checks code against the declaration.

**Example: let scripts find the tools.** A model reads every declared tool on every turn, so a large catalog costs context. With `search()`, a script ranks the view's custom actions by its words, as OpenCode's Code Mode searches its catalog.

```ts
// Find the action that posts a message, then read its path.
import { Runtime } from 'zembed'
import { search, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    tool({
      name: 'slack',
      actions: {
        list_users: {
          description: "Lists the workspace's users.",
          run: () => ['ada'],
        },
        post_message: {
          description: 'Posts a message to a channel.',
          run: () => 'sent',
        },
      },
    }),
    search(), // [!code highlight]
  ],
})

const result = await runtime.js.exec(`
  const { items } = await search('post a message')
  text(items[0].path)
`)
console.log(result.output)
// [{ type: 'text', text: 'tools.slack.post_message' }]
```

```zig
// Find the action that posts a message, then read its path.
const Slack = struct {
    fn users(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "[\"ada\"]" };
    }

    fn post(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "\"sent\"" };
    }
};

var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{
        sdk.tool(.{ .name = "slack", .actions = &.{
            .{
                .name = "list_users",
                .description = "Lists the workspace's users.",
                .run = Slack.users,
            },
            .{
                .name = "post_message",
                .description = "Posts a message to a channel.",
                .run = Slack.post,
            },
        } }),
        sdk.search(), // [!code highlight]
    },
});
defer runtime.deinit();

var result = try runtime.js.exec(
    \\const { items } = await search('post a message')
    \\text(items[0].path)
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
// tools.slack.post_message
```

```rust
// Find the action that posts a message, then read its path.
let runtime =
    Runtime::create(runtime::Create::default().tools(vec![
    runtime::tool("slack")
        .action("list_users", |_, _: zembed::Value| async {
            Ok(zembed::json!(["ada"]))
        })
        .description("Lists the workspace's users.")
        .action("post_message", |_, _: zembed::Value| async {
            Ok(zembed::json!("sent"))
        })
        .description("Posts a message to a channel."),
    runtime::search(), // [!code highlight]
]))?;

let result = runtime
    .js
    .exec(
        "const { items } = await search('post a message')
        text(items[0].path)",
    )
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text("tools.slack.post_message".into())]
);
```

```swift
// Find the action that posts a message, then read its path.
let runtime = try await Runtime.create(
  Create(tools: [
    tool("slack")
      .action(
        "list_users",
        description: "Lists the workspace's users."
      ) { _, _ in ["ada"] }
      .action(
        "post_message",
        description: "Posts a message to a channel."
      ) { _, _ in "sent" },
    search(), // [!code highlight]
  ]))

let result = try await runtime.js.exec(
  """
  const { items } = await search('post a message')
  text(items[0].path)
  """)
precondition(result.output == [.text("tools.slack.post_message")])
```

The script prints `tools.slack.post_message`. Each item also holds the action's `signature` and `description`, and `search({ namespace: 'slack' })` lists one tool's actions, ten to a page.

**Pin a few tools, find the rest.** Show the model the declaration of a narrower view, such as `runtime.scope({ tools: ['js', 'slack', 'search'] }).declarations()`, and run its scripts on the full runtime. `search` finds only custom actions the run's view grants, so a narrower view also narrows what it finds. A query that names a path, such as `tools.slack.post_message`, returns that action alone.

**Errors stay in the host.** A guest reads `Tool failed` for a host exception, unless the handler rejects with its own message. Keep private details out of that message.

**A scope grants a whole tool.** Put actions that need different grants in separate tools, such as `catalog` for reads and `orders` for writes.

**Handlers share 256 slots.** All views of a runtime share them, and a direct call reports `limit` while every slot is busy.

> **Host authority**
>
> A handler can reach anything the host process can. Expose the narrowest operation the task needs, and keep credentials in the host.
