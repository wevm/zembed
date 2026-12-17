# Intl and Temporal

A harness can format dates, numbers and lists with `Intl` and compute calendar dates with `Temporal`. Both come from one optional image that a sandbox requests by name.

`lib` takes `esnext.intl` and `esnext.temporal`. Either name selects the same image, which holds both APIs. Combine it with `web` or `node`, for example `javascript({ lib: ['node', 'esnext.intl'] })`. A sandbox without either name has no `Intl` and no `Temporal`.

**The TypeScript host loads the image only when requested.** It fetches the typed Intl module for a sandbox that names the library and never for any other. A custom `image` or `module` without Intl fails with `Library mismatch.` when `lib` asks for it.

**Native hosts link the image at build time.** Zig and the Swift xcframework build with `-Dintl=true`, and Rust enables the `intl` feature. `JavaScriptOptions.lib` in Zig and `JavaScriptOptions::lib` in Rust name the libraries a sandbox needs. Swift names them in `JavaScriptOptions(lib:)`. Creation fails with `error.Unsupported`, `HostError::Unsupported` or `HostError.unsupported` when the build lacks one.

**Example: compute and format an invoice due date.** `Temporal` adds 30 days to the issue date, and `Intl` writes the result in US English.

```ts
// Add Intl and Temporal to the Node library.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node', 'esnext.intl'] })], // [!code highlight]
})

const result = await sandbox.js.exec(`
  const issued = Temporal.PlainDate.from('2026-12-15')
  const due = issued.add({ days: 30 })
  const style = { dateStyle: 'long' }
  text(new Intl.DateTimeFormat('en-US', style).format(due))
`)
console.log(result.output)
// [{ text: 'January 14, 2027', type: 'text' }]
```

```zig
// Add Intl and Temporal to the Node library.
// Build with -Dlib=node -Dintl=true, or create fails.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" } })}, // [!code highlight]
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\const issued = Temporal.PlainDate.from('2026-12-15')
    \\const due = issued.add({ days: 30 })
    \\const style = { dateStyle: 'long' }
    \\text(new Intl.DateTimeFormat('en-US', style).format(due))
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// January 14, 2027
```

```rust
// Add Intl and Temporal to the Node library.
// Enable the node and intl features, or creation fails.
let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    // [!code highlight:1]
    lib: vec![sandbox::Library::Node, sandbox::Library::EsnextIntl],
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec(
        "
    const issued = Temporal.PlainDate.from('2026-12-15')
    const due = issued.add({ days: 30 })
    const style = { dateStyle: 'long' }
    text(new Intl.DateTimeFormat('en-US', style).format(due))
",
    )
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text("January 14, 2027".into())]
);
```

```swift
// Add Intl and Temporal to the Node library.
// Build with -Dlib=node -Dintl=true, or creation fails.
let sandbox = try await Sandbox.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.node, .esnextIntl])) // [!code highlight]
  ]))

let result = try await sandbox.js.exec(
  """
  const issued = Temporal.PlainDate.from('2026-12-15')
  const due = issued.add({ days: 30 })
  const style = { dateStyle: 'long' }
  text(new Intl.DateTimeFormat('en-US', style).format(due))
  """)

precondition(result.output == [.text("January 14, 2027")])
```

The run emits `January 14, 2027`.

**The image costs only the sandboxes that request it.** Each typed Intl module is about 7 MB, and its realm holds 50 MiB of heap. Each cell therefore needs a `memoryBytes` limit above 50 MiB. A native `zembed-cell` built with `-Dintl` grows from 2.3 MB to 58 MB.

**English dates start parsed.** The image parses the English date patterns at build time, so the first English `DateTimeFormat` of a fresh run took 4.1 ms. Another locale parses its patterns on first use and costs fuel. That took 2 s for `de` in a fresh run, and a session pays it once.

> **First use**
>
> A TypeScript sandbox with `node` and Intl took 30 ms to create and 89 ms for its first run. Later fresh runs took a median of 2.4 ms.
