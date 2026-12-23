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

**A library supplies APIs and grants nothing.** Node's `fs` reads the virtual filesystem, and `process.env` reads only the sandbox's `env`. Guest `fetch` reaches only the hosts in [`permissions.net`](#permissions).

**Native hosts pick the library at build time.** Zig and Swift build with `-Dlib`, and Rust enables a feature. Creation fails as unsupported when the build lacks the library.

**Example: measure UTF-8 text under `web`.** `TextEncoder` comes with `web`.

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

**Example: read a release file and the stage under `node`.** Node reads only what the sandbox seeds.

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

The run emits `["1.4.2","production"]`.

> **Node subset**
>
> The `node` library covers common modules such as `fs`, `path`, `buffer`, `events` and `crypto`. Test a package first, since some Node APIs do not exist in a cell.
