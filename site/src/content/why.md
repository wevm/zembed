# Why Zembed

An agent's scripts move between JavaScript, the shell and Python on the same files, inside the application.

```mermaid
flowchart LR
  harness["Harness"]
  subgraph runtime["Runtime"]
    scripts["Scripts"] --> files["Files · /work"]
    scripts --> net["Network"]
    scripts --> tools["Tools"]
  end
  harness --> scripts
  tools -.->|"commands"| hand["Hand"]
```

**The languages share files, tools and network.** A file the [shell](#shell) writes is there for [Python](#python), [JavaScript](#javascript) and the application to [read](#files). All three call the application's [tools](#custom-tools) and [fetch](#network) from the hosts it allows.

**One script does a whole task.** A JavaScript script can also [run](#guest-tools) shell and Python scripts. The model reads one result instead of one per call.

**The runtime lives in the process.** TypeScript runs it on WebAssembly. Zig, Rust and Swift run it natively.

**The application sets the bounds.** [Permissions](#permissions) grant files, variables and hosts. [Limits](#limits) cap work and memory.

**Example: total the paid orders.** The shell filters a file, Python adds it up and JavaScript applies the application's tax rate.

```ts
// One script uses the shell, Python and the application's tool.
import { Runtime } from 'zembed'
import { python, sh, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/orders.csv': 'paid,30\nopen,99\npaid,10\n' },
  tools: [
    python(),
    sh(),
    tool({ name: 'shop', actions: { taxRate: () => 0.05 } }),
  ],
})

// [!code highlight:7]
const result = await runtime.js.exec(`
  await tools.sh.exec('grep paid orders.csv > paid.csv')
  const { stdout } = await tools.py.exec(
    'print(sum(int(row[5:]) for row in open("paid.csv")))',
  )
  text(Number(stdout) * (1 + (await tools.shop.taxRate())))
`)
console.log(result.output) // [{ type: 'text', text: '42' }]
```

```zig
// One script uses the shell, Python and the application's tool.
const Shop = struct {
    fn taxRate(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "0.05" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/orders.csv",
        .data = "paid,30\nopen,99\npaid,10\n",
    }},
    .tools = &.{ sdk.python(), sdk.sh(), sdk.tool(.{
        .name = "shop",
        .actions = &.{.{ .name = "taxRate", .run = Shop.taxRate }},
    }) },
});
defer runtime.deinit();

// [!code highlight:7]
var result = try runtime.js.exec(
    \\await tools.sh.exec('grep paid orders.csv > paid.csv')
    \\const { stdout } = await tools.py.exec(
    \\  'print(sum(int(row[5:]) for row in open("paid.csv")))',
    \\)
    \\text(Number(stdout) * (1 + (await tools.shop.taxRate())))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// One script uses the shell, Python and the application's tool.
let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![
            runtime::python(),
            runtime::sh(),
            runtime::tool("shop").action(
                "taxRate",
                |_, _: zembed::Value| async {
                    Ok(zembed::json!(0.05))
                },
            ),
        ])
        .files(vec![(
            "/work/orders.csv".into(),
            b"paid,30\nopen,99\npaid,10\n".to_vec(),
        )]),
)?;

// [!code highlight:12]
let result = runtime
    .js
    .exec(
        "
    await tools.sh.exec('grep paid orders.csv > paid.csv')
    const { stdout } = await tools.py.exec(
      'print(sum(int(row[5:]) for row in open(\"paid.csv\")))',
    )
    text(Number(stdout) * (1 + (await tools.shop.taxRate())))
",
    )
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// One script uses the shell, Python and the application's tool.
let runtime = try await Runtime.create(
  Create(
    tools: [
      python(), sh(),
      tool("shop").action("taxRate") { _, _ in 0.05 },
    ],
    files: [
      ("/work/orders.csv", Array("paid,30\nopen,99\npaid,10\n".utf8))
    ]))

// [!code highlight:8]
let result = try await runtime.js.exec(
  """
  await tools.sh.exec('grep paid orders.csv > paid.csv')
  const { stdout } = await tools.py.exec(
    'print(sum(int(row[5:]) for row in open("paid.csv")))',
  )
  text(Number(stdout) * (1 + (await tools.shop.taxRate())))
  """)
precondition(result.output == [.text("42")])
```

The script prints `42`. The filtered file and the subtotal never reach the model.

**Scripts can use hands.** A [hand](#hands) is a machine that runs commands for the agent. A script reaches one by calling an application tool, and continues with its output.

> **Division of work**
>
> The harness owns model calls, approvals and [external effects](#recovery). It decides which commands run on a hand.
