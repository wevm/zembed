# Recovery

The snapshot describes the cell. Only the application can establish whether an external operation finished. Keep a durable journal alongside each snapshot.

1. Record the tenant, run, call ID, operation and input before dispatch. Persist the matching snapshot and the record of intent before starting the effect.
2. Commit the reply or error before delivering it to the cell. Record delivery order separately from call IDs. Save the next checkpoint with its journal position.
3. At recovery, match the pending call to the journal. Deliver a recorded outcome once. If intent exists without an outcome, report uncertainty and reconcile before continuing.

![Match the snapshot to the journal. A recorded outcome resumes the call. Missing outcomes require reconciliation.](/recovery.svg)

Restoring a session does not reattach [listeners](#events) or restore [private files](#files). Rebuild host state separately. If output reached a consumer after the last checkpoint, the same output can appear again. Track delivery independently of tool completion.

**Example: resume a waiting turn.** Assume the journal contains a refusal. The host restores the session and delivers that refusal without calling the service again. The example keeps the checkpoint in memory.

```js
// Save the session while a request is pending.
import { Os } from 'zembed'

await using os = await Os.create()
const session = os.js.session.create()
const turn = session.spawn({ source: 'await tools.approve()' })
const id = turn.state.pending[0].id
const snapshot = session.snapshot()
session.close()

const restored = os.js.session.restore({ snapshot })
try {
  const active = restored.current
  if (active?.state.pending[0]?.id !== id) throw Error('Mismatched call')
  console.log(active.reject({ id, message: 'Declined' }).status)
} finally {
  restored.close()
}
```

```zig
// A turn checkpoint also carries the session.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
const id = save: {
    var session = try os.js.session.create(.{});
    defer session.deinit();
    var turn = try session.spawn(.{ .source = "await tools.approve()" });
    defer turn.deinit();
    try turn.snapshot(&bytes.writer);
    break :save turn.state().pending[0].id;
};
var restored = try os.js.session.restoreScoped(bytes.written(), .{ .read = &.{} });
defer restored.deinit();
var active = restored.current() orelse return error.MissingTurn;
defer active.deinit();
if (active.state().pending[0].id != id) return error.MismatchedCall;
try active.reject(.{ .id = id, .message = "Declined" });
std.debug.assert(active.state().status == .failed);
```

```rust
// With the web feature, pass grants after the limits.
let mut session = os.js.new_session()?;
let mut turn = session.spawn("await tools.approve()")?;
let id = turn.state().pending.first().ok_or("Missing call")?.id();
let bytes = turn.snapshot()?;
drop(turn);
drop(session);
let mut grants = zembed::Grants::default();
grants.read = Some(vec![]);
let mut restored = os.js.session().restore_scoped(&bytes, zembed::Limits::default(), grants)?;
let mut active = restored.current().ok_or("Missing turn")?;
assert_eq!(active.state().pending.first().map(zembed::Call::id), Some(id));
assert_eq!(active.reject(id, "Declined")?.status, zembed::Status::Failed);
```

The guest does not catch the refusal, so the turn ends with `failed`. A durable host must also verify the run, operation and input.

**Example: a crash after an append.** In the [process recovery suite](https://github.com/wevm/zembed/blob/c36c110/tests/sdk/crash.ts), a worker appends `42` to a host file and records the reply. A peer appends `B` while the worker is down. Delivering the recorded reply preserves `42B`. Repeating the append produces `42B42`. Restoring old file contents loses `B`.

> **Application contract**
>
> The [host contract](https://github.com/wevm/zembed/tree/c36c110/specs/javascript/032-sandbox) assigns durable records, tenant identity and snapshot authentication to the application. The SDK does not provide a database.
