# Custom tools

A custom tool exposes application actions to the host and its scripts. A harness registers each action once, and every granted caller reaches the same handler.

Register a tool with `tool({ name, actions })` from `zembed/tools`. Zig passes `sdk.tool(.{ .name, .actions })`, where each action names a `run` callback and an optional `context`. Rust chains `sandbox::tool(name).action(name, handler)` and installs it with `Sandbox::with_tool` or `Create::tools`. Swift chains `tool(name).action(name) { invocation, input in ... }` and installs it with `Sandbox.with` or `Create(tools:)`.

A handler runs with the host's authority, outside the sandbox. Its input is JSON from the caller, often a script the model wrote. Give each action an input type, so the SDK rejects a wrong shape before the handler runs, and return only JSON.

|Language|Input type|Handler receives|Rejects with|
|---|---|---|---|
|TypeScript|`{ input, run }` with any [Standard Schema](https://standardschema.dev), such as Zod|`input` and an `Invocation` with `id`, `sandbox` and `signal`|`throw new Errors.ActionError(message)`|
|Zig|`sdk.action(Input, run)`, parsed by `std.json`|`context`, `io`, an `Invocation` and the parsed `Input`|`.{ .message = ... }`|
|Rust|Any `Deserialize` type, parsed by serde|An `Invocation` with `id` and `sandbox`, then the input|`Err(ActionError)`|
|Swift|Any `Decodable` type, decoded by `JSONDecoder`|An `Invocation` with `id` and `sandbox`, then the input|`throw ToolError(message)`|

A mismatch rejects the call with the parser's message: the schema's issues in TypeScript, `Invalid input: ` and serde's message in Rust, `Invalid input: ` and the decoding error in Swift, and `Invalid input: ` and the parse error's name in Zig. An untyped handler receives raw JSON: a plain function in TypeScript, `zembed::Value` in Rust, `Json` in Swift, and `Invocation.input` in Zig.

The invocation's `sandbox` is a scoped view with the caller's grants, not the owner. It expires when the handler returns. TypeScript's `signal` aborts when the caller stops or the action returns. Zig handlers observe cancellation through `io`, and Rust drops the handler's future.

A script never sees host exceptions. In TypeScript, a throw reaches the guest as `Tool failed` unless it is an `Errors.ActionError`. Zig and Rust send a handler's message verbatim. Their other host errors reach the guest as `Tool failed`, and a refusal as `Denied`. Leave private host details out of every message a guest can read. A direct host call receives the original error.

A [scope](#permissions) grants a whole tool, never one action. Put actions that need different grants in separate tools, such as `catalog` for reads and `orders` for writes.

**Example: type the input.** The `quote` action accepts a whole number of units. The script prints one quote, then catches the rejection of a string.

```ts
// Parse the input before the handler uses it.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using sandbox = await Sandbox.create({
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

const result = await sandbox.js.exec(`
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

var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{
            .name = "quote",
            .run = sdk.action(u32, Market.quote), // [!code highlight]
        }},
    })},
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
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
let sandbox = Sandbox::with_tool(sandbox::tool("market").action(
    "quote",
    |_, units: u64| async move { Ok(zembed::json!(units * 21)) }, // [!code highlight]
))?;

let result = sandbox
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
let sandbox = try await Sandbox.with(
  tool("market").action("quote") { _, input in
    // [!code highlight:3]
    guard let units = input.number else {
      throw ToolError("Invalid input: expected a number")
    }
    return .number(units * 21)
  })

