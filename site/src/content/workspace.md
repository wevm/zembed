# Files and network

The host, guest `fs` and the Node library share the same private `/work` directory by default. Each fresh run starts with new globals. A write persists until the sandbox closes.

```js
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// Read a host seed through Node, then save the result through the guest tool.
await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['node'] })] })
await sandbox.fs.writeText('price', '21')
await sandbox.js.exec(`
  import { readFile } from 'node:fs/promises'
  const price = await readFile('price', 'utf8')
  await sandbox.fs.writeFile('total', String(2 * Number(price)))
`)
console.log(await sandbox.fs.readFile('total', 'utf8')) // 42
```

```zig
// Build with -Dlib=node to read through Node.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{ .path = "/work/price", .data = "21" }},
});
defer sandbox.deinit();
var result = try sandbox.js.exec(
    \\import { readFile } from 'node:fs/promises'
    \\const price = await readFile('price', 'utf8')
    \\await sandbox.fs.writeFile('total', String(2 * Number(price)))
, .{});
defer result.deinit();
var buf: [2]u8 = undefined;
const total = try sandbox.fs.readFile(.{ .path = "total", .buffer = &buf });
try std.testing.expectEqualStrings("42", total);
```

```rust
// Enable the node feature to read through Node.
let sandbox = Sandbox::create(sandbox::Create::default()
    .files(vec![("/work/price".into(), b"21".to_vec())]))?;
sandbox.js.exec("import { readFile } from 'node:fs/promises'
    const price = await readFile('price', 'utf8')
    await sandbox.fs.writeFile('total', String(2 * Number(price)))").await?;
assert_eq!(sandbox.fs.read_file(b"total", None)?, b"42");
```

**Node filesystem compatibility.**

