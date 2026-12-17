# Environment

The host passes environment variables to `Sandbox.create` as values. Scripts that use the Node [library](#libraries) read them from `process.env`. The host's own environment never reaches a script.

`permissions.env` on a [view](#scopes) keeps only the named variables. A view cannot add a name its parent lacks, and `capabilities.env` lists the names it keeps. Sessions and manual cells read the owner's variables.

`cwd` sets the directory that relative file paths start from. It defaults to `/work`, and a view can move it.

Reading `process.env` needs the Node library. TypeScript selects it with `javascript({ lib: ['node'] })`. A Zig build passes `-Dlib=node` and lists `.node` in `sdk.javascript(.{ .lib = ... })`. Rust enables the `node` feature and lists `Library::Node`. Swift builds its xcframework with `-Dlib=node` and lists `.node`.

**Example: hide an API key from a script.** The sandbox holds `REGION` and `API_KEY`. A view keeps only `REGION`, so its script reads no key.

```ts
// Keep the region on a view, then read both in a script.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  env: { API_KEY: 'secret-key', REGION: 'eu-west-1' },
  tools: [javascript({ lib: ['node'] })],
})

const view = sandbox.scope({ permissions: { env: ['REGION'] } }) // [!code highlight]
const result = await view.js.exec(
  'text([process.env.REGION, process.env.API_KEY ?? null])',
)

console.log(result.output)
// [{ text: '["eu-west-1",null]', type: 'text' }]
```

```zig
// Keep the region on a view, then read both in a script.
// Build with -Dlib=node.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .env = &.{
        .{ .name = "API_KEY", .value = "secret-key" },
        .{ .name = "REGION", .value = "eu-west-1" },
    },
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })},
});
defer sandbox.deinit();

// [!code highlight:3]
const view = try sandbox.scope(.{
    .permissions = .{ .env = &.{"REGION"} },
});
var result = try view.js.exec(
    "text([process.env.REGION, process.env.API_KEY ?? null])",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// ["eu-west-1",null]
```

```rust
// Keep the region on a view, then read both in a script.
// Enable the node feature.
let sandbox = Sandbox::create(sandbox::Create {
    env: [
        ("API_KEY".into(), "secret-key".into()),
        ("REGION".into(), "eu-west-1".into()),
    ]
    .into(),
    tools: vec![
        sandbox::JavaScriptOptions {
            lib: vec![sandbox::Library::Node],
            ..Default::default()
        }
        .into(),
    ],
    ..Default::default()
})?;

let view = sandbox.scope(sandbox::Scope {
    permissions: Some(sandbox::files::Permissions {
        env: Some(vec!["REGION".into()]), // [!code highlight]
        ..Default::default()
    }),
    ..Default::default()
})?;
let result = view
    .js
    .exec("text([process.env.REGION, process.env.API_KEY ?? null])")
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text(r#"["eu-west-1",null]"#.into())]
);
```

```swift
// Keep the region on a view, then read both in a script.
// Build the xcframework with -Dlib=node.
let sandbox = try await Sandbox.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))],
    env: ["API_KEY": "secret-key", "REGION": "eu-west-1"]))

// [!code highlight:2]
let view = try sandbox.scope(
  Scope(permissions: Permissions(env: ["REGION"])))
let result = try await view.js.exec(
  "text([process.env.REGION, process.env.API_KEY ?? null])")

precondition(result.output == [.text(#"["eu-west-1",null]"#)])
```

The script prints `["eu-west-1",null]`, so the key never reaches it.

> **Values, not names**
>
> The host copies each value once when it creates the sandbox. A later change to the host's environment does not reach scripts.
