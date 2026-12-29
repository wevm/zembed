# Backends

A backend keeps files in host storage, such as a project directory, a database or an object store.

```mermaid
flowchart LR
  op["File call"] --> route["Longest<br/>mount prefix"]
  route --> root["Root backend"]
  route --> ro["Read-only mount"]
  route --> gh["GitHub repository"]
  route --> live["Live mount"]
```

Pass the backend to the `fs` tool. The host API, guest `tools.fs` and the [Node library](#node-fs) then read the same storage. The runtime keeps no copy, so an outside change reaches the next read. A backend answers seven calls on paths relative to its root, listed in the [backend contract](#backend-contract). Set `root` to show it at another absolute path, such as `/project`.

**Mounts.** Set `mounts` to show several backends at their own paths beside the private `/work` tree. A path reaches the mount with its longest whole-segment prefix, so `/repos/app` never serves `/repos/application`. A mount point appears in its parent's listing. A rename across mounts fails with `cross-device`, and removing a mount point fails with `busy`. Creation rejects `mounts` with `backend`, and [permissions](#permissions) apply on top of every backend.

**Example: keep an invoice report in a map.** A script writes a total, and then the storage corrects the file outside the runtime.

```ts
// Keep /work in a Map. Each key is a path relative to /work.
import { Runtime } from 'zembed'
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

await using runtime = await Runtime.create({
  tools: [fs({ backend })], // [!code highlight]
})

await runtime.js.exec(`
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
`)

const total = entries.get('/report/total.txt') as Uint8Array // [!code highlight]
console.log(new TextDecoder().decode(total)) // 4200
entries.set('/report/total.txt', new TextEncoder().encode('3900'))
console.log(await runtime.fs.readFile('report/total.txt', 'utf8'))
// 3900
```

```zig
// Keep /work in a map. Null marks a directory, and / is implicit.
const Memory = struct {
    gpa: std.mem.Allocator,
    files: std.StringArrayHashMapUnmanaged(?[]u8) = .empty,
    const Failure = sdk.Runtime.Filesystem.Failure;

    fn deinit(self: *@This()) void {
        for (self.files.keys(), self.files.values()) |key, value| {
            self.gpa.free(key);
            if (value) |data| self.gpa.free(data);
        }
        self.files.deinit(self.gpa);
    }

    fn backend(self: *@This()) sdk.Runtime.Filesystem.Backend {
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
        entries: *sdk.Runtime.Filesystem.Entries,
    ) Failure!void {
        const self = from(context);
        const base = if (std.mem.eql(u8, path, "/")) "" else path;
        for (self.files.keys(), self.files.values()) |key, value| {
            if (key.len <= base.len + 1) continue;
            if (!std.mem.startsWith(u8, key, base)) continue;
            if (key[base.len] != '/') continue;
            const name = key[base.len + 1 ..];
            if (std.mem.findScalar(u8, name, '/') != null) continue;
            const kind: sdk.Runtime.Filesystem.Kind =
                if (value == null) .directory else .file;
            try entries.add(name, kind);
        }
    }

    fn stat(
        context: ?*anyopaque,
        path: []const u8,
    ) Failure!sdk.Runtime.Filesystem.Stat {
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.fs(.{ .backend = memory.backend() })}, // [!code highlight]
});
defer runtime.deinit();

var run = try runtime.js.exec(
    \\await tools.fs.mkdir('report')
    \\const cents = 1999 + 2201
    \\await tools.fs.writeFile('report/total.txt', String(cents))
, .{});
defer run.deinit();

const total = "/report/total.txt";
std.debug.print("{s}\n", .{memory.files.get(total).?.?}); // 4200 // [!code highlight]
try memory.put(total, try init.gpa.dupe(u8, "3900"));
var buffer: [8]u8 = undefined;
const data = try runtime.fs.readFile(.{
    .path = "report/total.txt",
    .buffer = &buffer,
});
std.debug.print("{s}\n", .{data}); // 3900
```

```rust
// Keep /work in a map. None marks a directory, and / is implicit.
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use zembed::runtime::files::backend::{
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
let runtime = Runtime::with_tool(runtime::FsOptions {
    backend: Some(storage.clone()), // [!code highlight]
    ..Default::default()
})?;

runtime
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
    runtime.fs.read_file_utf8(b"report/total.txt").await?,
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
let runtime = try await Runtime.with(fs(backend: storage)) // [!code highlight]

_ = try await runtime.js.exec(
  """
  await tools.fs.mkdir('report')
  const cents = 1999 + 2201
  await tools.fs.writeFile('report/total.txt', String(cents))
  """)

let total = "/report/total.txt"
precondition(storage[total] == .some(Array("4200".utf8))) // [!code highlight]
storage[total] = .some(Array("3900".utf8))
let reread = try await runtime.fs.readFile("report/total.txt", encoding: "utf8")
precondition(reread == "3900")
```

The storage holds `4200` under `/report/total.txt`, with no `/work` prefix. After the storage writes `3900`, the host's next read returns `3900`.

**Read-only mounts keep edits private.** A backend without `write` never changes, such as a repository at a pinned commit. The runtime keeps writes, removals, renames and metadata changes there in its private tree. A file moves by copy, and a directory moves by redirect without reading its files. A removed path stays hidden. A store accepts only read-only mounts and saves those edits.

**Changes travel as records.** `runtime.fs.changes(mount)` returns the private edits and the backend's `version`. `runtime.fs.apply(mount, changes, { base })` merges another runtime's record, all or none. `base` is the record the other runtime started from. A path both sides changed differently returns `conflict` and changes nothing. A [checkpoint](#snapshots) keeps edits over a read-only mount with a stable version.

**GitHub repositories.** `github({ owner, repo, ref, token, preload, fetch })` from `zembed/backends` mounts a repository read-only. Create pins the ref's commit and loads the file list in one Git Trees call. Each file loads on first read, checked against its blob SHA. `preload` loads matching files during create for synchronous readers such as `readFileSync`. A missing repository fails create with `not-found`. TypeScript sends each request through `fetch`, which defaults to the global one. A tree that GitHub truncates loads one directory at a time.

**Git history.** `history: 50` adds a read-only `.git` with the newest 50 commits, up to 1000. `git log`, `diff`, `show`, `status` and `commit` then work on the mount. Create lists 100 commits per request. An older tree or file loads when a command first needs it, and `git status` downloads nothing.

HEAD is detached at the pinned commit, and history ends just past the listed commits. `git log -- path` compares every listed commit, so its first run can send many requests. Truncated repositories fail create with `storage`. A commit with headers the API omits, such as a merged tag, shows UTC times.

**Large repositories.** On an asynchronous mount, one script reads at most 8 MiB from its files, with Git objects counted at a third more. Past that, it fails with `limit`. `git status` fits 10,000 files. Run larger commands in separate scripts, or on a hand.

**Pushing stays with the host.** The shell has no Git transport. After `git add` or `git commit`, the record from `changes()` also holds files under `/.git`. Leave them out before writing the record into a real checkout: a guest's `.git/config` or hook could run code there. The host then commits the edits itself.

**Live mounts.** `live({ maxBytes, worker, binding })` leaves a mount to one outside worker, which owns its files and effect journal. Guest calls receive `Denied` there. Only the host reaches the worker, through `runtime.fs.claim(mount)`, which fences every older session with a new epoch. Each effect reads, appends or replaces one file under a caller-stable ID. A retry returns the saved reply, and a changed request under that ID fails with `conflict`.

**Example: append to a notes log.** The host claims `/notes`, and the append reaches the worker.

```ts
// Append to a notes log that an outside worker owns.
import { Runtime } from 'zembed'
import { live } from 'zembed/backends'
import { fs } from 'zembed/tools'

let log = new Uint8Array()
await using runtime = await Runtime.create({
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

const session = await runtime.fs.claim('/notes') // [!code highlight]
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/notes", .live = .{
        .max_bytes = 1024,
        .worker = .{ .execute = Log.execute },
    } }} })},
});
defer runtime.deinit();

const session = try runtime.fs.claim("/notes"); // [!code highlight]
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
use zembed::runtime::files::live::{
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

let runtime = Runtime::with_tool(runtime::FsOptions {
    mounts: vec![(
        "/notes".into(),
        Arc::new(zembed::backends::live(
            1024,
            Log(Mutex::default()),
        )),
    )],
    ..Default::default()
})?;

let session = runtime.fs.claim("/notes").await?; // [!code highlight]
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

let runtime = try await Runtime.with(
  fs(mounts: [
    "/notes": live(maxBytes: 1024, worker: Log())
  ]))

let session = try await runtime.fs.claim("/notes") // [!code highlight]
let reply = try await session.execute(
  LiveRequest(
    id: "note-1", path: "/notes/log", op: .append,
    bytes: Array("Paid invoice 42".utf8)))
print(String(decoding: reply.bytes, as: UTF8.self)) // Paid invoice 42
```

The reply holds `Paid invoice 42`. A retry with ID `note-1` returns the saved reply if the worker keeps a journal.

> **Host directories**
>
> The runtime sends only canonical paths below `/`, without `.` or `..` components. A backend over a host directory still checks symlinks before it follows one.
