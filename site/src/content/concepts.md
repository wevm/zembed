# Core concepts

Seven terms describe every part of Zembed. Each later page builds on them.

|Term|Meaning|
|---|---|
|Sandbox|The object the application creates. It owns the files, the tools and every run, and only it can close them.|
|Tool|A named set of actions, such as `js` for JavaScript, `fs` for files or `market` for an application action.|
|Permissions|What the tools may reach: file paths, environment variables and network hosts.|
|Limits|How much work and memory one run may use.|
|Cell|One run of a script. `exec` runs a cell to the end, and `spawn` returns a live cell that the harness drives.|
|Result|What every run returns: a status and the output emitted before the stop.|
|View|A narrower handle on the same sandbox, made with `scope`, that the application passes to one task.|

**Tools implement, permissions grant and limits bound.** Installing a tool makes it callable. Permissions decide which paths, variables and hosts it reaches. Limits decide when a run stops. The JavaScript `lib` option selects language APIs and grants nothing.

The host is the application that embeds the sandbox. The guest is the script it runs. A guest reaches the same tools as the host under `tools`, so the two call the same actions.

**Example: configure each part.** The sandbox restricts writes to `/work/out` and caps fuel. A view for one worker keeps only JavaScript, and the worker totals an order.

```ts
// Each option maps to one term above.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { fuel: 1_000_000 },
  permissions: { read: ['/work'], write: ['/work/out'] },
})

const worker = sandbox.scope({ tools: ['js'] }) // [!code highlight]
const result = await worker.js.exec(
  'const prices = [12, 30]; text(prices[0] + prices[1])',
)

console.log(result.status, result.output)
// ok [{ text: '42', type: 'text' }]
```

```zig
// Each option maps to one term above.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .limits = .{ .fuel = 1_000_000 },
    .permissions = .{
        .read = &.{"/work"},
        .write = &.{"/work/out"},
    },
});
defer sandbox.deinit();

const worker = try sandbox.scope(.{ .tools = &.{"js"} }); // [!code highlight]
var result = try worker.js.exec(
    "const prices = [12, 30]; text(prices[0] + prices[1])",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Each option maps to one term above.
let sandbox = Sandbox::create(sandbox::Create {
    limits: sandbox::Limits {
        fuel: Some(1_000_000),
        ..Default::default()
    },
    permissions: Some(sandbox::files::Permissions {
        read: Some(vec!["/work".into()]),
        write: Some(vec!["/work/out".into()]),
        ..Default::default()
    }),
    ..Default::default()
})?;

// [!code highlight:2]
let worker = sandbox
    .scope(sandbox::Scope::default().tools(vec!["js".into()]))?;
let result = worker
    .js
    .exec("const prices = [12, 30]; text(prices[0] + prices[1])")
    .await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Each option maps to one term above.
let sandbox = try await Sandbox.create(
  Create(
    permissions: Permissions(read: ["/work"], write: ["/work/out"]),
    fuel: 1_000_000))

let worker = try sandbox.scope(Scope(tools: ["js"])) // [!code highlight]
let result = try await worker.js.exec(
  "const prices = [12, 30]; text(prices[0] + prices[1])")

precondition(result.output == [.text("42")])
```

The worker's run reports `ok` and `42`. The view keeps only the `js` tool, so the worker has no file access.

**Code runs in two ways.** `exec` runs a script to the end. `spawn` lets the harness drive the script with `for await` and answer the calls that the sandbox cannot.

|Question|`exec`|`spawn`|
|---|---|---|
|Who drives the run|The sandbox, to the end|The harness, with `for await`|
|A tool the sandbox supplies|Runs|Runs inside the loop|
|A tool the sandbox lacks|Fails the run with `denied`|Returns to the harness as a pending call|
|Snapshot and replay|No|Yes|

A harness uses `spawn` to keep its own permission checks, journal and dispatch. It supplies cheap tools such as files to the sandbox and answers the model-facing tools itself. [Exec and spawn](#exec-spawn) shows both modes on one script, and [manual cells](#manual) covers the loop, deterministic cells and replay.

> **Where to go next**
>
> [Create a sandbox](#sandbox) covers the owner. [Tools](#tools) covers what a sandbox can run. [Exec and spawn](#exec-spawn) covers the two ways to run code.
