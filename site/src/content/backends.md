# Backends

A backend keeps the virtual filesystem in host storage instead of the sandbox's in-memory tree. A harness can point an agent at a real project directory, a database or an object store. Every file call then reads and writes that storage directly.

Pass the backend to the `fs` tool: `fs({ backend })` in TypeScript, `sdk.fs(.{ .backend = ... })` in Zig `sandbox::FsOptions { backend }` in Rust and `fs(backend:)` in Swift. The host API, guest `tools.fs` and the [Node library](#node-fs) then read the same bytes. A change the storage makes outside the sandbox reaches the next read, since the sandbox keeps no copy.

A backend answers seven calls on paths relative to its root, `/work` by default. The sandbox sends `/work/src/a` as `/src/a` and the root as `/`. The root must stat as a directory. The sandbox builds every other operation, such as `cp`, `glob` and guarded edits, from these calls.

|Call|Contract|
|---|---|
|`read(path)`|Return a file's bytes.|
|`write(path, data)`|Create or replace a file. The parent exists.|
|`list(path)`|Return each entry's name and kind, in any order.|
|`stat(path)`|Return the kind and size, with size zero for a directory.|
|`mkdir(path)`|Create one directory. The parent exists.|
|`remove(path)`|Remove a file or an empty directory.|
|`rename(path, target)`|Move a path, replacing a file or an empty directory at the target.|

**Root.** Set `root` to show the backend at another absolute path, such as the host's own project path: `fs({ backend, root: '/project' })`, `.root` in Zig and `root` in Rust. The working directory, default permissions, seeds, capabilities and Node's `process.cwd()` follow the root. Only a backend can move the root, so the in-memory tree and stores keep `/work`.

**Mounts.** Set `mounts` to show several backends at their own paths beside the private `/work` tree: `fs({ mounts: { '/repos/app': app } })`, `.mounts` in Zig and `mounts` in Rust. The default permissions cover `/work` and every mount.

A path reaches the mount whose path is its longest whole-segment prefix, so `/repos/app` never serves `/repos/application`. No path falls through to another mount. A mount point appears in its parent's listing, and a directory above the mounts lists only what leads to a grant.

A rename or a link across two mounts fails with `cross-device` (`EXDEV` in the guest) before either side changes. A file copy reads one side and writes the other. Removing or renaming a mount point fails with `busy` (`EBUSY`). Creation rejects `mounts` with `backend` or a store.

A refusal names its reason. TypeScript throws an error whose `code` is `ENOENT`, `EEXIST`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY`, `EACCES`, `EXDEV` or `EBUSY`, and a guest call rejects with the same `code`. Zig returns the matching `Failure` error, and Rust the matching `Failure` variant. Any other failure reports `storage`, and the sandbox never retries a failed call.

**Read-only backends.** A backend without `write` stays read-only, such as a repository at a pinned commit. Leave out `write`, `mkdir`, `remove` and `rename` in TypeScript, set them to null in Zig, or return `true` from `read_only` in Rust. The sandbox keeps every write, removal and rename on that backend in its private tree, so the backend never changes.

A file moves by copy. A directory the backend holds cannot move and fails with `cross-device`, as in Linux overlayfs, so `cp -r` and `rm -r` replace it. A removed path stays hidden, and a directory made again in its place lists only its new entries.

`sandbox.fs.changes(mount)` returns the edits: `files` with their bytes, `directories` the backend lacks, `deleted` paths and the backend's `version`. `sandbox.fs.apply(mount, changes)` sets edits the same way, such as the files another machine changed. It removes the deleted paths first, then makes the directories and writes the files. Zig names them `fs.changes` and `fs.apply`, and Rust `fs.changes` and `fs.apply`.

```ts
// Edit a pinned repository, then read the edits back.
import { Sandbox } from 'zembed'
import { fs } from 'zembed/tools'

const files = new Map([['/README.md', 'Prices\n']])
await using sandbox = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/repo': {
          list: () => [{ name: 'README.md', type: 'file' }],
          read: (path) => new TextEncoder().encode(files.get(path)),
          stat: (path) =>
            path === '/'
              ? { size: 0, type: 'directory' }
              : { size: files.get(path)!.length, type: 'file' },
          version: 'c0ffee',
        },
      },
    }),
  ],
})

