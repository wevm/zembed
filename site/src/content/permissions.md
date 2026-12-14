# Scope and revoke access

`sandbox.scope` returns a view that cannot close the sandbox or regain a removed program. A single run can narrow the view further without changing later runs.

Omit `programs` or a limit to inherit it. Pass `programs: []` to disable every program. Without `js`, `exec` rejects before execution.

With `fs`, use `cwd` for relative paths and `permissions` for private `read` and `write` roots. An explicit `permissions` object replaces both lists. An empty object denies all private file access.

Call `view.revoke()` to cancel active runs when the task ends. The view and all its descendants expire together. The owner and sibling views keep their grants. Revocation cannot undo an external write.

![The owner sets the ceiling. A view can only narrow it, and one run can narrow it again.](/scope.svg)

**Example: restrict a quote.** The view keeps JavaScript and the [market program](#programs) but drops private file access. One run drops the market program too.

```js
// Keep only JavaScript for this run.
import { Sandbox } from 'zembed'
import { program } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  programs: [program({ name: 'market', actions: { price: () => 21 } })],
})
const reader = sandbox.scope({ programs: ['js', 'market'] })
const child = reader.scope({})
const result = await child.js.exec({
  programs: ['js'],
  source: 'text(await sandbox.market.price())',
})
console.log(result.status, await child.market.price())
reader.revoke()
try {
  await child.market.price()
} catch (error) {
  if (!(error instanceof Sandbox.HostError) || error.code !== 'closed') throw error
  console.log(error.code)
}
```

```zig
// Register the market program before creating a view.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .programs = &.{sdk.program(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer sandbox.deinit();
const reader = try sandbox.scope(.{ .programs = &.{ "js", "market" } });
const child = try reader.scope(.{});
var result = try child.js.exec(.{
    .programs = &.{"js"},
    .source = "text(await sandbox.market.price())",
});
defer result.deinit();
std.debug.assert(result.status.failed == .permission_denied);
reader.revoke();
try std.testing.expectError(error.Closed, child.scope(.{}));
```

```rust
// Revoke both views without closing the owner.
let sandbox = Sandbox::with_program(
    sandbox::program("market").action("price", |_, _| async { Ok(zembed::json!(21)) }),
)?;
let reader = sandbox.scope(sandbox::Scope::default().programs(vec!["js".into(), "market".into()]))?;
let child = reader.scope(sandbox::Scope::default())?;
let result = child.js.exec(
    sandbox::Exec::from("text(await sandbox.market.price())").programs(vec!["js".into()]),
).await?;
assert_eq!(result.status, sandbox::Outcome::Failed(sandbox::Reason::PermissionDenied));
reader.revoke();
assert!(matches!(child.scope(sandbox::Scope::default()), Err(sandbox::HostError::Closed)));
```

The run fails with `permission-denied`. The child still has access to the price, `21`, until `reader.revoke()` expires both views. Subsequent requests on either view report `closed`.

> **Two policies**
>
> Scopes restrict program names. Configure external [file and network access](#workspace) separately for owner cells and sessions.