let result = try await sandbox.js.exec(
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

**Example: run a script from a handler.** The `bundle` action prices two units with a script it starts through its invocation's `sandbox`. That script calls `market.price` with the caller's grants and limits.

```ts
// Run a nested script through the invocation's view, not the owner.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        price: () => 21,
        async bundle(_, invocation) {
          // [!code highlight:3]
          const result = await invocation.sandbox.js.exec(
            'text(2 * await tools.market.price())',
          )
          const [item] = result.output
          return item?.type === 'text' ? Number(item.text) : null
        },
      },
    }),
  ],
})

console.log(await sandbox.market.bundle()) // 42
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
        var result = call.sandbox.js.exec( // [!code highlight:7]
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
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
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
defer sandbox.deinit();

const answer = try sandbox.invoke(.{ .name = "market.bundle" });
std.debug.print("{s}\n", .{answer.value}); // 42
```

```rust
// Run a nested script through the invocation's view, not the owner.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        })
        .action("bundle", |call, _: zembed::Value| async move {
            // [!code highlight:7]
            let output = call
                .sandbox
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
    sandbox.invoke("market.bundle", zembed::json!(null)).await?;
assert_eq!(bundle, zembed::json!(42));
```

```swift
// Run a nested script through the invocation's view, not the owner.
let sandbox = try await Sandbox.with(
  tool("market")
    .action("price") { _, _ in 21 }
    .action("bundle") { call, _ in
      // [!code highlight:2]
      let run = try await call.sandbox.js.exec(
        "text(2 * await tools.market.price())")
      guard case .text(let text)? = run.output.first,
        let total = Double(text)
      else { throw ToolError("No text output") }
      return .number(total)
    })

let bundle = try await sandbox.invoke("market.bundle")
print(bundle) // 42
```

The host receives the bundle price, `42`. The nested script counts against the same call tree as the action that started it.

**Example: answer without `await`.** A `sync` tool answers during the guest's step, so the script reads each ledger entry number at once. Its handlers take only the input and return a JSON value, not a promise. Sync tools need the `web` or `node` library.

```ts
// Answer each call during the guest's step, without a promise.
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

const entries: string[] = []
await using sandbox = await Sandbox.create({
  tools: [
    javascript({ lib: ['web'] }),
    tool({
      name: 'ledger',
      sync: true, // [!code highlight]
      actions: { record: (item: string) => entries.push(item) - 1 },
    }),
  ],
})

const result = await sandbox.js.exec(`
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
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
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
defer sandbox.deinit();

var result = try sandbox.js.exec(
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
let sandbox = Sandbox::with_tool(
    // [!code highlight:9]
    sandbox::tool("ledger").sync_action(
        "record",
        move |item: String| {
            let mut list =
                entries.lock().map_err(|_| "Lock poisoned")?;
            list.push(item);
            Ok(zembed::json!(list.len() - 1))
        },
    ),
)?;

let result = sandbox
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
let sandbox = try await Sandbox.with(
  // [!code highlight:3]
  tool("ledger").syncAction("record") { item in
    .number(Double(entries.record(item.string ?? "")))
  }
)

let result = try await sandbox.js.exec(
  """
  const coffee = tools.ledger.record('coffee')
  text([coffee, tools.ledger.record('tea')].join())
  """)
precondition(result.output == [.text("0,1")])
```

The script prints `0,1`, the entry numbers of `coffee` and `tea`. A throw, a promise or an invalid value raises `Tool failed` in the guest. A session turn that names its tools keeps only those sync tools. Manual cells receive them too, and a [deterministic cell](#manual) records each call's answer. In a manual cell, a sync action that no handler supplies [waits on the harness](#manual) inside the call. A Rust tool cannot mix sync and async actions.

**Example: declare the tools to a model.** `declarations()` returns one TypeScript declaration of the tools a sandbox or view grants, built-ins included. Each action's description becomes a doc comment, and its JSON Schema becomes its input type. TypeScript reads the schema through [Standard JSON Schema](https://standardschema.dev), which Zod 4.2+, ArkType and Valibot implement. Zig and Rust pass JSON Schema text.

```ts
// Declare the market tool from its schema and description.
import { Sandbox } from 'zembed/lite'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using sandbox = await Sandbox.create({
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

console.log(await sandbox.declarations()) // [!code highlight]
```

```zig
// Declare the market tool from its schema and description.
const Market = struct {
    fn quote(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "42" };
    }
};

var sandbox = try sdk.Sandbox.createLite(init.gpa, init.io, .{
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
defer sandbox.deinit();

const declarations = try sandbox.declarations(init.gpa); // [!code highlight]
defer init.gpa.free(declarations);
std.debug.print("{s}", .{declarations});
```

```rust
// Declare the market tool from its schema and description.
let sandbox =
    Sandbox::create_lite(sandbox::Create::default().tools(vec![
        sandbox::tool("market")
            .action("quote", |_, _: zembed::Value| async {
                Ok(zembed::json!(42))
            })
            // [!code highlight:4]
            .description("Returns the price of `units` units in cents.")
            .schema(
                r#"{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}"#,
            ),
    ]))?;

println!("{}", sandbox.declarations()?); // [!code highlight]
```

```swift
// Declare the market tool from its schema and description.
let sandbox = try await Sandbox.createLite(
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

print(try sandbox.declarations()) // [!code highlight]
```

Each tab prints the same declaration, since the three SDKs share one renderer:

```text
declare const tools: {
  market: {
    /** Returns the price of `units` units in cents. */
    quote(input: { units: number; }): Promise<unknown>;
  };
};
```

The renderer follows Codex CLI's rules for JSON Schema. An action without a schema takes an optional `unknown` input. Every action returns `Promise<unknown>`, or `unknown` in a `sync` tool, since no tool declares its output. A `net` grant adds a `fetch` declaration that names its hosts. A [view](#scopes) declares only the tools it keeps. Cells erase types and never check them, so check code against the declaration in the host.

**Handler limits.** A sandbox shares 256 handler slots across all its views. A direct call reports `limit` while every slot is busy. In TypeScript, a handler that ignores its `signal` keeps its slot until it returns.

One invocation tree, from the first call through every nested action and script, permits 256 calls, 16 levels and 64 MiB of JSON inputs and replies.

A settled call frees its slot but still counts toward the tree's totals. A handler's file operations also count as calls. A run that exceeds a total reports `limited` with limit `operations`.

> **Host authority**
>
> A handler can reach anything the host process can. Expose the narrowest operation the task needs, and keep credentials in the host.