await sandbox.fs.appendFile('/repo/README.md', 'Total: 42\n')
const changes = await sandbox.fs.changes('/repo') // [!code highlight]
console.log(Object.keys(changes.files), changes.version)
// [ '/README.md' ] c0ffee
```

**Later answers.** A backend may answer after a wait, as a database or a remote API would. A TypeScript backend returns a promise, a Rust backend returns `Answer::Later` from `Backend::call`, and a Swift backend conforms to `AsyncBackend`. The host API, guest `tools.fs` and `node:fs/promises` wait for the answer. The sandbox keeps each answer, so each backend call runs once.

A synchronous Node call such as `readFileSync` cannot wait. On a path whose answer has not landed, it throws `EAGAIN` before any effect, and the backend loads the answer meanwhile. A read, list or stat answer then serves later calls, synchronous ones too, until the next change through a backend. Zig backends answer synchronously.

**GitHub repositories.** `github({ owner, repo, ref, token, preload, fetch })` from `zembed/backends` mounts a repository read-only. The core pins the ref's commit and loads the file list with one recursive Git Trees call. Each file loads on its first read from that commit, checked against its blob SHA. `changes` reports the commit as `version`.

The pin happens during create, so listings and `stat` answer at once. `preload` lists globs whose files load during create, for synchronous readers such as `readFileSync`. A synchronous Node read of another file throws `EAGAIN` until an asynchronous read loads it. A missing repository fails create with `not-found`.

TypeScript sends each request through `fetch`, which defaults to the global one. Rust takes `zembed::backends::github(Repository, fetch)` and creates through `Sandbox::create_async`. Swift takes `GitHub(Repository(...))` over `URLSession` by default, and every Swift create is async. Zig takes `sdk.github.GitHub.init` with a `Fetcher`, and its create pins at once. A tree GitHub truncates loads one directory at a time.

**Live mounts.** `live({ binding, maxBytes, worker })` from `zembed/backends` leaves a mount to one outside worker, which owns its files, revisions and effect journal. Guest `tools.fs`, Node `fs` and the shell receive `Denied` there, and a rename across it fails with `cross-device`. Zig sets `.live` on the mount, Rust calls `zembed::backends::live` and Swift calls `live(binding:maxBytes:worker:)`.

Only the host reaches the worker, through `sandbox.fs.claim(mount)`. A claim asks for the view's read and write rights on the mount and fences every older session with a new epoch. Each effect reads, appends or replaces one file and carries a caller-stable ID. A retry of the same request returns the saved reply at its original position, and a changed request under that ID fails with `conflict`.

The core checks the binding before and after each worker call, so a worker that reports another workspace never delivers its reply. It also rejects paths outside the mount, `.` and `..` components, and bodies past `maxBytes`, at most 16 MiB. `Live.decide` returns the decision a worker applies within its transaction, as the core computes it in every SDK.

**Example: keep a notes log with a live worker.** The worker saves each reply under its ID, so watch the retry of `note-1`.

```ts
// Leave /notes to a worker that saves each reply under its ID.
import { Sandbox } from 'zembed'
import { live } from 'zembed/backends'
import { fs } from 'zembed/tools'

const binding = {
  incarnation: '1',
  provider: 'local',
  tenant: 'team',
  workspace: 'notes',
}
const saved = new Map<
  string,
  { bytes: Uint8Array; revision: number }
>()
let log = { bytes: new Uint8Array(), revision: 1 }
await using sandbox = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/notes': live({
          binding,
          maxBytes: 1024,
          worker: {
            binding: () => binding,
            claim: () => 1,
            execute: (_, request) => {
              const prior = saved.get(request.id)
              if (prior) return prior
              const bytes = [...log.bytes, ...request.bytes]
              log = {
                bytes: new Uint8Array(bytes),
                revision: log.revision + 1,
              }
              saved.set(request.id, log)
              return log
            },
          },
        }),
      },
    }),
  ],
})

const session = await sandbox.fs.claim('/notes') // [!code highlight]
const note = {
  bytes: new TextEncoder().encode('Paid invoice 42\n'),
  id: 'note-1',
  op: 'append',
  path: '/notes/log',
} as const
await session.execute(note)
const retry = await session.execute(note) // [!code highlight]
console.log(retry.revision) // 2
```

```zig
// Leave /notes to a worker that saves each reply under its ID.
const live = sdk.live;
const notes: live.Binding = .{
    .tenant = "team",
    .provider = "local",
    .workspace = "notes",
    .incarnation = "1",
};
const Notes = struct {
    log: [256]u8 = undefined,
    len: usize = 0,
    revision: u32 = 1,
    saved: [32]u8 = undefined,
    saved_len: usize = 0,

    fn binding(_: ?*anyopaque, _: std.mem.Allocator) live.Error!live.Binding {
        return notes;
    }

    fn claim(_: ?*anyopaque, _: live.Binding, _: live.Grants) live.Error!u32 {
        return 1;
    }

    // The example holds one saved reply, for its one ID.
    fn execute(
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        _: u32,
        request: live.Request,
    ) live.Error!live.Reply {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const saved = self.saved[0..self.saved_len];
        if (!std.mem.eql(u8, saved, request.id)) {
            @memcpy(self.log[self.len..][0..request.bytes.len], request.bytes);
            self.len += request.bytes.len;
            self.revision += 1;
            @memcpy(self.saved[0..request.id.len], request.id);
            self.saved_len = request.id.len;
        }
        const bytes = try arena.dupe(u8, self.log[0..self.len]);
        return .{ .bytes = bytes, .revision = self.revision };
    }
};
var worker: Notes = .{};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/notes", .live = .{
        .binding = notes,
        .max_bytes = 1024,
        .worker = .{
            .context = &worker,
            .binding = Notes.binding,
            .claim = Notes.claim,
            .execute = Notes.execute,
        },
    } }} })},
});
defer sandbox.deinit();

