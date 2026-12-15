# Environment

The host passes environment variables to `Sandbox.create` as values. Scripts that use the Node [library](#libraries) read them from `process.env`. The host's own environment never reaches a script.

`permissions.env` on a [view](#scopes) keeps only the named variables. A view cannot add a name its parent lacks, and `capabilities.env` lists the names it keeps. Sessions and manual cells read the owner's variables.

`cwd` sets the directory that relative file paths start from. It defaults to `/work`, and a view can move it.

Reading `process.env` needs the Node library. TypeScript selects it with `javascript({ lib: ['node'] })`. A Zig build passes `-Dlib=node` and lists `.node` in `sdk.javascript(.{ .lib = ... })`. Rust enables the `node` feature and lists `Library::Node`.

**Example: keep one variable.** The sandbox holds `MODE` and `TOKEN`. A view keeps only `MODE`, so its script reads no token.

```ts
// A view narrows the variables a script can read.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  env: { MODE: 'demo', TOKEN: 'secret' },
  tools: [javascript({ lib: ['node'] })],
})
const view = sandbox.scope({ permissions: { env: ['MODE'] } })
const result = await view.js.exec('text([process.env.MODE, process.env.TOKEN ?? null])')
console.log(view.capabilities.env, result.output)
```

```zig
// Build with -Dlib=node. A view narrows the variables a script can read.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .env = &.{ .{ .name = "MODE", .value = "demo" }, .{ .name = "TOKEN", .value = "secret" } },
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })},
});
defer sandbox.deinit();
const view = try sandbox.scope(.{ .permissions = .{ .env = &.{"MODE"} } });
var result = try view.js.exec("text([process.env.MODE, process.env.TOKEN ?? null])", .{});
defer result.deinit();
try std.testing.expectEqualStrings("[\"demo\",null]", result.output[0].text);
```

```rust
// Enable the node feature. A view narrows the variables a script can read.
let mut js = sandbox::JavaScriptOptions::default();
js.lib = vec![sandbox::Library::Node];
let sandbox = Sandbox::create(sandbox::Create {
    env: [("MODE".into(), "demo".into()), ("TOKEN".into(), "secret".into())].into(),
    tools: vec![js.into()],
    ..Default::default()
})?;
let view = sandbox.scope(sandbox::Scope {
    permissions: Some(sandbox::files::Permissions {
        env: Some(vec!["MODE".into()]),
        ..Default::default()
    }),
    ..Default::default()
})?;
let result = view.js.exec("text([process.env.MODE, process.env.TOKEN ?? null])").await?;
assert_eq!(result.output, [zembed::Output::Text(r#"["demo",null]"#.into())]);
```

The view lists only `MODE`, and the script prints `["demo",null]`.

> **Values, not names**
>
> The host copies each value once when it creates the sandbox. A later change to the host's environment does not reach scripts.
