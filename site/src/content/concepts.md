# Core concepts

A runtime holds the languages, files, network and tools that scripts share. A view narrows it, and a cell runs one script.

```mermaid
flowchart LR
  subgraph runtime["Runtime"]
    tools["Tools<br/>js · sh · py · fs · net · custom"]
    perms["Permissions"]
    limits["Limits"]
  end
  runtime -->|"scope"| view["View"]
  view -->|"exec"| cell["Cell"]
  cell --> result["Result"]
```

**Tools implement, permissions grant and limits bound.** A tool is a named set of actions, such as `js` or `fs`. Permissions decide which paths, variables and hosts it reaches. Limits decide when a run stops. A result holds a status and the output emitted before the stop.

**Example: configure each part.** The runtime restricts writes and caps fuel. A worker's view keeps only JavaScript.

```ts
// Each option maps to one term above.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create({
  limits: { fuel: 1_000_000 },
  permissions: { read: ['/work'], write: ['/work/out'] },
})

const worker = runtime.scope({ tools: ['js'] }) // [!code highlight]
const result = await worker.js.exec(
  'const prices = [12, 30]; text(prices[0] + prices[1])',
)

console.log(result.status, result.output)
// ok [{ text: '42', type: 'text' }]
```

```zig
// Each option maps to one term above.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .limits = .{ .fuel = 1_000_000 },
    .permissions = .{
        .read = &.{"/work"},
        .write = &.{"/work/out"},
    },
});
defer runtime.deinit();

const worker = try runtime.scope(.{ .tools = &.{"js"} }); // [!code highlight]
var result = try worker.js.exec(
    "const prices = [12, 30]; text(prices[0] + prices[1])",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Each option maps to one term above.
let runtime = Runtime::create(runtime::Create {
    limits: runtime::Limits {
        fuel: Some(1_000_000),
        ..Default::default()
    },
    permissions: Some(runtime::files::Permissions {
        read: Some(vec!["/work".into()]),
        write: Some(vec!["/work/out".into()]),
        ..Default::default()
    }),
    ..Default::default()
})?;

// [!code highlight:2]
let worker = runtime
    .scope(runtime::Scope::default().tools(vec!["js".into()]))?;
let result = worker
    .js
    .exec("const prices = [12, 30]; text(prices[0] + prices[1])")
    .await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Each option maps to one term above.
let runtime = try await Runtime.create(
  Create(
    permissions: Permissions(read: ["/work"], write: ["/work/out"]),
    fuel: 1_000_000))

let worker = try runtime.scope(Scope(tools: ["js"])) // [!code highlight]
let result = try await worker.js.exec(
  "const prices = [12, 30]; text(prices[0] + prices[1])")

precondition(result.output == [.text("42")])
```

The worker's run reports `ok` and `42`. The view drops `fs`, so the worker has no file access.

**Code runs in two ways.** `exec` runs a cell to the end. `spawn` returns a live cell that the harness drives with `for await`.

|Question|`exec`|`spawn`|
|---|---|---|
|A tool the runtime lacks|Fails the run with `denied`|Returns to the harness as a pending call|
|Snapshot and replay|No|Yes|

> **Where to go next**
>
> [Exec and spawn](#exec-spawn) shows both modes on one script. [Manual cells](#manual) covers the loop and [replay](#replay).
