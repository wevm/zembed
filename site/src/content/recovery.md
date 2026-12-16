# Recovery

A harness can survive a worker crash between a tool call and its answer. A [snapshot](#snapshots) describes the cell, but only the application knows whether an external effect finished, so it keeps a durable journal beside each snapshot.

1. **Record intent before dispatch.** Write the tenant, run, call ID, operation and input, with the matching snapshot, before starting the effect.
2. **Commit the reply before delivery.** Store the reply or error before passing it to the cell. Save the next snapshot with its journal position.
3. **Match the pending call at recovery.** Restore the snapshot and find each pending call in the journal. Deliver a recorded outcome once.
4. **Never rerun a call because restore failed.** If intent exists without an outcome, report the uncertainty and reconcile with the external system first.

**Example: deliver a recorded refusal after restore.** The first worker saves a session while a refund call is pending. A replacement worker restores it and delivers the recorded refusal without calling the payment service again.

```ts
// Save a session at a wait, then answer the restored turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
const turn = session.spawn(`await tools.refund('order 1042')`)
const id = turn.state.pending[0]!.id
const snapshot = session.snapshot()
session.close()

const restored = sandbox.js.session.restore({ snapshot }) // [!code highlight]
// [!code highlight:4]
const state = restored.current!.reject({
  id,
  message: 'Declined',
})
console.log(state.status) // failed
```

```zig
// Save a session at a wait, then answer the restored turn.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
const id = save: {
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    var turn = try session.spawn(
        "await tools.refund('order 1042')",
        .{},
    );
    defer turn.deinit();
    try turn.snapshot(&bytes.writer);
    break :save turn.state().pending[0].id;
};

var restored = try sandbox.js.session.restore(bytes.written()); // [!code highlight]
defer restored.deinit();
var active = restored.current() orelse return error.MissingTurn;
defer active.deinit();

try active.reject(.{ .id = id, .message = "Declined" }); // [!code highlight]
std.debug.print("{t}\n", .{active.state().status}); // failed
```

```rust
// Save a session at a wait, then answer the restored turn.
let mut session = sandbox.js.new_session()?;
let mut turn = session.spawn("await tools.refund('order 1042')")?;
let id = turn.state().pending[0].id();
let bytes = turn.snapshot()?;
drop(turn);
drop(session);

let mut restored = sandbox.js.session().restore(&bytes)?; // [!code highlight]
let mut active = restored.current().ok_or("Missing turn")?;

let state = active.reject(id, "Declined")?; // [!code highlight]
assert_eq!(state.status, zembed::Status::Failed);
```

```swift
// Save a session at a wait, then answer the restored turn.
let session = try sandbox.js.session.create()
let turn = try session.spawn("await tools.refund('order 1042')")
let id = turn.state.pending[0].id
let bytes = try turn.snapshot()

let restored = try sandbox.js.session.restore(bytes) // [!code highlight]
guard let active = try restored.current() else {
  fatalError("Missing turn")
}

let state = try active.reject(id, "Declined") // [!code highlight]
precondition(state.status == .failed)
```

The guest does not catch the refusal, so the turn ends with `failed`. The example keeps only the call ID as its journal. A durable host also checks the run, the operation and the input against its journal.

> **Application contract**
>
> The application owns external call records, tenant identity and snapshot authentication. Zembed guarantees only that a restore never dispatches a pending call again.
