# Files and network

Set `permissions` and `providers` on the OS for manual cells and sessions. A fresh `os.js.exec` does not inherit these grants. In TypeScript, pass `permissions: {}` to `os.js.session.create` to remove external access from one session.

In a Node image, supply `providers.fs` for synchronous file requests. Set `permissions.fs.read` and `permissions.fs.write` to absolute guest paths. A provider alone grants no access. An image exchange requires both `permissions.exchange: true` and `providers.exchange`.

An explicit permission object also replaces private volume grants. Include `permissions.read` and `permissions.write` for private files. Omit the entire object for private access to `/work` without host access.

|Operation|Provider request|
|---|---|
|Read or list|`read` or `list` with `path`. File payloads use base64.|
|Change contents|`write` or `append` with `path` and `data`.|
|Change the tree|`mkdir` or `remove` with `path`. A `rename` carries `from` and `to`.|

Check resolved targets, including symlinks and both ends of a rename. Finish a mutation before returning. The guest’s private files do not grant access to files on the host.

In Zig and Rust, `Providers` supplies the workspace callback, `cwd` and environment values. `permissions.env` selects names. Omitted fields in the cell's `Grants` inherit access. Use empty lists to remove names or paths, and false to disable individual data sources.

For simple HTTPS GET requests, the TypeScript SDK accepts exact hostnames in `permissions.net` on Web and Node images. The driver checks each redirect and omits ambient credentials. Native SDKs use an explicit [tool](#tools) for network access.

**Example: expose one read-only file.** The provider returns the base64 encoding of `42` for `/work/count` and no other path.

```js
// No host directory or write grant is necessary.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  permissions: { fs: { read: ['/work/count'] } },
  programs: [javascript({ lib: ['node'] })],
  providers: {
    fs(request) {
      if (request.op === 'read' && request.path === '/work/count')
        return { kind: 'file', data: 'NDI=' }
      return { kind: 'none' }
    },
  },
})
const cell = os.js.spawn({
  source: `text(require('fs').readFileSync('/work/count', 'utf8'))`,
})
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
var os = try sdk.Os.create(init.gpa, init.io, .{
    .permissions = .{ .fs = .{ .read = &.{"/work/count"} } },
    .providers = .{ .fs = File.read },
});
defer os.deinit();
var cell = try os.js.spawn(.{
    .source = "text(require('fs').readFileSync('/work/count', 'utf8'))",
});
defer cell.deinit();
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// Enable the node feature for require('fs').
let mut options = os::Create::default();
options.permissions = Some(os::Permissions {
    fs: Some(os::files::Permissions { read: vec!["/work/count".into()], write: vec![] }),
    ..Default::default()
});
options.providers.fs = Some(std::sync::Arc::new(|req| {
    if req.get("op")? != "read" || req.get("path")? != "/work/count" {
        return None;
    }
    Some(zembed::json!({"kind":"file", "data":"NDI="}))
}));
let os = Os::create(options)?;
let cell = os.js.spawn("text(require('fs').readFileSync('/work/count', 'utf8'))")?;
assert_eq!(cell.state().events, [zembed::Event::Output(
    zembed::Output::Text("42".into())
)]);
```

The cell emits `42`. The provider never opens a host file.

> **Environment**
>
> In the TypeScript Node image, `permissions.env` names the host variables to copy at start. Keep the list narrow.