var arena: std.heap.ArenaAllocator = .init(init.gpa);
defer arena.deinit();
const session = try sandbox.fs.claim("/notes"); // [!code highlight]
const note: live.Request = .{
    .id = "note-1",
    .path = "/notes/log",
    .op = .append,
    .bytes = "Paid invoice 42\n",
};
_ = try session.execute(arena.allocator(), note);
const retry = try session.execute(arena.allocator(), note); // [!code highlight]
std.debug.print("{d}\n", .{retry.revision}); // 2
```

```rust
// Leave /notes to a worker that saves each reply under its ID.
use std::sync::{Arc, Mutex};
use zembed::sandbox::files::live::{
    Answer, Binding, Grants, Op, Reply, Request, Worker,
};
use zembed::{Sandbox, backends, sandbox};

fn notes() -> Binding {
    Binding {
        tenant: "team".into(),
        provider: "local".into(),
        workspace: "notes".into(),
        incarnation: "1".into(),
    }
}

#[derive(Default)]
struct Notes(Mutex<(Reply, Vec<(String, Reply)>)>);

impl Worker for Notes {
    fn binding(&self) -> Answer<Binding> {
        Answer::Now(Ok(notes()))
    }
    fn claim(&self, _: &Binding, _: Grants) -> Answer<u32> {
        Answer::Now(Ok(1))
    }
    fn execute(&self, _: u32, request: &Request) -> Answer<Reply> {
        let mut state = self.0.lock().unwrap();
        let (log, saved) = &mut *state;
        if let Some((_, prior)) =
            saved.iter().find(|(id, _)| *id == request.id)
        {
            return Answer::Now(Ok(prior.clone()));
        }
        log.bytes.extend_from_slice(&request.bytes);
        log.revision += 1;
        saved.push((request.id.clone(), log.clone()));
        Answer::Now(Ok(log.clone()))
    }
}

let worker = Notes::default();
worker.0.lock().unwrap().0.revision = 1;
let sandbox = Sandbox::create(sandbox::Create {
    tools: vec![
        sandbox::FsOptions {
            mounts: vec![(
                "/notes".into(),
                Arc::new(backends::live(notes(), 1024, worker)),
            )],
            ..Default::default()
        }
        .into(),
    ],
    ..Default::default()
})?;

let session = sandbox.fs.claim("/notes").await?; // [!code highlight]
let note = Request {
    id: "note-1".into(),
    path: "/notes/log".into(),
    op: Op::Append,
    bytes: b"Paid invoice 42\n".to_vec(),
    expected_revision: None,
};
session.execute(&note).await?;
let retry = session.execute(&note).await?; // [!code highlight]
println!("{}", retry.revision); // 2
```

```swift
// Leave /notes to a worker that saves each reply under its ID.
import Zembed

let notes = LiveBinding(
  tenant: "team", provider: "local", workspace: "notes",
  incarnation: "1")

actor Notes: LiveWorker {
  var log = LiveReply(bytes: [], revision: 1)
  var saved: [String: LiveReply] = [:]

  func binding() async throws -> LiveBinding { notes }
  func claim(
    _ expected: LiveBinding, grants: LiveGrants
  ) async throws -> UInt32 { 1 }
  func execute(
    epoch: UInt32, _ request: LiveRequest
  ) async throws -> LiveReply {
    if let prior = saved[request.id] { return prior }
    log = LiveReply(
      bytes: log.bytes + request.bytes, revision: log.revision + 1)
    saved[request.id] = log
    return log
  }
}

let sandbox = try await Sandbox.with(
  fs(mounts: [
    "/notes": live(binding: notes, maxBytes: 1024, worker: Notes())
  ]))

let session = try await sandbox.fs.claim("/notes") // [!code highlight]
let note = LiveRequest(
  id: "note-1", path: "/notes/log", op: .append,
  bytes: Array("Paid invoice 42\n".utf8))
_ = try await session.execute(note)
let retry = try await session.execute(note) // [!code highlight]
print(retry.revision) // 2
```

The retry returns revision 2 again, and the log holds `Paid invoice 42` once.

**Metadata.** A backend keeps no [metadata](#files). `stat` and `lstat` report mode `0o100644` for a file and `0o040755` for a directory, owner and group 0, and every time at the sandbox clock. `chmod`, `chown`, `utimes`, `symlink` and `link` fail with `unsupported`, and `readlink` with `invalid-path`.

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
            });
        }
        match self.map().get(path) {
            Some(Some(data)) => Ok(Stat {
                kind: Kind::File,
                size: data.len() as u64,
            }),
            Some(None) => Ok(Stat {
                kind: Kind::Directory,
                size: 0,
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
