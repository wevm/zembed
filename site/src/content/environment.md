# Environment and clocks

A run reads the values, clocks and entropy its host passes in, never the host's own environment.

```mermaid
flowchart LR
  values["env values"] --> run["Run"]
  clocks["Host clocks<br/>and entropy"] --> run
  host["Host's own<br/>environment"] -.-x|"never"| run
```

The host passes `env` to `Sandbox.create` as values and copies each one once. Scripts with the Node [library](#libraries) read them from `process.env`. `permissions.env` on a [view](#scopes) keeps only the named variables.

**Example: hide an API key from a script.** A view keeps `REGION` and drops `API_KEY`.

```ts
// Keep the region on a view, then read both in a script.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  env: { API_KEY: 'secret-key', REGION: 'eu-west-1' },
  tools: [javascript({ lib: ['node'] })],
})

const view = sandbox.scope({ permissions: { env: ['REGION'] } }) // [!code highlight]
const result = await view.js.exec(
  'text([process.env.REGION, process.env.API_KEY ?? null])',
)

console.log(result.output)
// [{ text: '["eu-west-1",null]', type: 'text' }]
```

```zig
// Keep the region on a view, then read both in a script.
// Build with -Dlib=node.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .env = &.{
        .{ .name = "API_KEY", .value = "secret-key" },
        .{ .name = "REGION", .value = "eu-west-1" },
    },
    .tools = &.{sdk.javascript(.{ .lib = &.{.node} })},
});
defer sandbox.deinit();

// [!code highlight:3]
const view = try sandbox.scope(.{
    .permissions = .{ .env = &.{"REGION"} },
});
var result = try view.js.exec(
    "text([process.env.REGION, process.env.API_KEY ?? null])",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// ["eu-west-1",null]
```

```rust
// Keep the region on a view, then read both in a script.
// Enable the node feature.
let sandbox = Sandbox::create(sandbox::Create {
    env: [
        ("API_KEY".into(), "secret-key".into()),
        ("REGION".into(), "eu-west-1".into()),
    ]
    .into(),
    tools: vec![
        sandbox::JavaScriptOptions {
            lib: vec![sandbox::Library::Node],
            ..Default::default()
        }
        .into(),
    ],
    ..Default::default()
})?;

let view = sandbox.scope(sandbox::Scope {
    permissions: Some(sandbox::files::Permissions {
        env: Some(vec!["REGION".into()]), // [!code highlight]
        ..Default::default()
    }),
    ..Default::default()
})?;
let result = view
    .js
    .exec("text([process.env.REGION, process.env.API_KEY ?? null])")
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text(r#"["eu-west-1",null]"#.into())]
);
```

```swift
// Keep the region on a view, then read both in a script.
// Build the xcframework with -Dlib=node.
let sandbox = try await Sandbox.create(
  Create(
    tools: [javascript(JavaScriptOptions(lib: [.node]))],
    env: ["API_KEY": "secret-key", "REGION": "eu-west-1"]))

// [!code highlight:2]
let view = try sandbox.scope(
  Scope(permissions: Permissions(env: ["REGION"])))
let result = try await view.js.exec(
  "text([process.env.REGION, process.env.API_KEY ?? null])")

precondition(result.output == [.text(#"["eu-west-1",null]"#)])
```

The script prints `["eu-west-1",null]`, so the key never reaches it.

`Date`, `performance.now()`, `Math.random()` and `crypto` read the host's clocks and entropy by default. Pass `clock` and `random` to replace them, for example with a replay journal. `clock` returns milliseconds, and `random.number()` returns a number in [0, 1). Without `number`, `Math.random()` draws from `random.bytes`.

**Example: replay a recorded clock and random source.** The sources return the values a journal recorded on 1 January 2026.

```ts
// Replay the recorded time and draw, then stamp a receipt.
import { Sandbox } from 'zembed'

// [!code highlight:7]
await using sandbox = await Sandbox.create({
  clock: { monotonic: () => 0, wall: () => 1_767_225_600_000 },
  random: {
    bytes: (length: number) => new Uint8Array(length),
    number: () => 0.25,
  },
})

const result = await sandbox.js.exec(
  'text([new Date().toISOString(), Math.random()])',
)
console.log(result.output)
// [{ text: '["2026-01-01T00:00:00.000Z",0.25]', type: 'text' }]
```

```zig
// Replay the recorded time and draw, then stamp a receipt.
const Journal = struct {
    fn wall(_: ?*anyopaque) f64 {
        return 1_767_225_600_000;
    }
    fn monotonic(_: ?*anyopaque) f64 {
        return 0;
    }
    fn number(_: ?*anyopaque) f64 {
        return 0.25;
    }
    fn bytes(_: ?*anyopaque, out: []u8) bool {
        @memset(out, 0);
        return true;
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    // [!code highlight:2]
    .clock = .{ .wall = Journal.wall, .monotonic = Journal.monotonic },
    .random = .{ .number = Journal.number, .bytes = Journal.bytes },
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    "text([new Date().toISOString(), Math.random()])",
    .{},
);
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
// ["2026-01-01T00:00:00.000Z",0.25]
```

```rust
// Replay the recorded time and draw, then stamp a receipt.
use std::sync::Arc;
let sandbox = Sandbox::create(sandbox::Create {
    // [!code highlight:4]
    clock: Some(zembed::Clock {
        wall: Arc::new(|| 1_767_225_600_000.0),
        monotonic: Arc::new(|| 0.0),
    }),
    random: Some(zembed::Random {
        number: Some(Arc::new(|| 0.25)),
        bytes: Arc::new(|out| {
            out.fill(0);
            true
        }),
    }),
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec("text([new Date().toISOString(), Math.random()])")
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text(
        r#"["2026-01-01T00:00:00.000Z",0.25]"#.into()
    )]
);
```

```swift
// Replay the recorded time and draw, then stamp a receipt.
let sandbox = try await Sandbox.create(
  Create(
    // [!code highlight]
    clock: Clock(wall: { 1_767_225_600_000 }, monotonic: { 0 }),
    random: Random(number: { 0.25 }) { bytes in
      for index in bytes.indices { bytes[index] = 0 }
      return true
    }))

let result = try await sandbox.js.exec(
  "text([new Date().toISOString(), Math.random()])")
precondition(
  result.output == [.text(#"["2026-01-01T00:00:00.000Z",0.25]"#)])
```

The script prints `["2026-01-01T00:00:00.000Z",0.25]`. A manual cell, a session turn and a nested `tools.js.exec` print the same.

> **Raw WebAssembly hosts**
>
> A host that drives `zembed-core.wasm` directly provides the `zembed.host_wall`, `zembed.host_monotonic` and `zembed.host_number` imports. The SDKs provide them already.
