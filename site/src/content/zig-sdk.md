# Zig SDK

The Zig SDK runs the sandbox natively on the application's allocator and `Io`.

The build links one JavaScript image, chosen with `lib` and `intl`. Create returns `error.Unsupported` for a library the build lacks.

```zig
// build.zig: link the Node library into the executable's sandbox.
const zembed = b.dependency("zembed", .{
    .target = target,
    .optimize = optimize,
    .lib = .node, // [!code highlight]
});
exe.root_module.addImport("sdk", zembed.module("sdk"));
```

**Ownership.** Each `Run` and `Diagnostics` owns its output until `deinit`. Every active call finishes before `sandbox.deinit()`.

**Actions.** An action receives JSON text in `Invocation.input` and returns `.{ .value = json }`, or `.{ .message = text }` to throw. Its `context` pointer stays valid until the sandbox is freed. Actions can run concurrently and must honor cancellation through `Io`.

**Example: record orders through a context.** The action reaches host state through its context pointer.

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
    \\await tools.ledger.record('lamp')
    \\await tools.ledger.record('desk')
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
