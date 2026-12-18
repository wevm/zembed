# Recovery

A [checkpoint](#manual) preserves a standalone cell at a wait from `next()`. The Brain keeps a durable journal beside it. Only the journal or the external service can confirm whether a Hand finished the work.

1. **Record intent.** Commit the checkpoint, journal position and authorized requests in one transaction. Check the previous generation to exclude competing workers. Scope each call ID to its tenant and run.
2. **Release the cell.** Close the cell and sandbox. Send a Hand only its request and stable operation ID. A Hand never needs the checkpoint, conversation or sandbox.
3. **Record the outcome.** Match the operation ID and input before accepting a reply. If the outcome is unknown, reconcile with the service. Never retry solely because a reply went missing.
4. **Resume the outer cell.** Pass the checkpoint and recorded replies in delivery order. The first `next()` continues the guest. Commit the next wait or final result before retiring the previous generation.

**One commit for the Brain.** Without a store, `checkpoint()` captures the private tree and edits over pinned read-only mounts. Restore into a fresh sandbox with the same grants, tools and mount versions. Omit seed files. A crash before the next commit discards unpublished edits.

**Separate commits with a store.** Suppose a guest appends a line and the Brain crashes before the next checkpoint. The old checkpoint now fails with `stale-snapshot`. Check the committed file before recovery. Restarting the source could append the line twice.

**Checkpoints across releases.** A checkpoint records three things: its byte format, the sandbox spec version and the engine fingerprint. A release resumes a checkpoint whose three fields match its own. It refuses any other before the guest runs, so no call repeats and no file changes.

The spec version moves only when a resumed run would behave differently, such as a new fuel charge, operation ID or shell call order. Package releases that keep behavior keep it. Read it as `Sandbox.specVersion`, `sdk.spec_version`, `zembed::SPEC_VERSION` or `Bounds.specVersion`.

The fingerprint moves when the engine's bytecode, heap layout or built-in realm changes. A shell or Python checkpoint holds no realm, so it records no fingerprint and survives those releases.

|Refusal|Cause|What to do|
|---|---|---|
|`format`|An older or newer checkpoint layout|Finish the run with the release that wrote it, or replay it from the journal.|
|`spec-version`|A behavior change between the two releases|The same. The [versioning spec](https://github.com/wevm/zembed/blob/main/specs/core/010-versioning/README.md) lists what moves it.|
|`fingerprint`|An engine change under a JavaScript realm|The same. A checkpoint without a JavaScript realm never refuses for this reason.|

TypeScript throws `Errors.IncompatibleError` with code `incompatible` and the `reason` above. Rust returns `Error::Incompatible`, Swift throws `HostError.incompatible`, and Zig returns one of `sdk.Incompatible`. Zembed never migrates an old checkpoint. Store the spec version beside each checkpoint to drain old runs before an upgrade.

**Example: quote an order again after an upgrade.** The stored checkpoint carries the previous release's format byte. The restore refuses it before the guest runs, so the worker starts the order over from its source.

```ts
// Start the order over when another release wrote its checkpoint.
import { Errors, Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const order = `
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`
using saved = sandbox.js.spawn(order)
await saved.next()
const checkpoint = await saved.checkpoint()
checkpoint[3] = 0x34 // The format byte the previous release wrote.

using resumed = (() => {
  try {
    return sandbox.js.restore({ checkpoint })
  } catch (error) {
    // [!code highlight:3]
    if (!(error instanceof Errors.IncompatibleError)) throw error
    console.log(error.reason) // format
    return sandbox.js.spawn(order)
  }
})()
```

```zig
// Start the order over when another release wrote its checkpoint.
const checkpoint = save: {
    var saved = try sandbox.js.spawn(order, .{});
    defer saved.deinit();
    _ = try saved.next();
    break :save try saved.checkpoint();
};
defer init.gpa.free(checkpoint);
checkpoint[3] = '4'; // The format byte the previous release wrote.

const restored = sandbox.js.restoreCheckpoint(checkpoint, &.{});
var resumed = restored catch |err| switch (err) {
    // [!code highlight:4]
    error.IncompatibleFormat => again: {
        std.debug.print("{t}\n", .{err}); // IncompatibleFormat
        break :again try sandbox.js.spawn(order, .{});
    },
    else => return err,
};
defer resumed.deinit();
```

```rust
// Start the order over when another release wrote its checkpoint.
let mut checkpoint = {
    let mut saved = sandbox.js.spawn(order)?;
    saved.next().await?;
    saved.checkpoint()?
};
// The format byte the previous release wrote.
*checkpoint.get_mut(3).ok_or("short checkpoint")? = b'4';

let restored = sandbox.js.restore_checkpoint(&checkpoint, &[]);
let mut resumed = match restored {
    // [!code highlight:4]
    Err(Error::Incompatible(reason @ Incompatibility::Format)) => {
        writeln!(io::stdout(), "{reason:?}")?; // Format
        sandbox.js.spawn(order)?
    }
    other => other?,
};
```

```swift
// Start the order over when another release wrote its checkpoint.
var checkpoint: [UInt8]
do {
  let saved = try sandbox.js.spawn(order)
  _ = try await saved.next()
  checkpoint = try saved.checkpoint()
}
// The format byte the previous release wrote.
checkpoint[3] = UInt8(ascii: "4")

let resumed: Cell
do {
  resumed = try sandbox.js.restore(checkpoint: checkpoint)
// [!code highlight:3]
} catch HostError.incompatible(let reason) where reason == .format {
  print(reason)  // format
  resumed = try sandbox.js.spawn(order)
}
```

The restarted order waits on `tools.freight` again, and answering it with 7 returns 55. A real store reads the bytes back instead of editing them.

**Protect effects between waits.** A registered action runs automatically and can run again after a crash. A synchronous action can even run before a file write in the same step commits. Reserve these actions for pure work or services that deduplicate requests.

For other effects, leave the request for the Brain. Authenticate checkpoints and replies against the tenant, run and generation. The checkpoint checksum detects damage only.

The [coding agent](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/brain.ts) leaves both `model.edit` and `ci.test` for the Brain. It commits each wait and its request to the same SQLite record. The test runner receives one source file, the base revision and an operation ID.

**Recover by tenant and run ID.** Supply the source only for a new run. The [journal](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/support/Journal.ts) checks the base revision, the record signature and the current generation before it advances.

| Last commit | Next step |
| --- | --- |
| `ready` | Claim the request. Only the worker that wins the claim can send it. |
| `claimed` | Look up the provider's receipt. Without a matching outcome, stop with `uncertain`. |
| `answered` | Restore a fresh sandbox and deliver the recorded reply. Never send the request again. |
| Final result | Return it without opening a sandbox. |

Each provider needs a durable claim and receipt under the same operation ID. Authenticate both connections. Keep keys outside the databases. A signature detects changes to a record. It cannot detect rollback of the entire database or hide its contents.

**Sessions use [snapshots](#snapshots).** A session snapshot keeps the JavaScript realm. The host must also preserve its grants, workspace and results.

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
> A checkpoint preserves the wait. Only the Hand or its service can deduplicate an external effect after a lost reply.
