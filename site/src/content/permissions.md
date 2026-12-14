# Scopes and grants

`os.scope` returns a view with a subset of the owner’s permissions. A view cannot close the machine or regain a removed tool. A single run can narrow the view further without changing later runs.

Omit `tools`, `programs` or a limit to inherit it. Pass an empty list to remove all names in that category. Disabling JavaScript leaves `exec` in place, but the method rejects before execution.

![The owner sets the ceiling. A view can only narrow it, and one run can narrow it again.](/scope.svg)

**Example: read-only access.** The owner can read and clear a build log. The view keeps only `read`. One run drops that tool too.

```js
// Remove one tool for the view and the other for one run.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const lines = ['a.ts: error']
await using os = await Os.create({
  programs: [javascript({
    tools: { read: () => lines, clear: () => lines.splice(0) },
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
// Start with read and clear registered on the owner.
const reader = try os.scope(.{ .tools = &.{"read"} });
var result = try reader.js.exec(.{
    .source = "text(await tools.read())",
    .tools = &.{},
});
defer result.deinit();
std.debug.assert(result.status.failed == .permission_denied);
```

```rust
// Start with read and clear registered on the owner.
let reader = os.scope(os::Scope {
    tools: Some(vec!["read".into()]), ..Default::default()
})?;
let result = reader.js.exec(os::Exec {
    source: "text(await tools.read())",
    tools: Some(vec![]), ..Default::default()
}).await?;
assert_eq!(result.status, os::Outcome::Failed(os::Reason::PermissionDenied));
```

The view reports `languages: ['js']` and `hostTools: ['read']`. The run fails with `permission-denied` because `tools: []` removes the last tool for this run. A later run on `reader` can still call `read`.

Calling `reader.scope({ tools: ['clear'] })` throws `Os.HostError` with code `denied`.

> **Two policies**
>
> Scopes restrict program and tool names. Configure built-in [file and network access](#workspace) separately for owner cells and sessions.
