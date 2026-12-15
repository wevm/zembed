# Libraries

A library decides which APIs a cell's globals and modules offer. A harness picks the smallest library that covers its scripts.

The TypeScript host takes tsconfig `lib` names in `javascript({ lib })`. Zig and Rust hosts name the same libraries in `JavaScriptOptions.lib` and `JavaScriptOptions::lib`.

|Library|What the cell can use|
|---|---|
|`esnext`|The language, `text`, `image`, `load`, `store` and the tool proxy. The default.|
|`web`|`esnext` plus Web APIs such as `TextEncoder`, `URL`, `crypto` and `fetch`.|
|`node`|`web` plus a subset of Node modules and a synthetic `process`.|
|`esnext.intl`, `esnext.temporal`|`Intl` and `Temporal`, added to any library above. See [Intl and Temporal](#intl).|

**A library supplies APIs and grants nothing.** Node's `fs` reads and writes the same virtual filesystem as `sandbox.fs`, within the file roots. `process.env` reads the variables the sandbox passes in `env`, never the host's environment. Guest `fetch` reaches only the hosts in [`permissions.net`](#permissions).

**Native hosts pick the library at build time.** A Zig build links one image, selected with `zig build -Dlib=web` or `-Dlib=node`. A Rust build enables the `web` or `node` feature, and `node` includes `web`. Creation fails with `error.Unsupported` or `HostError::Unsupported` when `lib` names a library the build lacks.

**Example: encode text under `web`.**

```ts
// Select the Web library. It grants no network access.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

const tools = [javascript({ lib: ['web'] })] // [!code highlight]
await using sandbox = await Sandbox.create({ tools })

const source = `text(new TextEncoder().encode('A')[0])`
const result = await sandbox.js.exec(source)
console.log(result.output)
```

```zig
// Build with -Dlib=web, then name the library the sandbox needs.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.web} })}, // [!code highlight]
});
defer sandbox.deinit();

const source = "text(new TextEncoder().encode('A')[0])";
var result = try sandbox.js.exec(source, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Enable the web feature, then name the library the sandbox needs.
let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    lib: vec![sandbox::Library::Web], // [!code highlight]
    ..Default::default()
})?;

let source = "text(new TextEncoder().encode('A')[0])";
let result = sandbox.js.exec(source).await?;

assert_eq!(result.output, [zembed::Output::Text("65".into())]);
```

The run emits `65`, the first byte of the UTF-8 encoding of `A`.

**Example: read a file and the environment under `node`.**

```ts
// Seed a file and one variable, then read both through Node APIs.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  env: { PROJECT: 'zembed' },
  files: { '/work/notes.txt': 'hello' },
  tools: [javascript({ lib: ['node'] })], // [!code highlight]
})

const result = await sandbox.js.exec(`
  import { readFile } from 'node:fs/promises'
  const notes = await readFile('notes.txt', 'utf8')
  text([notes, process.env.PROJECT])
`)
console.log(result.output)
```

```zig
// Build with -Dlib=node. Relative paths start in /work.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })}, // [!code highlight]
    .files = &.{.{ .path = "/work/notes.txt", .data = "hello" }},
    .env = &.{.{ .name = "PROJECT", .value = "zembed" }},
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\import { readFile } from 'node:fs/promises'
    \\const notes = await readFile('notes.txt', 'utf8')
    \\text([notes, process.env.PROJECT])
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Enable the node feature. Relative paths start in /work.
let node = sandbox::JavaScriptOptions {
    lib: vec![sandbox::Library::Node], // [!code highlight]
    ..Default::default()
};
let sandbox = Sandbox::create(sandbox::Create {
    tools: vec![node.into()],
    files: vec![("/work/notes.txt".into(), b"hello".to_vec())],
    env: [("PROJECT".to_string(), "zembed".to_string())].into(),
    ..Default::default()
})?;

let source = "
    import { readFile } from 'node:fs/promises'
    const notes = await readFile('notes.txt', 'utf8')
    text([notes, process.env.PROJECT])
";
let result = sandbox.js.exec(source).await?;

let expected = r#"["hello","zembed"]"#;
assert_eq!(result.output, [zembed::Output::Text(expected.into())]);
```

The run emits `["hello","zembed"]`. The file comes from the virtual filesystem and the variable from `env`, never from the host process.

> **Node subset**
>
> The `node` library covers common modules such as `fs`, `path`, `buffer`, `events` and `crypto`. Test a package before relying on it, since some Node APIs do not exist in a cell.
