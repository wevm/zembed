# Libraries

A library decides which APIs a cell's globals and modules offer. A harness picks the smallest library that covers its scripts.

The TypeScript host takes tsconfig `lib` names in `javascript({ lib })`. Zig, Rust and Swift hosts name the same libraries in `JavaScriptOptions.lib`, `JavaScriptOptions::lib` and `JavaScriptOptions(lib:)`.

|Library|What the cell can use|
|---|---|
|`esnext`|The language, `text`, `image`, `load`, `store` and the tool proxy. The default.|
|`web`|`esnext` plus Web APIs such as `TextEncoder`, `URL`, `crypto` and `fetch`.|
|`node`|`web` plus a subset of Node modules and a synthetic `process`.|
|`esnext.intl`, `esnext.temporal`|`Intl` and `Temporal`, added to any library above. See [Intl and Temporal](#intl).|

**A library supplies APIs and grants nothing.** Node's `fs` reads and writes the same virtual filesystem as `tools.fs`, within the file roots. `process.env` reads the variables the sandbox passes in `env`, never the host's environment. Guest `fetch` reaches only the hosts in [`permissions.net`](#permissions), through the transport of the [network](#network) tool.

**Native hosts pick the library at build time.** A Zig build links one image, selected with `zig build -Dlib=web` or `-Dlib=node`. A Rust build enables the `web` or `node` feature, and `node` includes `web`. A Swift xcframework takes `-Dlib` from `zig build swift`. Creation fails with `error.Unsupported`, `HostError::Unsupported` or `HostError.unsupported` when `lib` names a library the build lacks.

**Example: measure UTF-8 text under `web`.** `TextEncoder` comes with the `web` library, which the sandbox names.

```ts
// Name the Web library, then measure a string in UTF-8.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['web'] })], // [!code highlight]
})

const result = await sandbox.js.exec(
  "text(new TextEncoder().encode('café').length)",
)
console.log(result.output) // [{ text: '5', type: 'text' }]
```

```zig
// Name the Web library, then measure a string in UTF-8.
// Build with -Dlib=web.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.web} })}, // [!code highlight]
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    "text(new TextEncoder().encode('café').length)",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 5
```

```rust
// Name the Web library, then measure a string in UTF-8.
// Enable the web feature.
let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    lib: vec![sandbox::Library::Web], // [!code highlight]
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec("text(new TextEncoder().encode('café').length)")
    .await?;

assert_eq!(result.output, [zembed::Output::Text("5".into())]);
```

```swift
// Name the Web library, then measure a string in UTF-8.
// Build the xcframework with -Dlib=web.
let sandbox = try await Sandbox.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.web])) // [!code highlight]
  ]))

let result = try await sandbox.js.exec(
  "text(new TextEncoder().encode('café').length)")

precondition(result.output == [.text("5")])
```

The run emits `5`, since `é` takes two bytes in UTF-8.

**Example: read a release file and the stage under `node`.** Node's `fs` and `process.env` read only what the sandbox seeds.

```ts
// Seed a release file and a stage, then read both through Node.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  env: { STAGE: 'production' },
  files: { '/work/release.txt': '1.4.2' },
  tools: [javascript({ lib: ['node'] })], // [!code highlight]
})

const result = await sandbox.js.exec(`
  import { readFile } from 'node:fs/promises'
  const release = await readFile('release.txt', 'utf8')
  text([release, process.env.STAGE])
`)
console.log(result.output)
// [{ text: '["1.4.2","production"]', type: 'text' }]
```

```zig
// Seed a release file and a stage, then read both through Node.
// Build with -Dlib=node. Relative paths start in /work.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })}, // [!code highlight]
    .files = &.{.{ .path = "/work/release.txt", .data = "1.4.2" }},
    .env = &.{.{ .name = "STAGE", .value = "production" }},
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\import { readFile } from 'node:fs/promises'
    \\const release = await readFile('release.txt', 'utf8')
    \\text([release, process.env.STAGE])
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// ["1.4.2","production"]
```

```rust
// Seed a release file and a stage, then read both through Node.
// Enable the node feature. Relative paths start in /work.
let sandbox = Sandbox::create(sandbox::Create {
    tools: vec![
        sandbox::JavaScriptOptions {
            lib: vec![sandbox::Library::Node], // [!code highlight]
            ..Default::default()
        }
        .into(),
    ],
    files: vec![("/work/release.txt".into(), b"1.4.2".to_vec())],
    env: [("STAGE".to_string(), "production".to_string())].into(),
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec(
        "
    import { readFile } from 'node:fs/promises'
    const release = await readFile('release.txt', 'utf8')
    text([release, process.env.STAGE])
",
    )
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text(r#"["1.4.2","production"]"#.into())]
);
```

```swift
// Seed a release file and a stage, then read both through Node.
// Build with -Dlib=node. Relative paths start in /work.
let sandbox = try await Sandbox.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))], // [!code highlight]
    files: [("/work/release.txt", Array("1.4.2".utf8))],
    env: ["STAGE": "production"]))

let result = try await sandbox.js.exec(
  """
  import { readFile } from 'node:fs/promises'
  const release = await readFile('release.txt', 'utf8')
  text([release, process.env.STAGE])
  """)

precondition(result.output == [.text(#"["1.4.2","production"]"#)])
```

The run emits `["1.4.2","production"]`. The file comes from the virtual filesystem and the variable from `env`, never from the host process.

> **Node subset**
>
> The `node` library covers common modules such as `fs`, `path`, `buffer`, `events` and `crypto`. Test a package before relying on it, since some Node APIs do not exist in a cell.
