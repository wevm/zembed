# Files and network

Set `sandbox` on the JavaScript program for manual cells and sessions. These grants govern host resources, not the [private filesystem](#programs). A fresh `sandbox.js.exec` does not inherit these grants. In the TypeScript SDK, pass `sandbox: {}` at creation to remove host file and network access from one session.

In a Node image, supply `sandbox.fs.provider` for synchronous file requests. Define `read` and `write` separately as lists of absolute guest paths. Keep the provider bound to the intended workspace.

|Operation|Provider request|
|---|---|
|Read or list|`read` or `list` with `path`. File payloads use base64.|
|Change contents|`write` or `append` with `path` and `data`.|
|Change the tree|`mkdir` or `remove` with `path`. A `rename` carries `from` and `to`.|

Check resolved targets, including symlinks and both ends of a rename. Finish a mutation before returning. The guest’s private files do not grant access to files on the host.

In Zig and Rust, the JavaScript program’s `sandbox` field supplies the workspace callback, `cwd`, environment values and path lists. Omitted fields in `Grants` inherit access. Use empty lists to remove names or paths, and false to disable individual data sources.

For simple HTTPS GET requests, the TypeScript SDK accepts exact hostnames in `sandbox.net.allow` on Web and Node images. The driver checks each redirect and omits ambient credentials. Native SDKs use an explicit [custom program](#programs) for network access.

**Example: expose one read-only file.** The provider returns the base64 encoding of `42` for `/work/count` and no other path.

```js
// No host directory or write grant is necessary.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  programs: [javascript({ lib: ['node'], sandbox: { fs: {
    read: ['/work/count'],
    provider(request) {
      if (request.op === 'read' && request.path === '/work/count')
        return { kind: 'file', data: 'NDI=' }
      return { kind: 'none' }
    },
  } } })],
})
const cell = sandbox.js.spawn({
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
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .programs = &.{sdk.javascript(.{ .sandbox = .{
        .fs = File.read, .read = &.{"/work/count"},
    } })},
});
defer sandbox.deinit();
var cell = try sandbox.js.spawn(.{
    .source = "text(require('fs').readFileSync('/work/count', 'utf8'))",
});
defer cell.deinit();
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// Enable the node feature for require('fs').
let mut program = sandbox::JavaScriptOptions::default();
program.sandbox.read = vec!["/work/count".into()];
program.sandbox.fs = Some(std::sync::Arc::new(|req| {
    if req.get("op")? != "read" || req.get("path")? != "/work/count" {
        return None;
    }
    Some(zembed::json!({"kind":"file", "data":"NDI="}))
}));
let sandbox = Sandbox::with_program(program)?;
let cell = sandbox.js.spawn("text(require('fs').readFileSync('/work/count', 'utf8'))")?;
assert_eq!(cell.state().events, [zembed::Event::Output(
    zembed::Output::Text("42".into())
)]);
```

The cell emits `42`. The provider never opens a host file.

> **Environment**
>
> In the TypeScript Node image, `sandbox.env` names the host variables to copy at start. Keep the list narrow. The [SDK integration examples](https://github.com/wevm/zembed/tree/f602298/bindings/ts/src/Cell.test.ts) include real workspace operations.
