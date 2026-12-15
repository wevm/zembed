# Custom tools

A custom tool exposes application actions to the host and its scripts. A harness registers each action once, and every granted caller reaches the same handler.

Register a tool with `tool({ name, actions })` from `zembed/tools`. Zig passes `sdk.tool(.{ .name, .actions })`, where each action names a `run` callback and an optional `context`. Rust chains `sandbox::tool(name).action(name, handler)` and installs it with `Sandbox::with_tool` or `Create::tools`.

A handler runs with the host's authority, outside the sandbox. Its input is JSON from the caller, often a script the model wrote. Validate the shape and range of every input before acting on it, and return only JSON.

|Language|Handler receives|Rejects with|
|---|---|---|
|TypeScript|`input` and an `Invocation` with `id`, `sandbox` and `signal`|A throw or rejected promise|
|Zig|`context`, `io` and an `Invocation` with `id`, `name`, `input`, `omitted` and `sandbox`|`.{ .message = ... }`|
|Rust|An `Invocation` with `id` and `sandbox`, then the input `Value`|`Err(ActionError)`|

The invocation's `sandbox` is a scoped view with the caller's grants, not the owner. It expires when the handler returns. TypeScript's `signal` aborts when the caller stops or the action returns. Zig handlers observe cancellation through `io`, and Rust drops the handler's future.

A script never sees host exceptions. In TypeScript, any throw reaches the guest as `Tool failed`. Zig and Rust send a handler's message verbatim, so leave private host details out of it. Their other host errors reach the guest as `Tool failed`, and a refusal as `Denied`. A direct host call receives the original error.

A [scope](#permissions) grants a whole tool, never one action. Put actions that need different grants in separate tools, such as `catalog` for reads and `orders` for writes.

**Example: validate the input.** The `quote` action accepts a whole number of units. The script prints one quote, then catches the rejection of a string.

```ts
// Validate the input before the handler uses it.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        quote(units: number) {
          // [!code highlight:2]
          if (!Number.isSafeInteger(units) || units < 0)
            throw new Error('Expected a whole number')
          return units * 21
        },
      },
    }),
  ],
})

const source = `
  text(await sandbox.market.quote(2))
  try {
    await sandbox.market.quote('two')
  } catch {
    text('rejected')
  }
`
const result = await sandbox.js.exec(source)
console.log(result.output)
```

```zig
// Validate the input before the handler uses it.
const Market = struct {
    reply: [24]u8 = undefined,

    fn quote(context: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const market: *@This() = @ptrCast(@alignCast(context.?));
        // [!code highlight:2]
        const units = std.fmt.parseInt(u32, call.input, 10) catch
            return .{ .message = "Expected a whole number" };
        const total: u64 = @as(u64, units) * 21;
        const reply = std.fmt.bufPrint(&market.reply, "{d}", .{total});
        return .{ .value = reply catch unreachable };
    }
};
var market: Market = .{};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{
            .name = "quote",
            .run = Market.quote,
            .context = &market,
        }},
    })},
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\text(await sandbox.market.quote(2))
    \\try {
    \\  await sandbox.market.quote('two')
    \\} catch {
    \\  text('rejected')
    \\}
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
std.debug.print("{s}\n", .{result.output[1].text});
```

```rust
// Validate the input before the handler uses it.
let sandbox = Sandbox::with_tool(sandbox::tool("market").action(
    "quote",
    |_, input| async move {
        match input.as_u64() {
            Some(units) => Ok(zembed::json!(units * 21)),
            None => Err("Expected a whole number".into()), // [!code highlight]
        }
    },
))?;

let source = "
    text(await sandbox.market.quote(2))
    try {
      await sandbox.market.quote('two')
    } catch {
      text('rejected')
    }
";
let result = sandbox.js.exec(source).await?;
assert_eq!(
    result.output,
    [
        zembed::Output::Text("42".into()),
        zembed::Output::Text("rejected".into()),
    ]
);
```

The script prints `42`, then `rejected`. The handler never multiplies the string.

**Example: run a script from a handler.** The `bundle` action prices two units with a script it starts through its invocation's `sandbox`. That script calls `market.price` with the caller's grants and limits.

```ts
// Run a nested script through the invocation's view, not the owner.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

const source = 'text(2 * await sandbox.market.price())'
await using sandbox = await Sandbox.create({
  tools: [
    tool({
      name: 'market',
      actions: {
        price: () => 21,
        async bundle(_, invocation) {
          const result = await invocation.sandbox.js.exec(source) // [!code highlight]
          const [item] = result.output
          return item?.type === 'text' ? Number(item.text) : null
        },
      },
    }),
  ],
})

console.log(await sandbox.market.bundle())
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
        const source = "text(2 * await sandbox.market.price())";
        var result = call.sandbox.js.exec(source, .{}) catch |err| { // [!code highlight]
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
std.debug.print("{s}\n", .{answer.value});
```

```rust
// Run a nested script through the invocation's view, not the owner.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _| async { Ok(zembed::json!(21)) })
        .action("bundle", |call, _| async move {
            let source = "text(2 * await sandbox.market.price())";
            let run = call.sandbox.js.exec(source).await; // [!code highlight]
            let output = run.map_err(|e| e.to_string())?.output;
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

let input = zembed::json!(null);
let bundle = sandbox.invoke("market.bundle", input).await?;
assert_eq!(bundle, zembed::json!(42));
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

const source = `
  const coffee = sandbox.ledger.record('coffee')
  text([coffee, sandbox.ledger.record('tea')].join())
`
const result = await sandbox.js.exec(source)
console.log(result.output)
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
    \\const coffee = sandbox.ledger.record('coffee')
    \\text([coffee, sandbox.ledger.record('tea')].join())
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Answer each call during the guest's step, without a promise.
// Enable the web or node feature.
let entries = std::sync::Mutex::new(Vec::<String>::new());
let sandbox = Sandbox::with_tool(
    // [!code highlight]
    sandbox::tool("ledger").sync_action("record", move |input| {
        let item = input.as_str().ok_or("Expected an item")?;
        let mut list =
            entries.lock().map_err(|_| "Lock poisoned")?;
        list.push(item.into());
        Ok(zembed::json!(list.len() - 1))
    }),
)?;

let source = "
    const coffee = sandbox.ledger.record('coffee')
    text([coffee, sandbox.ledger.record('tea')].join())
";
let result = sandbox.js.exec(source).await?;
let expected = zembed::Output::Text("0,1".into());
assert_eq!(result.output, [expected]);
```

The script prints `0,1`, the entry numbers of `coffee` and `tea`. A throw, a promise or an invalid value raises `Tool failed` in the guest. A session turn that names its tools keeps only those sync tools. Manual cells receive none, and a Rust tool cannot mix sync and async actions.

**Handler limits.** A sandbox shares 256 handler slots across all its views. A direct call reports `limit` while every slot is busy. In TypeScript, a handler that ignores its `signal` keeps its slot until it returns.

One invocation tree, from the first call through every nested action and script, permits 256 calls, 16 levels and 64 MiB of JSON inputs and replies.

A settled call frees its slot but still counts toward the tree's totals. A handler's file operations also count as calls. A run that exceeds a total reports `limited` with limit `operations`.

> **Host authority**
>
> A handler can reach anything the host process can. Expose the narrowest operation the task needs, and keep credentials in the host.
