# Backends

A backend keeps the virtual filesystem in host storage instead of the sandbox's in-memory tree. A harness can point an agent at a real project directory, a database or an object store. Every file call then reads and writes that storage directly.

Pass the backend to the `fs` tool: `fs({ backend })` in TypeScript, `sdk.fs(.{ .backend = ... })` in Zig `sandbox::FsOptions { backend }` in Rust and `fs(backend:)` in Swift. The host API, guest `tools.fs` and the [Node library](#node-fs) then read the same bytes. A change the storage makes outside the sandbox reaches the next read, since the sandbox keeps no copy.

A backend answers seven calls on paths relative to its root, `/work` by default. The sandbox sends `/work/src/a` as `/src/a` and the root as `/`. The root must stat as a directory. The sandbox builds every other operation, such as `cp`, `glob` and guarded edits, from these calls.

|Call|Contract|
|---|---|
|`read(path)`|Return a file's bytes.|
|`write(path, data)`|Create or replace a file. The parent exists.|
|`list(path)`|Return each entry's name and kind, in any order.|
|`stat(path)`|Return the kind and size, with size zero for a directory, and optionally the mode and modification time.|
|`mkdir(path)`|Create one directory. The parent exists.|
|`remove(path)`|Remove a file or an empty directory.|
|`rename(path, target)`|Move a path, replacing a file or an empty directory at the target.|

**Root.** Set `root` to show the backend at another absolute path, such as the host's own project path: `fs({ backend, root: '/project' })`, `.root` in Zig and `root` in Rust. The working directory, default permissions, seeds, capabilities and Node's `process.cwd()` follow the root. Only a backend can move the root, so the in-memory tree and stores keep `/work`.

**Mounts.** Set `mounts` to show several backends at their own paths beside the private `/work` tree: `fs({ mounts: { '/repos/app': app } })`, `.mounts` in Zig and `mounts` in Rust. The default permissions cover `/work` and every mount.

A path reaches the mount whose path is its longest whole-segment prefix, so `/repos/app` never serves `/repos/application`. No path falls through to another mount. A mount point appears in its parent's listing, and a directory above the mounts lists only what leads to a grant.

A rename or a link across two mounts fails with `cross-device` (`EXDEV` in the guest) before either side changes. A file copy reads one side and writes the other. Removing or renaming a mount point fails with `busy` (`EBUSY`).

Creation rejects `mounts` with `backend`. A store accepts only read-only mounts and saves their private edits.

A refusal names its reason. TypeScript throws an error whose `code` is `ENOENT`, `EEXIST`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY`, `EACCES`, `EXDEV` or `EBUSY`, and a guest call rejects with the same `code`. Zig returns the matching `Failure` error, and Rust the matching `Failure` variant. Any other failure reports `storage`, and the sandbox never retries a failed call.

**Read-only backends.** A backend without `write` stays read-only, such as a repository at a pinned commit. Leave out `write`, `mkdir`, `remove` and `rename` in TypeScript, set them to null in Zig, or return `true` from `read_only` in Rust. The sandbox keeps every write, removal and rename on that backend in its private tree, so the backend never changes.

A file moves by copy. A directory the backend holds moves by redirect, as in Linux overlayfs with `redirect_dir`, and reads no file until a read asks for it. A removed path stays hidden, and a directory made again in its place lists only its new entries.

The private tree also keeps `chmod`, `utimes` and `symlink` on a read-only mount. A copied file keeps the backend's mode and times. A link may point into another mount or `/work`. `chown` and hard links fail with `unsupported`.

`sandbox.fs.changes(mount)` returns the edits: `files` with their bytes, `directories` the backend lacks, `deleted` paths and the backend's `version`. It adds `links` with their targets, `modes` for each changed file not at `0o644` and each directory whose mode differs from the backend's, and `moved` directories with their backend paths. Zig names them `fs.changes` and `fs.apply`, and Rust `fs.changes` and `fs.apply`.

`apply` deletes the paths outside every moved directory, moves the directories, then deletes the rest. It then writes directories, modes, files and links. A Hand that writes the record to real storage follows the same order.

`sandbox.fs.apply(mount, changes, { base })` merges a Hand's edits into this sandbox, all or none. `base` is the record the Hand started from, as `changes` returned it. A path the Hand left as `base` showed keeps this sandbox's newer edit.

A path both sides changed differently returns `conflict` with that path and changes nothing. A `version` in either record that differs from the backend's returns `conflict` with no paths. Otherwise `apply` returns `committed` with the changed paths. A store commits every change in one write.

The [TypeScript SDK example](#typescript-sdk) extracts one edit and the repository version. A [checkpoint](#manual) can keep edits over a read-only mount with a stable, nonempty version. Restore requires that same version.

**Later answers.** A backend may answer after a wait, as a database or a remote API would. A TypeScript backend returns a promise, a Rust backend returns `Answer::Later` from `Backend::call`, and a Swift backend conforms to `AsyncBackend`. The host API, guest `tools.fs` and `node:fs/promises` wait for the answer. The sandbox keeps each answer, so each backend call runs once.

The shell and Python wait on a read-only mount too, in `exec` and `spawn`, and so do a guest's `tools.sh.exec` and `tools.py.exec`. After a load, the script starts again and takes each earlier file operation from its journal, so no write repeats.

A spawned cell's answers record each wait, so a replay never loads the file again. A writable backend keeps no journal, so a script fails an unloaded read there with an I/O error.

A synchronous Node call such as `readFileSync` on a path whose answer has not landed stops the cell inside the call. The cell waits on an `fs.load` call, which `exec` and `next()` settle once the backend answers. The call then returns at the same point. A read, list or stat answer serves later calls, synchronous ones too, until the next change through a backend. Zig backends answer synchronously.

**Operation IDs.** Each change a writable backend receives carries the operation ID of the guest call that makes it. A `tools.fs` call sends its call's ID, such as `turn-7/2`. A Node file call sends the cell's scope, `#` and the change's number, such as `turn-7#3`. A host's own `sandbox.fs` call sends an empty ID.

A replay under the run's `id` sends a change again under the same ID, and one call changes each path once. A backend that keeps a receipt per ID and path therefore applies each change once. TypeScript passes `{ operationId }` after each change's arguments, Zig calls the backend's `operation` hook first, and Rust and Swift call `change` with `operation`.

**Example: apply each invoice once.** The backend keys a receipt on the change's operation ID and path, and a repeated change finds it.

```ts
// Key each change on its operation ID and path.
import { Sandbox } from 'zembed'
import { fs, javascript } from 'zembed/tools'

const invoices = new Map<string, Uint8Array>()
const receipts = new Set<string>()
const missing = () => {
  throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
}

await using sandbox = await Sandbox.create({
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

const cell = sandbox.js.spawn(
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
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .backend = ledger.backend() }) },
    });
    defer sandbox.deinit();
    var cell = try sandbox.js.spawn("require('node:fs').writeFileSync('invoice', 'paid')", .{ .id = "turn-7" });
    defer cell.deinit();
    try std.testing.expectEqualStrings("turn-7#1 /invoice\n", ledger.receipts.buffered());
}

/// One file's storage, which applies a change only once per operation ID and path.
const Ledger = struct {
    const Fs = sdk.Sandbox.Filesystem;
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
    Sandbox, SpawnOptions,
    sandbox::{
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
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::Tool::from(sandbox::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }),
        ],
        ..Default::default()
    })?;
    sandbox.js.spawn_with(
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
let sandbox = try await Sandbox.create(Create(tools: [javascript(), fs(backend: ledger)]))
_ = try sandbox.js.spawn(
  "require('node:fs').writeFileSync('invoice', 'paid')", SpawnOptions(id: "turn-7"))
precondition(ledger.receipts == ["turn-7#1 /invoice"])
print("turn-7#1 /invoice")
```

The write lands once under `turn-7#1`, and a replay that sends it again finds the receipt.

**GitHub repositories.** `github({ owner, repo, ref, token, preload, fetch })` from `zembed/backends` mounts a repository read-only. The core pins the ref's commit and loads the file list with one recursive Git Trees call. Each file loads on its first read from that commit, checked against its blob SHA. `changes` reports the commit as `version`.

The pin happens during create, so listings and `stat` answer at once. `preload` lists globs whose files load during create, for synchronous readers such as `readFileSync`. A synchronous Node read of another file waits for its load. A missing repository fails create with `not-found`.

TypeScript sends each request through `fetch`, which defaults to the global one. Rust takes `zembed::backends::github(Repository, fetch)` and creates through `Sandbox::create_async`. Swift takes `GitHub(Repository(...))` over `URLSession` by default, and every Swift create is async. Zig takes `sdk.github.GitHub.init` with a `Fetcher`, and its create pins at once. A tree GitHub truncates loads one directory at a time.

**Live mounts.** `live({ maxBytes, worker, binding })` from `zembed/backends` leaves a mount to one outside worker, which owns its files, revisions and effect journal. Guest `tools.fs`, Node `fs` and the shell receive `Denied` there, and a rename across it fails with `cross-device`. Zig sets `.live` on the mount, Rust calls `zembed::backends::live(max_bytes, worker)` and Swift calls `live(maxBytes:worker:)`. The optional `binding` names the workspace the worker must report, set with `.binding(...)` in Rust. Without it, the core skips the identity check, and a claim receives no expected binding.

Only the host reaches the worker, through `sandbox.fs.claim(mount)`. A claim asks for the view's read and write rights on the mount and fences every older session with a new epoch. Each effect reads, appends or replaces one file and carries a caller-stable ID. A retry of the same request returns the saved reply at its original position, and a changed request under that ID fails with `conflict`.

A worker needs only `execute`. Without `binding`, the core skips the identity check. Without `claim`, the core issues each epoch and fences an older session before its effect reaches the worker, so fencing holds within one sandbox. A worker shared by several sandboxes or processes implements `claim` to fence across them.

The core checks the binding before and after each worker call, so a worker that reports another workspace never delivers its reply. It also rejects paths outside the mount, `.` and `..` components, and bodies past `maxBytes`, at most 16 MiB. `Live.decide` returns the decision a worker applies within its transaction, as the core computes it in every SDK.

**Example: append to a notes log.** The host claims `/notes`, and the append reaches the worker, which returns the file.

```ts
// Append to a notes log that an outside worker owns.
import { Sandbox } from 'zembed'
import { live } from 'zembed/backends'
import { fs } from 'zembed/tools'

let log = new Uint8Array()
await using sandbox = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/notes': live({
          maxBytes: 1024,
          worker: {
            execute: (_, request) => {
              log = new Uint8Array([...log, ...request.bytes])
              return { bytes: log, revision: 2 }
            },
          },
        }),
      },
    }),
  ],
})

const session = await sandbox.fs.claim('/notes') // [!code highlight]
const reply = await session.execute({
  bytes: new TextEncoder().encode('Paid invoice 42'),
  id: 'note-1',
  op: 'append',
  path: '/notes/log',
})
console.log(new TextDecoder().decode(reply.bytes)) // Paid invoice 42
```

```zig
// Append to a notes log that an outside worker owns.
const live = sdk.live;
const Log = struct {
    // The log holds only this append, so the reply returns it.
    fn execute(
        _: ?*anyopaque,
        arena: std.mem.Allocator,
        _: u32,
        request: live.Request,
    ) live.Error!live.Reply {
        const bytes = try arena.dupe(u8, request.bytes);
        return .{ .bytes = bytes, .revision = 2 };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/notes", .live = .{
        .max_bytes = 1024,
        .worker = .{ .execute = Log.execute },
    } }} })},
});
defer sandbox.deinit();

const session = try sandbox.fs.claim("/notes"); // [!code highlight]
const reply = try session.execute(init.arena.allocator(), .{
    .id = "note-1",
    .path = "/notes/log",
    .op = .append,
    .bytes = "Paid invoice 42",
});
std.debug.print("{s}\n", .{reply.bytes}); // Paid invoice 42
```

```rust
// Append to a notes log that an outside worker owns.
use std::sync::{Arc, Mutex};
use zembed::sandbox::files::live::{
    Answer, Op, Reply, Request, Worker,
};

struct Log(Mutex<Vec<u8>>);

impl Worker for Log {
    fn execute(&self, _: u32, request: &Request) -> Answer<Reply> {
        let mut log = self.0.lock().unwrap();
        log.extend_from_slice(&request.bytes);
        Answer::Now(Ok(Reply {
            bytes: log.clone(),
            revision: 2,
        }))
    }
}

let sandbox = Sandbox::with_tool(sandbox::FsOptions {
    mounts: vec![(
        "/notes".into(),
        Arc::new(zembed::backends::live(
            1024,
            Log(Mutex::default()),
        )),
    )],
    ..Default::default()
})?;

let session = sandbox.fs.claim("/notes").await?; // [!code highlight]
let reply = session
    .execute(&Request {
        id: "note-1".into(),
        path: "/notes/log".into(),
        op: Op::Append,
        bytes: b"Paid invoice 42".to_vec(),
        expected_revision: None,
    })
    .await?;
println!("{}", String::from_utf8_lossy(&reply.bytes)); // Paid invoice 42
```

```swift
// Append to a notes log that an outside worker owns.
import Zembed

actor Log: LiveWorker {
  var bytes: [UInt8] = []

  func execute(
    epoch: UInt32, _ request: LiveRequest
  ) async throws -> LiveReply {
    bytes += request.bytes
    return LiveReply(bytes: bytes, revision: 2)
  }
}

let sandbox = try await Sandbox.with(
  fs(mounts: [
    "/notes": live(maxBytes: 1024, worker: Log())
  ]))

let session = try await sandbox.fs.claim("/notes") // [!code highlight]
let reply = try await session.execute(
  LiveRequest(
    id: "note-1", path: "/notes/log", op: .append,
    bytes: Array("Paid invoice 42".utf8)))
print(String(decoding: reply.bytes, as: UTF8.self)) // Paid invoice 42
```

The reply holds `Paid invoice 42`. A retry with ID `note-1` would return the saved reply, if the worker keeps a journal.

**Metadata.** A backend's `stat` may report a mode and a modification time (`mode` and `mtimeMs` in TypeScript, `mode` and `mtime` in nanoseconds in Zig, `mode` and `modified` in Rust and Swift), and `stat` or `list` may report a symlink, whose `read` returns its target. Without them, `stat` and `lstat` report mode `0o100644` for a file and `0o040755` for a directory, and every time at the sandbox clock. Owner and group stay 0. On a writable backend, `chmod`, `chown`, `utimes`, `symlink` and `link` fail with `unsupported`, and `readlink` of a file fails with `invalid-path`.

Versions come from a CRC32 of each file's bytes. An edit whose observation names the same bytes as the file commits, even after a reset to those bytes. Creation rejects a backend together with a [store](#persistence) as `unsupported`, since edits through a backend keep no receipts. [Permissions](#permissions) and `cwd` still apply on top of the backend.

**Example: keep an invoice report in a map.** The backend keeps paths in a map, with a marker for directories. A script writes a total, the host reads it from storage, and then the storage corrects the file outside the sandbox.

```ts
// Keep /work in a Map. Each key is a path relative to /work.
import { Sandbox } from 'zembed'
import type { Files } from 'zembed'
import { fs } from 'zembed/tools'

const entries = new Map<string, Uint8Array | 'directory'>([
  ['/', 'directory'],
])
const fail = (code: string) =>
  Object.assign(new Error(code), { code })
const parent = (path: string) =>
  path.slice(0, path.lastIndexOf('/')) || '/'
const backend: Files.Backend = {
  list: (path) =>
    [...entries]
      .filter(([key]) => key !== '/' && parent(key) === path)
      .map(([key, value]) => ({
        name: key.slice(key.lastIndexOf('/') + 1),
        type: value === 'directory' ? 'directory' : 'file',
      })),
  mkdir(path) {
    if (entries.has(path)) throw fail('EEXIST')
    entries.set(path, 'directory')
  },
  read(path) {
    const value = entries.get(path)
    if (value === undefined) throw fail('ENOENT')
    if (value === 'directory') throw fail('EISDIR')
    return value
  },
  remove(path) {
    if (!entries.delete(path)) throw fail('ENOENT')
  },
  rename(path, target) {
    for (const [key, value] of [...entries])
      if (key === path || key.startsWith(path + '/')) {
        entries.delete(key)
        entries.set(target + key.slice(path.length), value)
      }
  },
  stat(path) {
    const value = entries.get(path)
    if (value === undefined) throw fail('ENOENT')
    if (value === 'directory') return { size: 0, type: 'directory' }
    return { size: value.length, type: 'file' }
  },
  write: (path, data) => void entries.set(path, data),
}

await using sandbox = await Sandbox.create({
  tools: [fs({ backend })], // [!code highlight]
})

await sandbox.js.exec(`
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
`)

const total = entries.get('/report/total.txt') as Uint8Array // [!code highlight]
console.log(new TextDecoder().decode(total)) // 4200
entries.set('/report/total.txt', new TextEncoder().encode('3900'))
console.log(await sandbox.fs.readFile('report/total.txt', 'utf8'))
// 3900
```

```zig
// Keep /work in a map. Null marks a directory, and / is implicit.
const Memory = struct {
    gpa: std.mem.Allocator,
    files: std.StringArrayHashMapUnmanaged(?[]u8) = .empty,
    const Failure = sdk.Sandbox.Filesystem.Failure;

    fn deinit(self: *@This()) void {
        for (self.files.keys(), self.files.values()) |key, value| {
            self.gpa.free(key);
            if (value) |data| self.gpa.free(data);
        }
        self.files.deinit(self.gpa);
    }

    fn backend(self: *@This()) sdk.Sandbox.Filesystem.Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
        };
    }

    fn from(context: ?*anyopaque) *@This() {
        return @ptrCast(@alignCast(context.?));
    }

    fn parent(self: *@This(), path: []const u8) Failure!void {
        const end = std.mem.findScalarLast(u8, path, '/').?;
        if (end == 0) return;
        const entry = self.files.get(path[0..end]) orelse
            return error.NotFound;
        if (entry != null) return error.NotDirectory;
    }

    fn put(
        self: *@This(),
        path: []const u8,
        value: ?[]u8,
    ) Failure!void {
        if (self.files.getPtr(path)) |slot| {
            if (slot.*) |old| self.gpa.free(old);
            slot.* = value;
            return;
        }
        const key = self.gpa.dupe(u8, path) catch
            return error.Storage;
        self.files.put(self.gpa, key, value) catch
            return error.Storage;
    }

    fn read(
        context: ?*anyopaque,
        path: []const u8,
        out: *std.Io.Writer,
    ) Failure!void {
        const entry = from(context).files.get(path) orelse
            return error.NotFound;
        const data = entry orelse return error.IsDirectory;
        out.writeAll(data) catch return error.Storage;
    }

    fn write(
        context: ?*anyopaque,
        path: []const u8,
        data: []const u8,
    ) Failure!void {
        const self = from(context);
        try self.parent(path);
        if (self.files.get(path)) |entry|
            if (entry == null) return error.IsDirectory;
        const copy = self.gpa.dupe(u8, data) catch
            return error.Storage;
        try self.put(path, copy);
    }

    fn list(
        context: ?*anyopaque,
        path: []const u8,
        entries: *sdk.Sandbox.Filesystem.Entries,
    ) Failure!void {
        const self = from(context);
        const base = if (std.mem.eql(u8, path, "/")) "" else path;
        for (self.files.keys(), self.files.values()) |key, value| {
            if (key.len <= base.len + 1) continue;
            if (!std.mem.startsWith(u8, key, base)) continue;
            if (key[base.len] != '/') continue;
            const name = key[base.len + 1 ..];
            if (std.mem.findScalar(u8, name, '/') != null) continue;
            const kind: sdk.Sandbox.Filesystem.Kind =
                if (value == null) .directory else .file;
            try entries.add(name, kind);
        }
    }

    fn stat(
        context: ?*anyopaque,
        path: []const u8,
    ) Failure!sdk.Sandbox.Filesystem.Stat {
        if (std.mem.eql(u8, path, "/"))
            return .{ .kind = .directory };
        const entry = from(context).files.get(path) orelse
            return error.NotFound;
        const data = entry orelse return .{ .kind = .directory };
        return .{ .kind = .file, .size = data.len };
    }

    fn mkdir(context: ?*anyopaque, path: []const u8) Failure!void {
        const self = from(context);
        if (self.files.contains(path)) return error.Exists;
        try self.parent(path);
        try self.put(path, null);
    }

    fn remove(context: ?*anyopaque, path: []const u8) Failure!void {
        const self = from(context);
        for (self.files.keys()) |key| {
            if (key.len <= path.len) continue;
            if (!std.mem.startsWith(u8, key, path)) continue;
            if (key[path.len] == '/') return error.NotEmpty;
        }
        const entry = self.files.fetchSwapRemove(path) orelse
            return error.NotFound;
        self.gpa.free(entry.key);
        if (entry.value) |data| self.gpa.free(data);
    }

    // Move one entry. The example never renames a full directory.
    fn rename(
        context: ?*anyopaque,
        source: []const u8,
        target: []const u8,
    ) Failure!void {
        const self = from(context);
        const entry = self.files.fetchSwapRemove(source) orelse
            return error.NotFound;
        self.gpa.free(entry.key);
        try self.put(target, entry.value);
    }
};
var memory: Memory = .{ .gpa = init.gpa };
defer memory.deinit();
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.fs(.{ .backend = memory.backend() })}, // [!code highlight]
});
defer sandbox.deinit();

var run = try sandbox.js.exec(
    \\await tools.fs.mkdir('report')
    \\const cents = 1999 + 2201
    \\await tools.fs.writeFile('report/total.txt', String(cents))
, .{});
defer run.deinit();

const total = "/report/total.txt";
std.debug.print("{s}\n", .{memory.files.get(total).?.?}); // 4200 // [!code highlight]
try memory.put(total, try init.gpa.dupe(u8, "3900"));
var buffer: [8]u8 = undefined;
const data = try sandbox.fs.readFile(.{
    .path = "report/total.txt",
    .buffer = &buffer,
});
std.debug.print("{s}\n", .{data}); // 3900
```

```rust
// Keep /work in a map. None marks a directory, and / is implicit.
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use zembed::sandbox::files::backend::{
    Backend, Entry, Failure, Kind, Stat,
};

type Map = BTreeMap<String, Option<Vec<u8>>>;

#[derive(Default)]
struct Memory(Mutex<Map>);

impl Memory {
    fn map(&self) -> MutexGuard<'_, Map> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

fn parent(path: &str) -> &str {
    match path.rfind('/') {
        Some(0) | None => "/",
        Some(index) => &path[..index],
    }
}

impl Backend for Memory {
    fn read(&self, path: &str) -> Result<Vec<u8>, Failure> {
        match self.map().get(path) {
            Some(Some(data)) => Ok(data.clone()),
            Some(None) => Err(Failure::IsDirectory),
            None => Err(Failure::NotFound),
        }
    }

    fn write(
        &self,
        path: &str,
        data: &[u8],
    ) -> Result<(), Failure> {
        self.map().insert(path.into(), Some(data.to_vec()));
        Ok(())
    }

    fn list(&self, path: &str) -> Result<Vec<Entry>, Failure> {
        Ok(self
            .map()
            .iter()
            .filter(|(key, _)| parent(key) == path)
            .map(|(key, value)| Entry {
                name: key[key.rfind('/').unwrap_or(0) + 1..].into(),
                kind: if value.is_some() {
                    Kind::File
                } else {
                    Kind::Directory
                },
            })
            .collect())
    }

    fn stat(&self, path: &str) -> Result<Stat, Failure> {
        if path == "/" {
            return Ok(Stat {
                kind: Kind::Directory,
                size: 0,
                ..Stat::default()
            });
        }
        match self.map().get(path) {
            Some(Some(data)) => Ok(Stat {
                kind: Kind::File,
                size: data.len() as u64,
                ..Stat::default()
            }),
            Some(None) => Ok(Stat {
                kind: Kind::Directory,
                size: 0,
                ..Stat::default()
            }),
            None => Err(Failure::NotFound),
        }
    }

    fn mkdir(&self, path: &str) -> Result<(), Failure> {
        let mut map = self.map();
        if map.contains_key(path) {
            return Err(Failure::Exists);
        }
        map.insert(path.into(), None);
        Ok(())
    }

    fn remove(&self, path: &str) -> Result<(), Failure> {
        self.map().remove(path).map(|_| ()).ok_or(Failure::NotFound)
    }

    fn rename(
        &self,
        source: &str,
        target: &str,
    ) -> Result<(), Failure> {
        let mut map = self.map();
        let prefix = format!("{source}/");
        let moved: Vec<String> = map
            .keys()
            .filter(|key| {
                key.as_str() == source || key.starts_with(&prefix)
            })
            .cloned()
            .collect();
        for key in moved {
            let value = map.remove(&key).flatten();
            map.insert(
                format!("{target}{}", &key[source.len()..]),
                value,
            );
        }
        Ok(())
    }
}

let storage = Arc::new(Memory::default());
let sandbox = Sandbox::with_tool(sandbox::FsOptions {
    backend: Some(storage.clone()), // [!code highlight]
    ..Default::default()
})?;

sandbox
    .js
    .exec(
        "
    await tools.fs.mkdir('report')
    const cents = 1999 + 2201
    await tools.fs.writeFile('report/total.txt', String(cents))
        ",
    )
    .await?;

let total = "/report/total.txt";
assert_eq!(storage.map()[total], Some(b"4200".to_vec())); // [!code highlight]
storage.map().insert(total.into(), Some(b"3900".to_vec()));
assert_eq!(
    sandbox.fs.read_file_utf8(b"report/total.txt").await?,
    "3900"
);
```

```swift
// Keep the files in a dictionary. A nil value marks a directory.
final class Memory: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: [UInt8]?] = [:]

  subscript(path: String) -> [UInt8]?? {
    get { lock.withLock { items[path] } }
    set { lock.withLock { items[path] = newValue } }
  }

  func read(_ path: String) throws -> [UInt8] {
    guard let item = self[path] else { throw BackendError.notFound }
    guard let data = item else { throw BackendError.isDirectory }
    return data
  }

  func write(_ path: String, _ data: [UInt8]) throws {
    self[path] = .some(data)
  }

  func list(_ path: String) throws -> [BackendEntry] {
    let prefix = path == "/" ? "/" : path + "/"
    return lock.withLock {
      items.compactMap { key, value in
        let name = key.dropFirst(prefix.count)
        guard key.hasPrefix(prefix), !name.isEmpty,
          !name.contains("/")
        else { return nil }
        return BackendEntry(
          name: String(name),
          kind: value == nil ? .directory : .file)
      }
    }
  }

  func stat(_ path: String) throws -> BackendStat {
    if path == "/" { return BackendStat(kind: .directory) }
    guard let item = self[path] else { throw BackendError.notFound }
    guard let data = item else { return BackendStat(kind: .directory) }
    return BackendStat(kind: .file, size: UInt64(data.count))
  }

  func mkdir(_ path: String) throws {
    if self[path] != nil { throw BackendError.exists }
    self[path] = .some(nil)
  }

  func remove(_ path: String) throws {
    guard self[path] != nil else { throw BackendError.notFound }
    self[path] = nil
  }

  func rename(_ path: String, to target: String) throws {
    lock.withLock {
      for key in items.keys
      where key == path || key.hasPrefix(path + "/") {
        let moved = target + key.dropFirst(path.count)
        items[moved] = items.removeValue(forKey: key)!
      }
    }
  }
}

let storage = Memory()
let sandbox = try await Sandbox.with(fs(backend: storage)) // [!code highlight]

_ = try await sandbox.js.exec(
  """
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
  """)

let total = "/report/total.txt"
precondition(storage[total] == .some(Array("4200".utf8))) // [!code highlight]
storage[total] = .some(Array("3900".utf8))
let reread = try await sandbox.fs.readFile("report/total.txt", encoding: "utf8")
precondition(reread == "3900")
```

The storage holds `4200` under `/report/total.txt`, with no `/work` prefix. After the storage writes `3900` itself, the host's next read returns `3900`.

> **Host directories**
>
> The sandbox sends only canonical paths below `/`, without `.` or `..` components. A backend over a host directory still checks symlinks before it follows one.
