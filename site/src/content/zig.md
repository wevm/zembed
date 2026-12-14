# Zig

Use Zig 0.17.1 and expose the dependency’s `sdk` module to the host. Pass the application allocator and `Io` to `sdk.Os.create`. Register tool names with a callback and keep its context alive until shutdown.

Release each result after reading its output. Use `defer os.deinit()` to release the owner. The SDK exchanges tool inputs and answers as JSON bytes.

Add the dependency with `zig fetch --save git+https://github.com/wevm/zembed.git`. Import its `sdk` module into the executable. The Zig tabs run inside `main(init: std.process.Init)` with the imports from [Getting started](#install).

`Os.JavaScriptOptions` sets `storage_bytes`, `max_report_bytes` and `restore_memory_bytes` on the program. Cell `Limits` also accept a `seed`. A registered seed takes precedence over a cell request. Keep a session at a stable address while a turn borrows it.

**Example: restrict a native run to one tool.**

```sh
# Run the native examples from the repository root.
zig build examples
```

The [OS example](https://github.com/wevm/zembed/blob/f602298/examples/os.zig) registers `price` and `hold`. These lines from `main` restrict the view to one tool.

```zig
    // Drop hold before sharing the view.
    const view = try os.scope(.{ .tools = &.{"price"} });
    var result = try view.js.exec(.{ .source = "text(2 * await tools.price())" });
    defer result.deinit();
```

The tool returns `.value = "21"`. Those two bytes encode a JSON number. The program prints `42`, then closes the owner during a pending call. The active request returns `.cancelled` and the next run on the view returns `error.Closed`.

> **Manual cells**
>
> The [SDK example](https://github.com/wevm/zembed/blob/f602298/examples/sdk.zig) covers manual calls and snapshots.
