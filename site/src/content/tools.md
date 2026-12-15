# Register a tool

Register a named tool with one or more actions. A host and its JavaScript guests can call the same action. Validate each JSON input before acting on it. A handler runs with the host’s authority.

In an automatic run, `sandbox.market.price()` calls the registered action. In a [manual cell](#states), the same call creates a pending request named `market.price`, and the host supplies the answer.

Guest code calls `js`, `fs` and custom tools under `sandbox`, as the host does, so a tool name never clashes with a global. `tools` names the same object, and `import { market } from 'zembed'` returns the same tool. A tool is also callable, so a flat name such as `tools.exec_command(input)` creates one call named `exec_command`.

**Example: quote a pair of items.** The host asks for one price. The guest doubles the same price and saves the total in the private workspace.

```js
// Register the action once for both callers.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})
console.log(await sandbox.market.price())
const result = await sandbox.js.exec(`
    const total: number = 2 * await sandbox.market.price()
    const path = 'quote'
    await sandbox.fs.writeText(path, String(total))
    const quote = await sandbox.fs.readText(path)
    if (!quote.truncated) text(quote.text)
  `)
console.log(result.output)
```

```zig
// The callback returns a JSON number as bytes.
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
const source =
    \\const total = 2 * await sandbox.market.price()
    \\const path = 'quote'
    \\await sandbox.fs.writeText(path, String(total))
    \\const quote = await sandbox.fs.readText(path)
    \\if (!quote.truncated) text(quote.text)
;
var result = try sandbox.js.exec(source, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Register a handler that returns a future.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market").action("price", |_, _| async { Ok(zembed::json!(21)) }),
)?;
let result = sandbox.js.exec("const total = 2 * await sandbox.market.price()
    const path = 'quote'
    await sandbox.fs.writeText(path, String(total))
    const quote = await sandbox.fs.readText(path)
    if (!quote.truncated) text(quote.text)").await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The guest emits `42`. Pass the `file` from `readText` to `edit` for a [guarded edit](#stores). Changes to other files leave that observation valid.

**Delegate to a fresh JavaScript cell.**

An automatic guest can run another script. A handler uses `context.sandbox.js.exec` for the same operation. Use that handle instead of the owner to preserve the task’s grants and cancellation.

```js
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
// Return only the child’s answer. This child cannot call the filesystem or market.
const nested = await sandbox.js.exec(`
  const child = await sandbox.js.exec('text(6 * 7)', { tools: ['js'] })
  if (child.status === 'ok') text(child.output[0].text)
  else text(child.status)
`)
console.log(nested.output)
```

```zig
// Give only JavaScript to the child.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
var nested = try sandbox.js.exec(
    \\const child = await sandbox.js.exec('text(6 * 7)', { tools: ['js'] })
    \\text(child.status === 'ok' ? child.output[0].text : child.status)
, .{});
defer nested.deinit();
std.debug.print("{s}\n", .{nested.output[0].text});
```

```rust
// Give only JavaScript to the child.
let sandbox = Sandbox::create(sandbox::Create::default())?;
let nested = sandbox.js.exec("const child = await sandbox.js.exec('text(6 * 7)', { tools: ['js'] })
    text(child.status === 'ok' ? child.output[0].text : child.status)").await?;
assert_eq!(nested.output, [zembed::Output::Text("42".into())]);
```

The child starts with fresh globals. It shares the caller’s private files if it retains `fs`. Its result goes only to the caller. A `context` option attaches JSON to the child, and the child's [messages](#inputs) reach the host in order. A failed child does not roll back writes.

Each action or interpreter call adds one level, up to 16. The tree shares 256 calls and 16 MiB of output. A parent that prints a child’s output spends those bytes again.

Each child can borrow at most half the caller’s remaining fuel. Unspent fuel returns when the child closes. Live guest heaps count against every enclosing memory limit. A new child needs at least 2 MiB free. These limits exclude host allocations and VM bookkeeping.

Only fresh execution supports delegation from a handler. The handle expires when the handler returns. A guest cannot open sessions or snapshot a live call tree.

**Answer without `await`.**

Mark a tool `sync` when guest code must read its value at once, for example a byte store that returns a handle. The guest calls each action without `await`. The handler takes only its input and returns a JSON value, not a promise. Sync tools need the `web` or `node` library.

```js
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

// The guest reads each handle without awaiting it.
const saved = []
const bytes = tool({ name: 'bytes', sync: true, actions: { put: (text) => saved.push(text) - 1 } })
await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'] }), bytes] })
const result = await sandbox.js.exec(`text([sandbox.bytes.put('a'), sandbox.bytes.put('b')].join())`)
console.log(result.output) // [{ type: 'text', text: '0,1' }]
```

```zig
// Build with -Dlib=web. The action runs during the guest's step.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{ .name = "bytes", .sync = true, .actions = &.{.{ .name = "size", .run = size }} })},
});
defer sandbox.deinit();
```

```rust
// Enable the web feature. The handler takes only the input.
let bytes = sandbox::tool("bytes").sync_action("size", |input| {
    Ok(zembed::json!(input.as_str().map_or(0, str::len)))
});
let sandbox = Sandbox::create(sandbox::Create::default().tools(vec![bytes]))?;
```

A throw, a rejected value or a promise raises `Tool failed` in the guest. A session turn that names its tools keeps only those sync tools. Manual cells do not receive sync tools.

> **Tool grants**
>
> A [scope](#permissions) grants a whole tool. Put actions that need different grants in separate tools.
