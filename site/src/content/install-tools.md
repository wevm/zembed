# Install tools

The `tools` list at creation decides which namespaces a sandbox holds. A harness keeps the defaults, replaces one of them, or installs an exact list for a narrow task.

`Sandbox.create()` installs JavaScript (`js`) and the [virtual filesystem](#files) (`fs`). Each entry in `tools` replaces the default with the same name and keeps the other default. A list with only `javascript({ lib: ['node'] })` therefore keeps `fs`, and a list with only a custom tool keeps both built-ins.

Rust `Sandbox::with_tool` registers one tool and keeps the other defaults. Zig and Rust pass the same list as `tools` on `Create`.

The lite entry point installs only the listed tools. Use `Sandbox.create` from `zembed/lite`, Zig `Sandbox.createLite` or Rust `Sandbox::create_lite`. An empty lite list grants neither files nor JavaScript. Seeding `files` without `fs` fails creation with `unsupported`.

|Call|Installs|
|---|---|
|`Sandbox.create()`|`js` and `fs`|
|`Sandbox.create({ tools: [market] })`|`js`, `fs` and `market`|
|`Sandbox.create({ tools: [javascript({ lib: ['node'] })] })`|`js` with the Node library, and `fs`|
|Lite `Sandbox.create({ tools: [fs()] })`|`fs` only|
|Lite `Sandbox.create()`|Nothing|

Each tool registers once. A duplicate name fails creation with `unsupported`. A custom name is an identifier such as `market`. It cannot be `js`, `fs`, `scope`, `close`, `capabilities`, `id`, `invoke` or `revoke`, and it needs at least one action.

A view keeps a subset by name, as in `scope({ tools: ['js', 'market'] })`. A single run narrows the same way with `js.exec(source, { tools })`. An empty list disables every tool, and a name outside the view fails with `denied`. The TypeScript SDK rejects a leftover `programs` option with `unsupported`.

**Example: files without an interpreter.** A lite sandbox installs only the filesystem. The host writes and reads a file, and no JavaScript image loads.

```ts
// Install only the filesystem from the lite entry point.
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [fs()] }) // [!code highlight]

await sandbox.fs.writeText('log', 'ready')
const log = await sandbox.fs.readFile('log', 'utf8')

console.log(sandbox.capabilities.languages, log)
```

```zig
// Install only the filesystem from the lite entry point.
var sandbox = try sdk.Sandbox.createLite(init.gpa, init.io, .{ // [!code highlight]
    .tools = &.{sdk.fs(.{})},
});
defer sandbox.deinit();

_ = try sandbox.fs.writeText(.{
    .target = .{ .path = "log" },
    .text = "ready",
});
var buf: [16]u8 = undefined;
const log = try sandbox.fs.readFile(.{
    .path = "log",
    .buffer = &buf,
});

std.debug.assert(sandbox.capabilities.languages.len == 0);
std.debug.print("{s}\n", .{log});
```

```rust
// Install only the filesystem from the lite entry point.
let lite = sandbox::Create::default().tools(vec![sandbox::fs()]);
let sandbox = Sandbox::create_lite(lite)?; // [!code highlight]

let log = sandbox::files::Target::Path("log");
sandbox.fs.write_text(log, "ready")?;

assert!(sandbox.capabilities().languages.is_empty());
assert_eq!(sandbox.fs.read_file(b"log", None)?, b"ready");
```

The sandbox lists no languages and reads back `ready`.

**Example: the Node library beside a custom tool.** The list configures JavaScript and adds `market`. The default filesystem stays, so the script's write reaches the host.

```ts
// Replace the default JavaScript and add a custom tool.
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

const market = tool({
  name: 'market',
  actions: { price: () => 21 },
})
await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node'] }), market], // [!code highlight]
})
console.log(sandbox.capabilities.tools, sandbox.capabilities.cwd)

const source = `
  const price = await sandbox.market.price()
  require('node:fs').writeFileSync('price.txt', String(price))
`
await sandbox.js.exec(source)

console.log(await sandbox.fs.readFile('price.txt', 'utf8'))
```

```zig
// Replace the default JavaScript and add a custom tool.
// Build with -Dlib=node.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
const market = sdk.tool(.{
    .name = "market",
    .actions = &.{.{ .name = "price", .run = Market.price }},
});
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{ sdk.javascript(.{ .lib = &.{.node} }), market }, // [!code highlight]
});
defer sandbox.deinit();
std.debug.print("{s}\n", .{sandbox.capabilities.tools[0]});
std.debug.print("{s}\n", .{sandbox.capabilities.cwd.?});

var run = try sandbox.js.exec(
    \\const price = await sandbox.market.price()
    \\require('node:fs').writeFileSync('price.txt', String(price))
, .{});
defer run.deinit();

var buf: [8]u8 = undefined;
const price = try sandbox.fs.readFile(.{
    .path = "price.txt",
    .buffer = &buf,
});
std.debug.print("{s}\n", .{price});
```

```rust
// Replace the default JavaScript and add a custom tool.
// Enable the node feature.
let js = sandbox::JavaScriptOptions {
    lib: vec![sandbox::Library::Node],
    ..Default::default()
};
let market = sandbox::tool("market")
    .action("price", |_, _| async { Ok(zembed::json!(21)) });
let tools = vec![js.into(), market]; // [!code highlight]
let sandbox =
    Sandbox::create(sandbox::Create::default().tools(tools))?;
assert_eq!(sandbox.capabilities().tools, ["market"]);
assert_eq!(sandbox.capabilities().cwd.as_deref(), Some("/work"));

let source = "
    const price = await sandbox.market.price()
    require('node:fs').writeFileSync('price.txt', String(price))
";
sandbox.js.exec(source).await?;

assert_eq!(sandbox.fs.read_file(b"price.txt", None)?, b"21");
```

The capabilities list `market` and the working directory `/work`. The host then reads `21` from `price.txt`.

> **Native libraries**
>
> A native build links one JavaScript image. Zig selects it with `-Dlib`, and Rust with the `web`, `node` and `intl` features. Creation fails with `unsupported` for a library the build lacks.