The table compares the Node image with [Node 26.13.1](https://nodejs.org/download/release/v26.13.1/docs/api/fs.html). The same adapter serves `require`, static imports and dynamic imports, with or without the `node:` prefix.

|Promise methods|Private volume behavior|
|---|---|
|`access`, `appendFile`, `copyFile`, `cp`, `mkdir`, `mkdtemp`, `open`, `readFile`, `readdir`, `realpath`, `rename`, `rm`, `rmdir`, `stat`, `truncate`, `unlink`, `writeFile`|Files and directories share the volume. Handles belong to one realm. The synchronous bridge limits each JSON message to 1 MiB.|
|`chmod`, `lchmod`, `utimes`, `lutimes`, `lstat`|Metadata belongs to the adapter. The volume does not persist permissions or timestamps.|
|`chown`, `lchown`, `link`, `readlink`, `symlink`|No persistent ownership or link semantics. `symlink` reports `ENOSYS`.|
|`glob`|Use `await sandbox.fs.glob('**/*.txt')` on the guest tool. It supports `*`, `?` and whole-component `**` within a bounded scan.|
|`mkdtempDisposable`, `opendir`, `statfs`, `watch`|Unavailable.|

With an asynchronous TypeScript store, use the guest `fs` tool. Even the Node promise methods use the synchronous bridge, which refuses private store access before a write.

**Host storage.**

Pass a backend to the `fs` tool to keep files in host storage instead of the private tree. The host, guest `sandbox.fs` and Node `fs` then read the same bytes. A change the storage makes outside the sandbox reaches the next read.

A backend answers seven synchronous calls: `read`, `write`, `list`, `stat`, `mkdir`, `remove` and `rename`. Paths are relative to the root, so `/work/src/a` arrives as `/src/a`, and `/` must stat as a directory. Throw Node codes such as `ENOENT`. Any other failure reports `storage`.

Set `root` to show the backend at another absolute path, such as the host's own project path. The working directory and the default permissions follow it. Only a backend can move the root.

Creation rejects a backend with a store, since edits through a backend keep no receipts. Versions name the bytes, so an edit after a reset to the same bytes commits.

```js
// Keep /work in a host directory. Check symlinks before trusting a path.
import * as nodeFs from 'node:fs'
import { join } from 'node:path'
import { Sandbox } from 'zembed'
import { fs, javascript } from 'zembed/tools'

const root = nodeFs.mkdtempSync('/tmp/work-')
const at = (path) => join(root, path)
const type = (stats) => (stats.isDirectory() ? 'directory' : 'file')
await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node'] }), fs({ backend: {
    list: (path) => nodeFs.readdirSync(at(path)).map((name) =>
      ({ name, type: type(nodeFs.statSync(join(at(path), name))) })),
    mkdir: (path) => nodeFs.mkdirSync(at(path)),
    read: (path) => nodeFs.readFileSync(at(path)),
    remove: (path) =>
      nodeFs.statSync(at(path)).isDirectory() ? nodeFs.rmdirSync(at(path)) : nodeFs.unlinkSync(at(path)),
    rename: (path, target) => nodeFs.renameSync(at(path), at(target)),
    stat: (path) => ({ size: nodeFs.statSync(at(path)).size, type: type(nodeFs.statSync(at(path))) }),
    write: (path, data) => nodeFs.writeFileSync(at(path), data),
  } })],
})
await sandbox.js.exec(`require('node:fs').writeFileSync('total', '42')`)
console.log(nodeFs.readFileSync(at('total'), 'utf8')) // 42
```

```zig
// The Memory backend in examples/files.zig keeps paths in a flat map.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .backend = memory.backend(), .root = "/project" }) },
});
defer sandbox.deinit();
```

```rust
// Implement sandbox::files::backend::Backend on host storage.
let sandbox = Sandbox::create(sandbox::Create::default().tools(vec![
    sandbox::javascript(),
    sandbox::FsOptions { backend: Some(std::sync::Arc::new(storage)), root: Some("/project".into()) }.into(),
]))?;
```

**External providers.**

Set `sandbox` on the JavaScript tool for manual cells and sessions. These grants govern host resources, not the [private filesystem](#tools). A fresh `sandbox.js.exec` does not inherit these grants. In the TypeScript SDK, pass `sandbox: {}` at creation to remove host file and network access from one session.

In a Node image, supply `sandbox.fs.provider` for synchronous file requests. Define `read` and `write` separately as lists of absolute guest paths. Keep the provider bound to the intended workspace.

|Operation|Provider request|
|---|---|
|Read or list|`read` or `list` with `path`. File payloads use base64.|
|Change contents|`write` or `append` with `path` and `data`.|
|Change the tree|`mkdir` or `remove` with `path`. A `rename` carries `from` and `to`.|

Check resolved targets, including symlinks and both ends of a rename. Finish a mutation before returning. The guest’s private files do not grant access to files on the host.

In Zig and Rust, the JavaScript tool’s `sandbox` field supplies the workspace callback, `cwd`, environment values and path lists. Omitted fields in `Grants` inherit access. Use empty lists to remove names or paths, and false to disable individual data sources.

For simple HTTPS GET requests, the TypeScript SDK accepts exact hostnames in `sandbox.net.allow` on Web and Node images. The driver checks each redirect and omits ambient credentials. Native SDKs use an explicit [custom tool](#tools) for network access.

**Example: expose one read-only file.** The provider returns the base64 encoding of `42` for `/work/count` and no other path.

```js
// No host directory or write grant is necessary.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node'], sandbox: { fs: {
    read: ['/work/count'],
    provider(request) {
      if (request.op === 'read' && request.path === '/work/count')
        return { kind: 'file', data: 'NDI=' }
      return { kind: 'none' }
    },
  } } })],
})
const cell = sandbox.js.spawn(`text(require('fs').readFileSync('/work/count', 'utf8'))`)
try {
  console.log(cell.state.events)
} finally {
  cell.close()
}
```

```zig
// Build with -Dlib=node. The writer lasts for one request.
const File = struct {
    fn read(_: ?*anyopaque, req: std.json.Value, out: *std.Io.Writer) bool {
        const op = req.object.get("op") orelse return false;
        const path = req.object.get("path") orelse return false;
        if (!std.mem.eql(u8, op.string, "read")) return false;
        if (!std.mem.eql(u8, path.string, "/work/count")) return false;
        out.writeAll(
            \\{"kind":"file","data":"NDI="}
        ) catch return false;
        return true;
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .sandbox = .{
        .fs = File.read, .read = &.{"/work/count"},
    } })},
});
defer sandbox.deinit();
var cell = try sandbox.js.spawn("text(require('fs').readFileSync('/work/count', 'utf8'))", .{});
defer cell.deinit();
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// Enable the node feature for require('fs').
let mut tool = sandbox::JavaScriptOptions::default();
tool.sandbox.read = vec!["/work/count".into()];
tool.sandbox.fs = Some(std::sync::Arc::new(|req| {
    if req.get("op")? != "read" || req.get("path")? != "/work/count" {
        return None;
    }
    Some(zembed::json!({"kind":"file", "data":"NDI="}))
}));
let sandbox = Sandbox::with_tool(tool)?;
let cell = sandbox.js.spawn("text(require('fs').readFileSync('/work/count', 'utf8'))")?;
assert_eq!(cell.state().events, [zembed::Event::Output(
    zembed::Output::Text("42".into())
)]);
```

The cell emits `42`. The provider never opens a host file.

> **Environment**
>
> Pass values to `Sandbox.create({ env })` and narrow them with `scope({ permissions: { env } })`. Node runs read them from `process.env`. The [SDK integration examples](https://github.com/wevm/zembed/tree/f602298/bindings/ts/src/Cell.test.ts) include real workspace operations.
