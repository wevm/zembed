# Embedding with Zig

Use Zig 0.17.1 and expose the dependency’s `sdk` module to the host. Pass the application allocator and `Io` to `sdk.Os.create`. Register tool names with a callback and keep its context alive until shutdown.

Release each result after reading its output. Use `defer os.deinit()` to release the owner. The SDK exchanges tool inputs and answers as JSON bytes.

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
