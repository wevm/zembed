# Call tools from code

JavaScript, Python and shell scripts call the same tools as the host, so one run chains several actions.

```mermaid
sequenceDiagram
  participant M as Model
  participant S as Script
  participant T as Tools
  M->>S: code
  S->>T: first call
  T-->>S: result
  S->>T: second call
  T-->>S: result
  S-->>M: printed text
```

Every language calls the same handler with the same input.

|Language|Call|
|---|---|
|JavaScript|`await tools.market.price('tea')`|
|Python|`tools.market.price('tea')`|
|Shell|`market.price tea`|

**Example: call one tool from three languages.** Each script adds a price to the total in one file.

```ts
// Call one tool from the shell, Python and JavaScript.
import { Runtime } from 'zembed'
import { python, sh, tool } from 'zembed/tools'

const price = (item: unknown) => (item === 'tea' ? 21 : 4)
await using runtime = await Runtime.create({
  tools: [
    python(),
    sh(),
    tool({ actions: { price }, name: 'market' }),
  ],
})

// Each script adds a price to the total in the shared file.
await runtime.sh.exec('market.price tea > total.txt')
await runtime.py.exec(`
total = int(open("total.txt").read()) + tools.market.price("milk")
open("total.txt", "w").write(str(total))
`)
const result = await runtime.js.exec(`
  const total = await tools.fs.readFile('total.txt', 'utf8')
  text(Number(total) + (await tools.market.price('tea')))
`)
console.log(result.output) // [{ type: 'text', text: '46' }]
```

```zig
// Call one tool from the shell, Python and JavaScript.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const tea = std.mem.eql(u8, call.input, "\"tea\"");
        return .{ .value = if (tea) "21" else "4" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{ sdk.fs(.{}), sdk.javascript(.{}), sdk.python(), sdk.sh(), sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    }) },
});
defer runtime.deinit();

// Each script adds a price to the total in the shared file.
var shell = try runtime.sh.exec("market.price tea > total.txt");
shell.deinit();
var python = try runtime.py.exec(
    \\total = int(open("total.txt").read()) + tools.market.price("milk")
    \\open("total.txt", "w").write(str(total))
, .{});
python.deinit();
var result = try runtime.js.exec(
    \\const total = await tools.fs.readFile('total.txt', 'utf8')
    \\text(Number(total) + (await tools.market.price('tea')))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 46
```

```rust
// Call one tool from the shell, Python and JavaScript.
let runtime =
    Runtime::create(runtime::Create::default().tools(vec![
        runtime::python(),
        runtime::sh(),
        runtime::tool("market").action(
            "price",
            |_, item: String| async move {
                Ok(json!(if item == "tea" { 21 } else { 4 }))
            },
        ),
    ]))?;

// Each script adds a price to the total in the shared file.
runtime.sh.exec("market.price tea > total.txt").await?;
runtime
    .py
    .exec(
        "total = int(open('total.txt').read()) + tools.market.price('milk')\n\
         open('total.txt', 'w').write(str(total))",
        &runtime::PythonOptions::default(),
    )
    .await?;
let result = runtime
    .js
    .exec(
        "const total = await tools.fs.readFile('total.txt', 'utf8')\n\
         text(Number(total) + (await tools.market.price('tea')))",
    )
    .await?;
assert_eq!(result.output, [Output::Text("46".into())]);
```

```swift
// Call one tool from the shell, Python and JavaScript.
let runtime = try await Runtime.create(
  Create(tools: [
    python(), sh(),
    tool("market").action("price") { _, item in item.string == "tea" ? 21 : 4 },
  ]))

// Each script adds a price to the total in the shared file.
_ = try await runtime.sh.exec("market.price tea > total.txt")
_ = try await runtime.py.exec(
  """
  total = int(open("total.txt").read()) + tools.market.price("milk")
  open("total.txt", "w").write(str(total))
  """)
let result = try await runtime.js.exec(
  """
  const total = await tools.fs.readFile('total.txt', 'utf8')
  text(Number(total) + (await tools.market.price('tea')))
  """)
precondition(result.output == [.text("46")])
```

The script prints `46`: 21 for tea, 4 for milk and 21 for tea again.

