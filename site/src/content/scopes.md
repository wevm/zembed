# Scopes and views

`scope` returns a view: a narrower handle on the same runtime for one task.

```mermaid
block-beta
  columns 1
  block:owner["Owner · runtime ceiling"]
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
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:4]
const result = await runtime.js.exec(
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer runtime.deinit();
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Denied, runtime.js.exec(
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
let runtime = Runtime::with_tool(
    runtime::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:7]
let result = runtime
    .js
    .exec_with(
        "text(await tools.market.price())",
        runtime::Exec::default().tools(vec!["js".into()]),
    )
    .await;

assert_eq!(
    result.unwrap_err().to_string(),
    "tool denied: market.price"
);
```

```swift
// Run one script without the market tool.
let runtime = try await Runtime.with(
  tool("market").action("price") { _, _ in 21 })

do {
  // [!code highlight:3]
  _ = try await runtime.js.exec(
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
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const task = runtime.scope({ tools: ['js'] })
const subtask = task.scope({ limits: { fuel: 100_000 } })

task.revoke() // [!code highlight]
try {
  subtask.scope({})
} catch (error) {
  if (error instanceof Runtime.HostError) console.log(error.code)
  // closed
}
```

```zig
// Revoke a task's view, then use its subtask's view.
const task = try runtime.scope(.{ .tools = &.{"js"} });
const subtask = try task.scope(.{ .limits = .{ .fuel = 100_000 } });

task.revoke(); // [!code highlight]
try std.testing.expectError(error.Closed, subtask.scope(.{}));
```

```rust
// Revoke a task's view, then use its subtask's view.
let task = runtime
    .scope(runtime::Scope::default().tools(vec!["js".into()]))?;
let subtask =
    task.scope(runtime::Scope::default().fuel(100_000))?;

task.revoke(); // [!code highlight]
assert!(matches!(
    subtask.scope(runtime::Scope::default()),
    Err(runtime::HostError::Closed)
));
```

```swift
// Revoke a task's view, then use its subtask's view.
let task = try runtime.scope(Scope(tools: ["js"]))
let subtask = try task.scope(Scope(fuel: 100_000))

task.revoke() // [!code highlight]
do {
  _ = try subtask.scope(Scope())
} catch {
  print(error) // closed
}
```

The subtask's view fails with `closed`.

> **Share one runtime**
>
> Give each task its own view of one runtime. Revocation never undoes a finished write.
