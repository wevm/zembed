# Scopes and views

`scope` returns a view: a narrower handle on the same sandbox for one task. A view shares the owner's files and tools but cannot close the sandbox or regain anything its parent lacks.

A scope can narrow four things. `tools` keeps only the named tools, including `js` and `fs`, and `tools: []` disables every tool. `limits` lowers the ceilings, and `permissions` narrows file roots, variables and hosts. `cwd` moves the directory for relative paths. An omitted field inherits the parent's value, and asking for more than the parent has throws `denied`.

One run can narrow further with the same `tools` and `limits` options, without changing later runs. A view without `js` rejects `exec` before the guest starts.

`revoke()` cancels the view's active runs and refuses new work. Its descendants expire with it, while the owner and sibling views keep their grants. Revocation cannot undo a write that already happened.

![The owner sets the ceiling. A view can only narrow it, and one run can narrow it again.](/scope.svg)

**Example: restrict a quote.** The view keeps JavaScript and the market tool but drops the filesystem. One run drops the market tool too, then revoking the view expires its child.

```ts
// Narrow a view, narrow one run, then revoke the view.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

const market = tool({
  name: 'market',
  actions: { price: () => 21 },
})
await using sandbox = await Sandbox.create({ tools: [market] })

const reader = sandbox.scope({ tools: ['js', 'market'] }) // [!code highlight]
const child = reader.scope({})
const source = 'text(await sandbox.market.price())'
const result = await child.js.exec(source, { tools: ['js'] }) // [!code highlight]
console.log(result.status, await child.market.price())

reader.revoke() // [!code highlight]
try {
  await child.market.price()
} catch (error) {
  if (error instanceof Sandbox.HostError) console.log(error.code)
}
```

```zig
// Narrow a view, narrow one run, then revoke the view.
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

// [!code highlight:3]
const reader = try sandbox.scope(.{
    .tools = &.{ "js", "market" },
});
const child = try reader.scope(.{});
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();
const only_js: sdk.Sandbox.Exec = .{
    .tools = &.{"js"}, // [!code highlight]
    .diagnostics = &diag,
};
const source = "text(await sandbox.market.price())";
const run = child.js.exec(source, only_js);
try std.testing.expectError(error.Denied, run);
try std.testing.expectEqualStrings("market.price", diag.tool.?);

reader.revoke(); // [!code highlight]
try std.testing.expectError(error.Closed, child.scope(.{}));
```

```rust
// Narrow a view, narrow one run, then revoke the view.
let market = sandbox::tool("market")
    .action("price", |_, _| async { Ok(zembed::json!(21)) });
let sandbox = Sandbox::with_tool(market)?;

let tools = vec!["js".into(), "market".into()];
let scope = sandbox::Scope::default().tools(tools);
let reader = sandbox.scope(scope)?; // [!code highlight]
let child = reader.scope(sandbox::Scope::default())?;
let only_js = sandbox::Exec::default().tools(vec!["js".into()]); // [!code highlight]
let source = "text(await sandbox.market.price())";
let result = child.js.exec_with(source, only_js).await;
assert!(
    matches!(result, Err(zembed::RunError::Denied { tool, .. }) if tool == "market.price")
);

reader.revoke(); // [!code highlight]
let after = child.scope(sandbox::Scope::default());
assert!(matches!(after, Err(sandbox::HostError::Closed)));
```

The run reports `denied` for `market.price`, while the child view itself still reads the price, `21`. After `reader.revoke()`, every request on either view fails with `closed`.

> **Share one sandbox**
>
> Give each task its own view of one sandbox. The tasks share files and tools, and revoking one leaves the others running.
