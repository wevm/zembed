# Core concepts

Six terms describe every part of Zembed. Each later page builds on them.

|Term|Meaning|
|---|---|
|Sandbox|The object the application creates. It owns the files, the tools and every run, and only it can close them.|
|Tool|A named set of actions, such as `js` for JavaScript, `fs` for files or `market` for an application action.|
|Permissions|What the tools may reach: file paths, environment variables and network hosts.|
|Limits|How much work and memory one run may use.|
|Result|What every run returns: a status and the output emitted before the stop.|
|View|A narrower handle on the same sandbox, made with `scope`, that the application passes to one task.|

**Tools implement, permissions grant and limits bound.** Installing a tool makes it callable. Permissions decide which paths, variables and hosts it reaches. Limits decide when a run stops. The JavaScript `lib` option selects language APIs and grants nothing.

The host is the application that embeds the sandbox. The guest is the script it runs. A guest reaches the same tools as the host under `sandbox`, so the two call the same actions.

**Example: configure each part.** The sandbox restricts writes to `/work/out` and caps fuel. A view for one worker keeps only JavaScript, and the worker totals an order.

```ts
// Each option maps to one term above.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { fuel: 1_000_000 },
  permissions: { read: ['/work'], write: ['/work/out'] },
})

const worker = sandbox.scope({ tools: ['js'] }) // [!code highlight]
const source =
  'const prices = [12, 30]; text(prices[0] + prices[1])'
const result = await worker.js.exec(source)

console.log(result.status, result.output)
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
const source = "const prices = [12, 30]; text(prices[0] + prices[1])";
var result = try worker.js.exec(source, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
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

let scope = sandbox::Scope::default().tools(vec!["js".into()]);
let worker = sandbox.scope(scope)?; // [!code highlight]
let source = "const prices = [12, 30]; text(prices[0] + prices[1])";
let result = worker.js.exec(source).await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The worker's run reports `ok` and `42`. The view keeps only the `js` tool, so the worker has no file access.

> **Where to go next**
>
> [Create a sandbox](#sandbox) covers the owner. [Tools](#tools) covers what a sandbox can run.
