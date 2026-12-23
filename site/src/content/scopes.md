# Scopes and views

`scope` returns a view: a narrower handle on the same sandbox for one task.

```mermaid
block-beta
  columns 1
  block:owner["Owner · sandbox ceiling"]
    columns 1
    block:view["View · inherited or lower"]
      run["Run · one request"]
    end
  end
```

A scope narrows `tools`, `limits`, `permissions` and `cwd`. An omitted field inherits the parent's value, and asking for more than the parent holds throws `denied`. One run narrows `tools` and `limits` again without changing later runs.

**Example: drop a tool for one run.** The run keeps only JavaScript, so its call to the market stops it.

```ts
// Run one script without the market tool.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:4]
const result = await sandbox.js.exec(
  'text(await tools.market.price())',
  { tools: ['js'] },
)

if (result.status === 'denied') console.log(result.tool)
// market.price
```

```zig
// Run one script without the market tool.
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
    "text(await tools.market.price())",
    .{
        .tools = &.{"js"}, // [!code highlight]
        .diagnostics = &diag,
    },
));
std.debug.print("{s}\n", .{diag.tool.?}); // market.price
```

```rust
// Run one script without the market tool.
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
        "text(await tools.market.price())",
        sandbox::Exec::default().tools(vec!["js".into()]),
    )
    .await;

assert_eq!(
    result.unwrap_err().to_string(),
    "tool denied: market.price"
);
```

```swift
// Run one script without the market tool.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })

do {
  // [!code highlight:3]
  _ = try await sandbox.js.exec(
    "text(await tools.market.price())",
    Exec(tools: ["js"]))
} catch let RunError.denied(tool, _, _, _) {
  print(tool) // market.price
}
```

The run stops with `denied` and names `market.price`.

```mermaid
flowchart LR
  revoke["task.revoke()"] --> task["Task view<br/>expires"]
  task --> subtask["Subtask view<br/>expires"]
  revoke -.-> owner["Owner keeps<br/>its grants"]
```

**Example: revoke a finished task.** `revoke()` cancels a view's runs and expires the views made from it. The owner and siblings keep their grants.

```ts
// Revoke a task's view, then use its subtask's view.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const task = sandbox.scope({ tools: ['js'] })
const subtask = task.scope({ limits: { fuel: 100_000 } })

task.revoke() // [!code highlight]
try {
  subtask.scope({})
} catch (error) {
  if (error instanceof Sandbox.HostError) console.log(error.code)
  // closed
}
```

```zig
// Revoke a task's view, then use its subtask's view.
const task = try sandbox.scope(.{ .tools = &.{"js"} });
const subtask = try task.scope(.{ .limits = .{ .fuel = 100_000 } });

task.revoke(); // [!code highlight]
try std.testing.expectError(error.Closed, subtask.scope(.{}));
```

```rust
// Revoke a task's view, then use its subtask's view.
let task = sandbox
    .scope(sandbox::Scope::default().tools(vec!["js".into()]))?;
let subtask =
    task.scope(sandbox::Scope::default().fuel(100_000))?;

task.revoke(); // [!code highlight]
assert!(matches!(
    subtask.scope(sandbox::Scope::default()),
    Err(sandbox::HostError::Closed)
));
```

```swift
// Revoke a task's view, then use its subtask's view.
let task = try sandbox.scope(Scope(tools: ["js"]))
let subtask = try task.scope(Scope(fuel: 100_000))

task.revoke() // [!code highlight]
do {
  _ = try subtask.scope(Scope())
} catch {
  print(error) // closed
}
```

The subtask's view fails with `closed`.

> **Share one sandbox**
>
> Give each task its own view of one sandbox. Revocation never undoes a finished write.