JavaScript reaches each granted tool under the global `tools`, or imports it from `'zembed'`. No tool name becomes a global, except `search` from [`search()`](#custom-tools), which `tools.search` also calls. `tools.js.exec(source)` starts a child script with fresh globals and the caller's tools, limits and call tree.

**Example: share a file between a parent and a child.** The child saves a unit price, and the parent quotes two units.

```ts
// Run a child script, then read the file it wrote.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// [!code highlight:6]
const result = await runtime.js.exec(`
  const child = 'await tools.fs.writeFile("price.txt", "21")'
  await tools.js.exec(child)
  const price = await tools.fs.readFile('price.txt', 'utf8')
  text(2 * Number(price))
`)
console.log(result.output) // [{ text: '42', type: 'text' }]
```

```zig
// Run a child script, then read the file it wrote.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
defer runtime.deinit();

// [!code highlight:6]
var result = try runtime.js.exec(
    \\const child = 'await tools.fs.writeFile("price.txt", "21")'
    \\await tools.js.exec(child)
    \\const price = await tools.fs.readFile('price.txt', 'utf8')
    \\text(2 * Number(price))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Run a child script, then read the file it wrote.
let runtime = Runtime::new()?;

// [!code highlight:11]
let result = runtime
    .js
    .exec(
        r#"
    const child = 'await tools.fs.writeFile("price.txt", "21")'
    await tools.js.exec(child)
    const price = await tools.fs.readFile('price.txt', 'utf8')
    text(2 * Number(price))
"#,
    )
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Run a child script, then read the file it wrote.
let runtime = try await Runtime.create()

// [!code highlight:7]
let result = try await runtime.js.exec(
  """
  const child = 'await tools.fs.writeFile("price.txt", "21")'
  await tools.js.exec(child)
  const price = await tools.fs.readFile('price.txt', 'utf8')
  text(2 * Number(price))
  """)
precondition(result.output == [.text("42")])
```

The parent prints `42`. The child printed nothing, so only the total crosses back to the host.

**Example: import a custom tool and the filesystem.** The script saves the market price to a file and reads it back.

```ts
// Import the granted tools by name in a script.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:6]
const result = await runtime.js.exec(`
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer runtime.deinit();

// [!code highlight:6]
var result = try runtime.js.exec(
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
let runtime = Runtime::with_tool(
    runtime::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:11]
let result = runtime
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
let runtime = try await Runtime.with(
  tool("market").action("price") { _, _ in 21 })

// [!code highlight:7]
let result = try await runtime.js.exec(
  """
  import { fs, market } from 'zembed'
  await fs.writeFile('price.txt', String(await market.price()))
  const price = await fs.readFile('price.txt', 'utf8')
  text([market === tools.market, price])
  """)
precondition(result.output == [.text(#"[true,"21"]"#)])
```

The script prints `[true,"21"]`, since the import and the global name the same tool.

**Example: refuse a call outside the grants.** The run keeps only `js`, so its call to `market` stops it after it prints `start`.

```ts
// Keep only JavaScript for this run, then call the market tool.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// [!code highlight:4]
const result = await runtime.js.exec(
  "text('start'); text(await tools.market.price())",
  { tools: ['js'] },
)

if (result.status === 'denied')
  console.log(result.tool, result.output)
// market.price [{ text: 'start', type: 'text' }]
```

```zig
// Keep only JavaScript for this run, then call the market tool.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer runtime.deinit();
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Denied, runtime.js.exec(
    "text('start'); text(await tools.market.price())",
    .{
        .tools = &.{"js"}, // [!code highlight]
        .diagnostics = &diag,
    },
));
std.debug.print("{s} {s}\n", .{ diag.tool.?, diag.output[0].text });
// market.price start
```

```rust
// Keep only JavaScript for this run, then call the market tool.
let runtime = Runtime::with_tool(
    runtime::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(zembed::json!(21))
        }),
)?;

// [!code highlight:7]
let result = runtime
    .js
    .exec_with(
        "text('start'); text(await tools.market.price())",
        runtime::Exec::default().tools(vec!["js".into()]),
    )
    .await;

assert_eq!(
    result,
    Err(zembed::RunError::Denied {
        tool: "market.price".into(),
        output: vec![zembed::Output::Text("start".into())],
        stored: Box::default(),
        logs: vec![],
    })
);
```

```swift
// Keep only JavaScript for this run, then call the market tool.
let runtime = try await Runtime.with(
  tool("market").action("price") { _, _ in 21 })

do {
  // [!code highlight:3]
  _ = try await runtime.js.exec(
    "text('start'); text(await tools.market.price())",
    Exec(tools: ["js"]))
} catch let RunError.denied(tool, output, _, _) {
  precondition(tool == "market.price")
  precondition(output == [.text("start")])
}
```

The run reports `market.price` as the refused call, and the output keeps `start`.

**Imports follow the grants.** A static import of a tool outside the grants fails before the script starts, with status `failed`.

**A promise in an input settles first.** A call waits for each promise in its input's arrays and plain objects, so `tools.market.quote({ units: tools.cart.count() })` sends the count, not `{}`. A rejected promise rejects the call before the tool runs. A synchronous tool throws a `TypeError` instead, since it cannot wait.

**A child's writes stay.** Files a child writes stay in the [virtual filesystem](#files), and a failed child does not roll them back.

> **Refused files**
>
> A file call outside the permission roots throws an error the script can catch, and the run continues.
