# Import tools as modules

A script can import its granted tools from the module `'zembed'`. Model-written code then reads like ordinary module code, with each tool bound to a local name.

The module exports one binding per tool the run holds, under the tool's name: `js`, `fs` and each custom tool. Each export is the same object as the matching property of the global `tools`, so `market === tools.market` holds. Named imports, renamed imports such as `import { js as run } from 'zembed'`, namespace imports and `await import('zembed')` all work.

The exports follow the run's grants. A run started with `tools: ['js', 'market']` exports exactly `js` and `market`. A static import of a tool outside the grants fails before the script starts, with status `failed` and `SyntaxError: module 'zembed' has no export 'market'`. A dynamic import returns the granted tools only.

|Source|Result in a run with `js` and `market`|
|---|---|
|`import { market } from 'zembed'`|The `market` tool|
|`import { market as m } from 'zembed'`|The same tool under `m`|
|`Object.keys(await import('zembed'))`|`["js","market"]`|
|`import { fs } from 'zembed'`|`failed` before the first statement|

**Example: import a custom tool and the filesystem.** The script saves the market price to a file and reads it back. It also checks that the import and the global name the same tool.

```ts
// Import the granted tools by name in a script.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:6]
const result = await sandbox.js.exec(`
  import { fs, market } from 'zembed'
  await fs.writeFile('price.txt', String(await market.price()))
  const price = await fs.readFile('price.txt', 'utf8')
  text([market === tools.market, price])
`)
console.log(result.output)
// [{ text: '[true,"21"]', type: 'text' }]
```

```zig
// Import the granted tools by name in a script.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer sandbox.deinit();

// [!code highlight:6]
var result = try sandbox.js.exec(
    \\import { fs, market } from 'zembed'
    \\await fs.writeFile('price.txt', String(await market.price()))
    \\const price = await fs.readFile('price.txt', 'utf8')
    \\text([market === tools.market, price])
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // [true,"21"]
```

```rust
// Import the granted tools by name in a script.
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:11]
let result = sandbox
    .js
    .exec(
        "
    import { fs, market } from 'zembed'
    await fs.writeFile('price.txt', String(await market.price()))
    const price = await fs.readFile('price.txt', 'utf8')
    text([market === tools.market, price])
",
    )
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text(r#"[true,"21"]"#.into())]
);
```

```swift
// Import the granted tools by name in a script.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })

// [!code highlight:7]
let result = try await sandbox.js.exec(
  """
  import { fs, market } from 'zembed'
  await fs.writeFile('price.txt', String(await market.price()))
  const price = await fs.readFile('price.txt', 'utf8')
  text([market === tools.market, price])
  """)
precondition(result.output == [.text(#"[true,"21"]"#)])
```

The script prints `[true,"21"]`. The file stays in `/work` for the host and later runs.

> **One object**
>
> An import never copies a tool. A [scope](#permissions) that removes a tool removes its export too, so imports grant nothing beyond `sandbox`.
