# Scopes and grants

`os.scope` returns a view with a subset of the owner’s permissions. A view cannot close the machine or regain a removed tool. A single run can narrow the view further without changing later runs.

Omit `tools`, `programs` or a limit to inherit it. Pass an empty list to remove all names in that category. Disabling JavaScript leaves `exec` in place, but the method rejects before execution.

![The owner sets the ceiling. A view can only narrow it, and one run can narrow it again.](/scope.svg)

`tools` restricts guest callbacks, independently of `os.fs`. To restrict private files, pass `permissions` on the view. Changing `cwd` changes how relative paths resolve without restricting absolute paths.

**Example: restrict log tools.** The owner can read a build log and count its entries. The view keeps only `read`. One run drops that tool too.

```js
// Remove one tool for the view and the other for one run.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const lines = ['a.ts: error']
await using os = await Os.create({
  programs: [javascript({
    tools: { read: () => lines, count: () => lines.length },
  })],
})
const reader = os.scope({ tools: ['read'] })
console.log(reader.capabilities)
const result = await reader.js.exec({
  source: 'text(await tools.read())',
  tools: [],
})
console.log(result)
```

```zig
// Register both tools before narrowing access.
const Log = struct {
    fn call(_: ?*anyopaque, _: std.Io, request: sdk.Call) std.Io.Cancelable!sdk.Answer {
        if (std.mem.eql(u8, request.tool, "count")) return .{ .value = "1" };
        return .{ .value = "[\"a.ts: error\"]" };
    }
};
var os = try sdk.Os.create(init.gpa, init.io, .{
    .programs = &.{sdk.javascript(.{ .tools = &.{ "read", "count" }, .tool = Log.call })},
});
defer os.deinit();
const reader = try os.scope(.{ .tools = &.{"read"} });
var result = try reader.js.exec(.{
    .source = "text(await tools.read())",
    .tools = &.{},
});
defer result.deinit();
std.debug.assert(result.status.failed == .permission_denied);
```

```rust
// Chain closures to register both tools on one program.
let os = Os::with_program(os::JavaScriptOptions::default()
    .tool("read", |_, _| async { Ok(zembed::json!(["a.ts: error"])) })
    .tool("count", |_, _| async { Ok(zembed::json!(1)) }))?;
let reader = os.scope(os::Scope::default().tools(vec!["read".into()]))?;
let result = reader.js.exec(os::Exec::from("text(await tools.read())").tools(vec![])).await?;
assert_eq!(result.status, os::Outcome::Failed(os::Reason::PermissionDenied));
```

The view reports `languages: ['js']` and `hostTools: ['read']`. The run fails with `permission-denied` because `tools: []` removes the last tool for this run. A later run on `reader` can still call `read`.

Calling `reader.scope({ tools: ['count'] })` throws `Os.HostError` with code `denied`.

> **Two policies**
>
> Scopes restrict program and tool names. Configure built-in [file and network access](#workspace) separately for owner cells and sessions.
