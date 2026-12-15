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

**Example: count calls through a context.** The action reads and updates host state through its context pointer.

```zig
// Count calls through the action's context pointer.
// The context outlives the sandbox, so the action can borrow it.
const Counter = struct {
    calls: u32 = 0,
    fn next(context: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *@This() = @ptrCast(@alignCast(context.?)); // [!code highlight]
        self.calls += 1;
        return .{ .value = if (self.calls == 1) "1" else "2" };
    }
};

var counter: Counter = .{};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "counter",
        .actions = &.{.{
            .name = "next",
            .context = &counter, // [!code highlight]
            .run = Counter.next,
        }},
    })},
});
defer sandbox.deinit();

const source =
    \\const first = await sandbox.counter.next()
    \\text(first + await sandbox.counter.next())
;
var result = try sandbox.js.exec(source, .{});
defer result.deinit();

try std.testing.expectEqualStrings("3", result.output[0].text);
try std.testing.expectEqual(2, counter.calls);
```

The script adds `1` and `2` and prints `3`. The host's counter records two calls.

```sh
# Run the native examples from the repository root.
zig build examples
```

> **More programs**
>
> The [SDK example](https://github.com/wevm/zembed/blob/main/examples/sdk.zig) covers manual calls, sessions and snapshots. The [files example](https://github.com/wevm/zembed/blob/main/examples/files.zig) covers the virtual filesystem.
