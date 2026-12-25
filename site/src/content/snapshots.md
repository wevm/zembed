# Checkpoints and snapshots

A checkpoint saves a cell at a wait, so another runtime can restore it and continue.

```mermaid
flowchart LR
  a["Worker A"] -->|"wait"| cp["Checkpoint"]
  cp -->|"restore"| b["Worker B"]
  b -->|"next()"| done["Continues"]
```

`checkpoint()` at a wait from `next()` keeps the pending calls, output, remaining budgets, timer policy and unread answers. A raw `snapshot()` copies one JavaScript realm with its promises, stack, [context](#inputs) and fuel. A snapshot holds no host authority, so the restoring [view](#scopes) supplies files, variables and tools.

**Restore with replies in delivery order.** Restore checks each reply against the saved wait before the guest runs. A duplicate or unknown ID fails with `unknown-call`, and a partial list leaves the other calls open.

**Example: resume an order when its freight quote arrives.** The checkpoint keeps the subtotal and the unanswered request together.

```ts
// Save the order before requesting freight.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
using order = runtime.js.spawn(`
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`)

const { id } = (await order.next())!.pending[0]!
const checkpoint = await order.checkpoint() // [!code highlight]

// [!code highlight:4]
using resumed = runtime.js.restore({
  checkpoint,
  replies: [{ id, value: 7 }],
})
await resumed.next()

const result = resumed.result
if (result?.status === 'ok') console.log(result.value) // 55
```

```zig
// Save the order before requesting freight.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
defer runtime.deinit();
const id, const checkpoint = save: {
    var order = try runtime.js.spawn(
        \\const subtotal = 48
        \\return subtotal + await tools.freight('Lisbon')
    , .{});
    defer order.deinit();
    const wait = (try order.next()).?;
    break :save .{ wait.pending[0].id, try order.checkpoint() }; // [!code highlight]
};
defer init.gpa.free(checkpoint);

// [!code highlight:3]
var resumed = try runtime.js.restoreCheckpoint(checkpoint, &.{
    .{ .resolve = .{ .id = id, .value = "7" } },
});
defer resumed.deinit();
_ = try resumed.next();

var result = try resumed.result(null);
defer result.deinit();
try std.testing.expectEqualStrings("55", result.value.?);
```

```rust
// Save the order before requesting freight.
use zembed::{Reply, Runtime, json};

let runtime = Runtime::new()?;
let (id, checkpoint) = {
    let mut order = runtime.js.spawn(
        "const subtotal = 48
         return subtotal + await tools.freight('Lisbon')",
    )?;
    let wait = order.next().await?.ok_or("missing wait")?;
    let id = wait.pending.first().ok_or("missing quote")?.id();
    (id, order.checkpoint()?) // [!code highlight]
};

// [!code highlight:8]
let mut resumed = runtime.js.restore_checkpoint(
    &checkpoint,
    &[Reply::Resolve {
        id,
        value: json!(7),
        now: None,
    }],
)?;
resumed.next().await?;

let result = resumed.result().ok_or("missing order")??;
assert_eq!(result.value, Some(json!(55)));
```

```swift
// Save the order before requesting freight.
import Zembed

let runtime = try await Runtime.create()
let id: UInt32
let checkpoint: [UInt8]
do {
  let order = try runtime.js.spawn("""
    const subtotal = 48
    return subtotal + await tools.freight('Lisbon')
    """)
  id = try await order.next()!.pending[0].id
  checkpoint = try order.checkpoint() // [!code highlight]
}

// [!code highlight:3]
let resumed = try runtime.js.restore(
  checkpoint: checkpoint, replies: [.resolve(id, 7)]
)
_ = try await resumed.next()

let result = try resumed.result()!.get()
precondition(result.value == 55)
```

The first `next()` delivers the quote, and the order totals `55`. Without replies, `next()` returns the original calls.

**Restore into a fresh runtime with the same tools, grants and mounts.** Without a store, the checkpoint carries the private files. A different workspace, mount version or tool declaration fails with `stale-snapshot`. Capture outside a wait fails with `not-paused`.

**Save the outer cell.** When a shell or Python child waits, the outer `next()` returns its request. Answer the distinct IDs in the outer `pending` list.

**Example: quote a parcel without sharing the order.** The shell starts Python, and the harness sees only the freight request for Lisbon.

```ts
// Quote the destination without passing the carrier the order.
import { Runtime } from 'zembed'
import { python, sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [sh(), python()],
})
using order = runtime.sh.spawn(`
  python -c 'print(48 + int(tools.freight("Lisbon")))'`)

for await (const state of order) {
  const call = state.pending[0]!
  if (
    call.type === 'tool' &&
    call.name === 'freight' &&
    call.input === 'Lisbon'
  )
    order.resolve({ id: call.id, value: '7' }) // [!code highlight]
  else order.reject({ id: call.id, message: 'No quote' })
}

console.log(order.result?.value?.stdout.trim()) // 55
```

```zig
// Quote the destination without passing the carrier the order.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{ sdk.sh(), sdk.python() },
});
defer runtime.deinit();
var order = try runtime.sh.spawn(
    \\python -c 'print(48 + int(tools.freight("Lisbon")))'
, .{});
defer order.deinit();

while (try order.next()) |state| {
    const call = state.pending[0];
    if (std.mem.eql(u8, call.tool, "freight") and
        std.mem.eql(u8, call.input, "\"Lisbon\""))
    {
        try order.resolve(.{ .id = call.id, .value = "\"7\"" }); // [!code highlight]
    } else try order.reject(.{ .id = call.id, .message = "No quote" });
}

var result = try order.result(null);
defer result.deinit();
try std.testing.expectEqualStrings(
    \\{"exitCode":0,"stderr":"","stdout":"55\n"}
, result.value.?);
```

```rust
// Quote the destination without passing the carrier the order.
use zembed::{Call, Runtime, runtime};

let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![runtime::sh(), runtime::python()]),
)?;
let mut order = runtime.sh.spawn(
    r#"python -c 'print(48 + int(tools.freight("Lisbon")))'"#,
)?;

while let Some(state) = order.next().await? {
    let call = state.pending.first().ok_or("missing quote")?;
    let id = call.id();
    if matches!(call, Call::Tool { tool, input, .. }
        if tool == "freight" && input == "Lisbon")
    {
        order.resolve(id, "7")?; // [!code highlight]
    } else {
        order.reject(id, "No quote")?;
    }
}

let result = order.result().ok_or("missing order")??;
assert_eq!(
    result.value.as_ref().and_then(|v| v.get("stdout")),
    Some(&zembed::json!("55\n"))
);
```

```swift
// Quote the destination without passing the carrier the order.
import Zembed

let runtime = try await Runtime.create(Create(tools: [sh(), python()]))
let order = try runtime.sh.spawn("""
  python -c 'print(48 + int(tools.freight("Lisbon")))'
  """)

while let state = try await order.next() {
  let call = state.pending[0]
  if case .tool(let id, "freight", .string("Lisbon"), _) = call {
    try order.resolve(id, "7") // [!code highlight]
  } else {
    try order.reject(call.id, "No quote")
  }
}

let result = try order.result()!.get()
precondition(result.value?["stdout"] == "55\n")
```

Python adds the quote to the subtotal, and the shell prints `55`.

**Exchange edits at a live wait.** On a [read-only mount](#backends), apply a Hand's edits with `runtime.fs.apply('/repo', edits, { base })` before answering. `apply` changes every file or none, and a conflict leaves the runtime as it was.

**Example: approve a refund after restore.** The original cell closes while it waits, and the restored copy receives the approval.

```ts
// Save a waiting cell, close it, and answer its call after restore.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const original = runtime.js.spawn(
  `text(await tools.approve('refund 1042'))`,
)
const snapshot = original.snapshot() // [!code highlight]
original.close()

const resumed = runtime.js.restore({ snapshot }) // [!code highlight]
const call = resumed.state.pending[0]!

const state = resumed.resolve({ id: call.id, value: 'approved' })
console.log(state.status, state.events)
// ok [{ text: 'approved', type: 'text' }]
```

```zig
// Save a waiting cell, close it, and answer its call after restore.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var original = try runtime.js.spawn(
        "text(await tools.approve('refund 1042'))",
        .{},
    );
    defer original.deinit();
    try original.snapshot(&bytes.writer); // [!code highlight]
}

var resumed = try runtime.js.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
const call = resumed.state().pending[0];

try resumed.resolve(.{ .id = call.id, .value = "\"approved\"" });
std.debug.print("{s}\n", .{resumed.state().events[0].output.text});
// approved
```

```rust
// Save a waiting cell, close it, and answer its call after restore.
use zembed::{Event, Output};
let mut original = runtime
    .js
    .spawn("text(await tools.approve('refund 1042'))")?;
let bytes = original.snapshot()?; // [!code highlight]
drop(original);

let mut resumed = runtime.js.restore(&bytes)?; // [!code highlight]
let id = resumed.state().pending[0].id();

let state = resumed.resolve(id, "approved")?;
assert_eq!(
    state.events,
    [Event::Output(Output::Text("approved".into()))]
);
```

```swift
// Save a waiting cell, release it, then answer after restore.
// [!code highlight:3]
let bytes = try runtime.js
  .spawn("text(await tools.approve('refund 1042'))")
  .snapshot()

let resumed = try runtime.js.restore(bytes) // [!code highlight]
let id = resumed.state.pending[0].id

let state = try resumed.resolve(id, "approved")
precondition(state.events == [.output(.text("approved"))])
```

The restored cell still waits on `approve`. After the answer it emits `approved` and ends with `ok`.

> **Keep it with the Brain**
>
> Authenticate the bytes against the tenant and run, since the checksum detects damage only. Store them with the journal of external calls, as [Recovery](#recovery) describes.
