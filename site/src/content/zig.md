# Zig

Use Zig 0.17.1 and expose the dependency’s `sdk` module to the host. Pass the application allocator and `Io` to `sdk.Sandbox.create`. Keep each [action](#programs) callback’s context alive until shutdown.

Release each result after reading its output. Use `defer sandbox.deinit()` to release the owner. The SDK exchanges action inputs and answers as JSON bytes.

Add the dependency with `zig fetch --save git+https://github.com/wevm/zembed.git`. Import its `sdk` module into the executable. The Zig tabs run inside `main(init: std.process.Init)` with the imports from [Getting started](#install).

`Sandbox.JavaScriptOptions` sets `storage_bytes`, `max_report_bytes` and `restore_memory_bytes` on the program. Cell `Limits` also accept a `seed`. A registered seed takes precedence over a cell request. Keep a session at a stable address while a turn borrows it.

**Example: restrict a native run to JavaScript and one custom program.**

```sh
# Run the native examples from the repository root.
zig build examples
```

After registering the [market program](#programs), restrict the view to `js` and `market`.

```zig
// Drop access to the private filesystem.
const view = try sandbox.scope(.{ .programs = &.{ "js", "market" } });
var result = try view.js.exec(.{ .source = "text(2 * await sandbox.market.price())" });
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

The action returns `.value = "21"`. Those two bytes encode a JSON number. The program prints `42`.

> **Manual cells**
>
> The [SDK example](https://github.com/wevm/zembed/blob/main/examples/sdk.zig) covers manual calls and snapshots.
