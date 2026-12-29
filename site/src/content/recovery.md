# Recovery

A journal beside each checkpoint lets a new worker deliver each recorded reply once.

```mermaid
flowchart LR
  match["Match call<br/>to journal"] -->|"outcome saved"| deliver["Deliver once"]
  match -->|"intent only"| reconcile["Reconcile"]
```

1. **Record intent.** Commit the [checkpoint](#snapshots), journal position and requests in one transaction. Check the previous generation.
2. **Release the cell.** Close the runtime. Send a Hand only its request and stable operation ID.
3. **Record the outcome.** Match the operation ID and input. If the outcome is unknown, reconcile with the service instead of retrying.
4. **Resume.** Restore with the recorded replies in delivery order, then commit the next wait.

|Last commit|Next step|
|---|---|
|`ready`|Claim the request. Only the winner sends it.|
|`claimed`|Look up the receipt. Without one, stop with `uncertain`.|
|`answered`|Restore and deliver the recorded reply.|
|Final result|Return it without a runtime.|

**The Hand keeps its own receipts.** Save each operation ID with its input before the command starts, and its outcome after it ends. Zembed issues the same `operationId` after a restore, so a resent request finds its receipt.

|Receipt on the Hand|Answer to the same operation ID|
|---|---|
|None|Save the claim, then run the command.|
|Outcome saved|Return the outcome. Run nothing.|
|Claim only|Stop with `uncertain`. The command may have run.|
|Another input|Refuse with `mismatch`.|

**No receipt closes the last gap.** A Hand can die after a command takes effect and before it saves the outcome. Check the effect itself, such as the release or the row, then record what happened. Rerun only commands that are safe to repeat, such as a build.

**A store commits files separately.** If the Brain crashes after a guest appends a line, the old checkpoint fails with `stale-snapshot`. Check the committed file first, since restarting the source could append the line twice.

**A checkpoint resumes only on a matching release.** A mismatched byte `format`, `spec-version` or engine `fingerprint` throws `incompatible` before the guest runs. Zembed never migrates a checkpoint, so finish the run with the old release or replay it.

**Example: quote an order again after an upgrade.** The checkpoint carries the previous release's format byte, so the worker starts over.

```ts
// Start the order over when another release wrote its checkpoint.
import { Errors, Runtime } from 'zembed'

await using runtime = await Runtime.create()
const order = `
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`
using saved = runtime.js.spawn(order)
await saved.next()
const checkpoint = await saved.checkpoint()
checkpoint[3] = 0x34 // The format byte the previous release wrote.

using resumed = (() => {
  try {
    return runtime.js.restore({ checkpoint })
  } catch (error) {
    // [!code highlight:3]
    if (!(error instanceof Errors.IncompatibleError)) throw error
    console.log(error.reason) // format
    return runtime.js.spawn(order)
  }
})()
```

```zig
// Start the order over when another release wrote its checkpoint.
const checkpoint = save: {
    var saved = try runtime.js.spawn(order, .{});
    defer saved.deinit();
    _ = try saved.next();
    break :save try saved.checkpoint();
};
defer init.gpa.free(checkpoint);
checkpoint[3] = '4'; // The format byte the previous release wrote.

const restored = runtime.js.restoreCheckpoint(checkpoint, &.{});
var resumed = restored catch |err| switch (err) {
    // [!code highlight:4]
    error.IncompatibleFormat => again: {
        std.debug.print("{t}\n", .{err}); // IncompatibleFormat
        break :again try runtime.js.spawn(order, .{});
    },
    else => return err,
};
defer resumed.deinit();
```

```rust
// Start the order over when another release wrote its checkpoint.
let mut checkpoint = {
    let mut saved = runtime.js.spawn(order)?;
    saved.next().await?;
    saved.checkpoint()?
};
// The format byte the previous release wrote.
*checkpoint.get_mut(3).ok_or("short checkpoint")? = b'4';

let restored = runtime.js.restore_checkpoint(&checkpoint, &[]);
let mut resumed = match restored {
    // [!code highlight:4]
    Err(Error::Incompatible(reason @ Incompatibility::Format)) => {
        writeln!(io::stdout(), "{reason:?}")?; // Format
        runtime.js.spawn(order)?
    }
    other => other?,
};
```

```swift
// Start the order over when another release wrote its checkpoint.
var checkpoint: [UInt8]
do {
  let saved = try runtime.js.spawn(order)
  _ = try await saved.next()
  checkpoint = try saved.checkpoint()
}
// The format byte the previous release wrote.
checkpoint[3] = UInt8(ascii: "4")

let resumed: Cell
do {
  resumed = try runtime.js.restore(checkpoint: checkpoint)
// [!code highlight:3]
} catch HostError.incompatible(let reason) where reason == .format {
  print(reason)  // format
  resumed = try runtime.js.spawn(order)
}
```

The restore prints `format`, and the restarted order waits on `tools.freight` again.

**Protect effects between waits.** A registered action runs automatically and can run again after a crash. Reserve it for pure work or services that deduplicate, and leave other effects for the Brain.

**Example: deliver a recorded refusal after restore.** A replacement worker restores a session and delivers the refusal without calling the payment service.

```ts
// Save a session at a wait, then answer the restored turn.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const session = runtime.js.session.create()
const turn = session.spawn(`await tools.refund('order 1042')`)
const id = turn.state.pending[0]!.id
const snapshot = session.snapshot()
session.close()

const restored = runtime.js.session.restore({ snapshot }) // [!code highlight]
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
    var session = try runtime.js.session.create(.{});
    defer session.deinit();
    var turn = try session.spawn(
        "await tools.refund('order 1042')",
        .{},
    );
    defer turn.deinit();
    try turn.snapshot(&bytes.writer);
    break :save turn.state().pending[0].id;
};

var restored = try runtime.js.session.restore(bytes.written()); // [!code highlight]
defer restored.deinit();
var active = restored.current() orelse return error.MissingTurn;
defer active.deinit();

try active.reject(.{ .id = id, .message = "Declined" }); // [!code highlight]
std.debug.print("{t}\n", .{active.state().status}); // failed
```

```rust
// Save a session at a wait, then answer the restored turn.
let mut session = runtime.js.new_session()?;
let mut turn = session.spawn("await tools.refund('order 1042')")?;
let id = turn.state().pending[0].id();
let bytes = turn.snapshot()?;
drop(turn);
drop(session);

let mut restored = runtime.js.session().restore(&bytes)?; // [!code highlight]
let mut active = restored.current().ok_or("Missing turn")?;

let state = active.reject(id, "Declined")?; // [!code highlight]
assert_eq!(state.status, zembed::Status::Failed);
```

```swift
// Save a session at a wait, then answer the restored turn.
let session = try runtime.js.session.create()
let turn = try session.spawn("await tools.refund('order 1042')")
let id = turn.state.pending[0].id
let bytes = try turn.snapshot()

let restored = try runtime.js.session.restore(bytes) // [!code highlight]
guard let active = try restored.current() else {
  fatalError("Missing turn")
}

let state = try active.reject(id, "Declined") // [!code highlight]
precondition(state.status == .failed)
```

The guest does not catch the refusal, so the turn ends with `failed`.

> **Application contract**
>
> A checkpoint preserves the wait. Only the Hand or its service can deduplicate an external effect after a lost reply.
