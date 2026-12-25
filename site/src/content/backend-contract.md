# Backend contract

A [backend](#backends) answers seven calls, and the runtime builds every other file operation from them.

The runtime sends `/work/src/a` as `/src/a` and the root as `/`. The root must stat as a directory. `cp`, `glob` and guarded edits all reduce to these calls.

|Call|Contract|
|---|---|
|`read(path)`|Return a file's bytes.|
|`write(path, data)`|Create or replace a file. The parent exists.|
|`list(path)`|Return each entry's name and kind, in any order.|
|`stat(path)`|Return the kind and size, zero for a directory, and optionally the mode and modification time.|
|`mkdir(path)`|Create one directory. The parent exists.|
|`remove(path)`|Remove a file or an empty directory.|
|`rename(path, target)`|Move a path, replacing a file or an empty directory at the target.|

|Refusal|Guest `code`|
|---|---|
|Not found, exists, not a directory, is a directory, not empty|`ENOENT`, `EEXIST`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY`|
|Denied, cross-device, busy|`EACCES`, `EXDEV`, `EBUSY`|
|Any other failure|`storage`, never retried|

**Operation IDs.** Each change a writable backend receives carries the ID of the guest call that makes it. A `tools.fs` call sends its call's ID, such as `turn-7/2`. A Node file call sends the cell's scope, `#` and the change's number, such as `turn-7#3`. A host `runtime.fs` call sends an empty ID.

**Example: apply each invoice once.** The backend keys a receipt on the operation ID and path.

```ts
// Key each change on its operation ID and path.
import { Runtime } from 'zembed'
import { fs, javascript } from 'zembed/tools'

const invoices = new Map<string, Uint8Array>()
const receipts = new Set<string>()
const missing = () => {
  throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
}

await using runtime = await Runtime.create({
  tools: [
    javascript({ lib: ['node'] }),
    fs({
      backend: {
        list: () => [],
        read: (path) => invoices.get(path) ?? missing(),
        stat: (path) =>
          path === '/' ? { size: 0, type: 'directory' } : missing(),
        // A replay sends a change again under the same ID, so its receipt answers it.
        write(path, data, { operationId }) {
          // [!code highlight]
          if (receipts.has(`${operationId} ${path}`)) return
          receipts.add(`${operationId} ${path}`)
          invoices.set(path, data)
        },
      },
    }),
  ],
})

const cell = runtime.js.spawn(
  `require('node:fs').writeFileSync('invoice', 'paid')`,
  {
    id: 'turn-7',
  },
)
console.log([...receipts]) // [ 'turn-7#1 /invoice' ]
cell.close()
```

```zig
// Key each change on its operation ID and path.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    try receipts(init);
}

fn receipts(init: std.process.Init) !void {
    var ledger: Ledger = .{};
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .backend = ledger.backend() }) },
    });
    defer runtime.deinit();
    var cell = try runtime.js.spawn("require('node:fs').writeFileSync('invoice', 'paid')", .{ .id = "turn-7" });
    defer cell.deinit();
    try std.testing.expectEqualStrings("turn-7#1 /invoice\n", ledger.receipts.buffered());
}

/// One file's storage, which applies a change only once per operation ID and path.
const Ledger = struct {
    const Fs = sdk.Runtime.Filesystem;
    operation: []const u8 = "",
    buffer: [256]u8 = undefined,
    receipts: std.Io.Writer = .fixed(&.{}),
    invoice: [64]u8 = undefined,
    length: ?u32 = null,

    fn of(ctx: ?*anyopaque) *Ledger {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn backend(self: *Ledger) Fs.Backend {
        self.receipts = .fixed(&self.buffer);
        return .{
            .context = self,
            .read = read,
            .list = list,
            .stat = stat,
            .write = write,
            .mkdir = refuse,
            .remove = refuse,
            .rename = move,
            .operation = operate,
        };
    }

    fn operate(ctx: ?*anyopaque, id: []const u8) void {
        of(ctx).operation = id; // [!code highlight]
    }

    fn write(ctx: ?*anyopaque, path: []const u8, data: []const u8) Fs.Failure!void {
        const self = of(ctx);
        var key: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&key, "{s} {s}\n", .{ self.operation, path }) catch return error.Storage;
        // A repeated change finds its receipt and applies nothing.
        if (std.mem.indexOf(u8, self.receipts.buffered(), line) != null) return;
        if (data.len > self.invoice.len) return error.Storage;
        self.receipts.writeAll(line) catch return error.Storage;
        @memcpy(self.invoice[0..data.len], data);
        self.length = @intCast(data.len);
    }

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
        if (!std.mem.eql(u8, path, "/invoice")) return error.NotFound;
        const self = of(ctx);
        const length = self.length orelse return error.NotFound;
        out.writeAll(self.invoice[0..length]) catch return error.Storage;
    }

    fn list(_: ?*anyopaque, _: []const u8, _: *Fs.Entries) Fs.Failure!void {}

    fn stat(ctx: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        if (!std.mem.eql(u8, path, "/invoice")) return error.NotFound;
        return .{ .kind = .file, .size = of(ctx).length orelse return error.NotFound };
    }

    fn refuse(_: ?*anyopaque, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }

    fn move(_: ?*anyopaque, _: []const u8, _: []const u8) Fs.Failure!void {
        return error.Denied;
    }
};
```

```rust
// Key each change on its operation ID and path.
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, PoisonError},
};
use zembed::{
    Runtime, SpawnOptions,
    runtime::{
        self,
        files::backend::{
            Answer, Backend, Entry, Failure, Kind, Reply, Request,
            Stat,
        },
    },
};

/// Invoices by path, and a receipt per change's operation ID and path.
#[derive(Default)]
struct Ledger {
    invoices: Mutex<BTreeMap<String, Vec<u8>>>,
    receipts: Mutex<BTreeSet<String>>,
}

impl Backend for Ledger {
    fn read(&self, path: &str) -> Result<Vec<u8>, Failure> {
        let invoices = self
            .invoices
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        invoices.get(path).cloned().ok_or(Failure::NotFound)
    }

    fn list(&self, _: &str) -> Result<Vec<Entry>, Failure> {
        Ok(Vec::new())
    }

    fn stat(&self, path: &str) -> Result<Stat, Failure> {
        match path {
            "/" => Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            }),
            _ => Err(Failure::NotFound),
        }
    }

    // A replay sends a change again under the same ID, so its receipt answers it.
    fn change(&self, request: &Request, operation: &str) -> Answer {
        let Request::Write(path, data) = request else {
            return Answer::Now(Err(Failure::Denied));
        };
        let mut receipts = self
            .receipts
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        // [!code highlight:7]
        if receipts.insert(format!("{operation} {path}")) {
            let mut invoices = self
                .invoices
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            invoices.insert(path.clone(), data.clone());
        }
        Answer::Now(Ok(Reply::Done))
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let ledger = Arc::new(Ledger::default());
    let backend: Arc<dyn Backend> = ledger.clone();
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::javascript(),
            runtime::Tool::from(runtime::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }),
        ],
        ..Default::default()
    })?;
    runtime.js.spawn_with(
        "require('node:fs').writeFileSync('invoice', 'paid')",
        SpawnOptions {
            id: Some("turn-7".into()),
            ..Default::default()
        },
    )?;
    let receipts = ledger
        .receipts
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert_eq!(
        *receipts,
        BTreeSet::from(["turn-7#1 /invoice".to_owned()])
    );
    let mut stdout = std::io::stdout().lock();
    std::io::Write::write_all(&mut stdout, b"turn-7#1 /invoice\n")?;
    Ok(())
}
```

```swift
// Key each change on its operation ID and path.
import Foundation
import Zembed

/// Invoices by path, and a receipt per change's operation ID and path.
final class Ledger: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var invoices: [String: [UInt8]] = [:]
  private var kept: Set<String> = []
  var receipts: Set<String> { lock.withLock { kept } }

  func read(_ path: String) throws -> [UInt8] {
    try lock.withLock {
      guard let data = invoices[path] else { throw BackendError.notFound }
      return data
    }
  }

  func list(_ path: String) throws -> [BackendEntry] { [] }

  func stat(_ path: String) throws -> BackendStat {
    guard path == "/" else { throw BackendError.notFound }
    return BackendStat(kind: .directory)
  }

  // A replay sends a change again under the same ID, so its receipt answers it.
  func change(_ request: BackendRequest, operation: String) throws -> BackendReply {
    guard case .write(let path, let data) = request else { throw BackendError.denied }
    lock.withLock {
      if kept.insert("\(operation) \(path)").inserted { invoices[path] = data } // [!code highlight]
    }
    return .done
  }
}

let ledger = Ledger()
let runtime = try await Runtime.create(Create(tools: [javascript(), fs(backend: ledger)]))
_ = try runtime.js.spawn(
  "require('node:fs').writeFileSync('invoice', 'paid')", SpawnOptions(id: "turn-7"))
precondition(ledger.receipts == ["turn-7#1 /invoice"])
print("turn-7#1 /invoice")
```

The write lands once under `turn-7#1`, and a replay that sends it again finds the receipt.

**Later answers.** A backend may answer after a wait. TypeScript returns a promise, Rust returns `Answer::Later` and Swift conforms to `AsyncBackend`. The runtime keeps each answer, so each call runs once. On a read-only mount, the shell and Python restart from a journal after a load, so no write repeats. Zig backends answer synchronously.

**Metadata.** `stat` may report a mode and a modification time, and `stat` or `list` may report a symlink. Otherwise files report `0o100644`, directories `0o040755`, times the runtime clock and owner 0. On a writable backend, `chmod`, `chown`, `utimes`, `symlink` and `link` fail with `unsupported`.

**Versions.** A CRC32 of each file's bytes names its version. An edit commits when its observation names the file's current bytes. Creation rejects a backend with a store, since backend edits keep no receipts.

**Change records.** `apply` deletes paths outside moved directories, moves directories, then deletes the rest. It then writes directories, modes, files and links. A record whose `version` differs from the backend's returns `conflict`.

**Live workers.** The core checks the worker's `binding` before and after each call. It rejects paths outside the mount, `.` and `..` components, and bodies past `maxBytes`, at most 16 MiB. A worker shared across processes implements `claim` to fence across them.

> **One call, one change**
>
> A replay sends a change again under the same ID, and one call changes each path once. A backend that keeps a receipt per ID and path applies each change once.
