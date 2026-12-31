# Libraries

A library decides which globals and modules a cell offers.

```mermaid
block-beta
  columns 1
  block:node["node · Node modules, process"]
    columns 1
    block:web["web · TextEncoder, URL, fetch"]
      esnext["esnext · the language, text, tools"]
    end
  end
```

Each library holds the one inside it. `esnext` is the default. `esnext.intl` adds [Intl and Temporal](#intl) to any of them.

**A library supplies APIs and grants nothing.** Node's `fs` reads the virtual filesystem, and `process.env` reads only the runtime's `env`. Guest `fetch` reaches only the hosts in [`permissions.net`](#permissions).

**Native hosts pick the library at build time.** Zig builds with `-Dlib`, Rust enables a feature, and Swift links an xcframework [built for it](#swift-sdk). Creation fails as unsupported when the build lacks the library.

**Example: measure UTF-8 text under `web`.** `TextEncoder` comes with `web`.

```ts
// Name the Web library, then measure a string in UTF-8.
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [javascript({ lib: ['web'] })], // [!code highlight]
})

const result = await runtime.js.exec(
  "text(new TextEncoder().encode('café').length)",
)
console.log(result.output) // [{ text: '5', type: 'text' }]
```

```zig
// Name the Web library, then measure a string in UTF-8.
// Build with -Dlib=web.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.web} })}, // [!code highlight]
});
defer runtime.deinit();

var result = try runtime.js.exec(
    "text(new TextEncoder().encode('café').length)",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 5
```

```rust
// Name the Web library, then measure a string in UTF-8.
// Enable the web feature.
let runtime = Runtime::with_tool(runtime::JavaScriptOptions {
    lib: vec![runtime::Library::Web], // [!code highlight]
    ..Default::default()
})?;

let result = runtime
    .js
    .exec("text(new TextEncoder().encode('café').length)")
    .await?;

assert_eq!(result.output, [zembed::Output::Text("5".into())]);
```

```swift
// Name the Web library, then measure a string in UTF-8.
// Build the xcframework with -Dlib=web.
let runtime = try await Runtime.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.web])) // [!code highlight]
  ]))

let result = try await runtime.js.exec(
  "text(new TextEncoder().encode('café').length)")

precondition(result.output == [.text("5")])
```

The run emits `5`, since `é` takes two bytes in UTF-8.

**Example: read a release file and the stage under `node`.** Node reads only what the runtime seeds.

```ts
// Seed a release file and a stage, then read both through Node.
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

await using runtime = await Runtime.create({
  env: { STAGE: 'production' },
  files: { '/work/release.txt': '1.4.2' },
  tools: [javascript({ lib: ['node'] })], // [!code highlight]
})

const result = await runtime.js.exec(`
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })}, // [!code highlight]
    .files = &.{.{ .path = "/work/release.txt", .data = "1.4.2" }},
    .env = &.{.{ .name = "STAGE", .value = "production" }},
});
defer runtime.deinit();

var result = try runtime.js.exec(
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
let runtime = Runtime::create(runtime::Create {
    tools: vec![
        runtime::JavaScriptOptions {
            lib: vec![runtime::Library::Node], // [!code highlight]
            ..Default::default()
        }
        .into(),
    ],
    files: vec![("/work/release.txt".into(), b"1.4.2".to_vec())],
    env: [("STAGE".to_string(), "production".to_string())].into(),
    ..Default::default()
})?;

let result = runtime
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
let runtime = try await Runtime.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))], // [!code highlight]
    files: [("/work/release.txt", Array("1.4.2".utf8))],
    env: ["STAGE": "production"]))

let result = try await runtime.js.exec(
  """
  import { readFile } from 'node:fs/promises'
  const release = await readFile('release.txt', 'utf8')
  text([release, process.env.STAGE])
  """)

precondition(result.output == [.text(#"["1.4.2","production"]"#)])
```

The run emits `["1.4.2","production"]`.

> **Node subset**
>
> The `node` library covers common modules such as `fs`, `path`, `buffer`, `events` and `crypto`. Test a package first, since some Node APIs do not exist in a cell.
