# Zig SDK

The Zig SDK runs the sandbox natively. It needs Zig 0.17.1 and takes the application's allocator and `Io`, so it never picks either itself.

Add the dependency with `zig fetch --save git+https://github.com/wevm/zembed.git`, then import its `sdk` module. The build links one JavaScript image, chosen with the `lib` and `intl` options. List the same libraries in `sdk.javascript(.{ .lib = ... })`, and create returns `error.Unsupported` for one the build lacks.

```zig
// build.zig: link the Node library into the executable's sandbox.
const zembed = b.dependency("zembed", .{
    .target = target,
    .optimize = optimize,
    .lib = .node, // [!code highlight]
});
exe.root_module.addImport("sdk", zembed.module("sdk"));
```

**Ownership.** Each `Run` owns its output and stored values until `deinit`, so read them before releasing it. `Diagnostics` owns a failure's message and partial output the same way. `defer sandbox.deinit()` closes the sandbox and frees it, and every active call must finish first.

**Actions.** An action exchanges JSON bytes. It receives the input as text in `Invocation.input` and returns `.{ .value = json }` or `.{ .message = text }` to throw in the guest. The SDK borrows each action's `context` pointer, which must stay valid until the sandbox is freed. Actions can run concurrently and must honor cancellation through the supplied `Io`.

**JavaScript options.** `sdk.javascript(.{ ... })` also sets `storage_bytes`, the room for new writes, and `max_report_bytes`, 16 MiB by default. `restore_memory_bytes` sets the heap for restored cells. Keep a session at a stable address while a turn borrows it.

**Example: record orders through a context.** The action reaches host state through its context pointer. The script records two orders, and the host reads the count.

```zig
// Record orders in host state through the action's context.
// The ledger outlives the sandbox, so the action can borrow it.
const Ledger = struct {
    orders: u32 = 0,
    fn record(context: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const ledger: *@This() = @ptrCast(@alignCast(context.?)); // [!code highlight]
        ledger.orders += 1; // [!code highlight]
        return .{ .value = "null" };
    }
};

var ledger: Ledger = .{};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "ledger",
        .actions = &.{.{
            .name = "record",
            .context = &ledger, // [!code highlight]
            .run = Ledger.record,
        }},
    })},
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\await sandbox.ledger.record('lamp')
    \\await sandbox.ledger.record('desk')
, .{});
defer result.deinit();
std.debug.print("{d} orders\n", .{ledger.orders}); // 2 orders
```

The host prints `2 orders`, one for each call the script made.

```sh
# Run the native examples from the repository root.
zig build examples
```

> **More programs**
>
> The [SDK example](https://github.com/wevm/zembed/blob/main/examples/sdk.zig) covers manual calls, sessions and snapshots. The [files example](https://github.com/wevm/zembed/blob/main/examples/files.zig) covers the virtual filesystem.
