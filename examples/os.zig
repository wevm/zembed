//! Run a fresh JavaScript module under a narrower view and close a pending host call.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var full = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer full.deinit();
    try std.testing.expect(full.capabilities.languages.len == 1);
    try std.testing.expect(full.capabilities.programs.len == 0);
    _ = try full.fs.writeFile(.{ .mode = .create, .path = "log", .data = "private" });
    var empty = try sdk.Sandbox.createLite(init.gpa, init.io, .{});
    defer empty.deinit();
    try std.testing.expect(empty.capabilities.cwd == null);
    try std.testing.expect(empty.capabilities.permissions == null);
    try std.testing.expectError(error.Denied, empty.scope(.{ .programs = &.{"fs"} }));
    try std.testing.expectError(error.CapabilityDenied, empty.js.session.create(.{}));
    try checkPending(init);
    try checkReuse(init);

    var started: std.Io.Event = .unset;
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{
            sdk.program(.{
                .name = "market",
                .actions = &.{
                    .{ .name = "price", .run = price },
                    .{ .name = "batch", .run = batch },
                    .{ .name = "depth", .run = depth },
                    .{ .name = "bytes", .run = bytes },
                },
            }),
            sdk.program(.{
                .name = "jobs",
                .actions = &.{.{ .name = "hold", .run = hold, .context = &started }},
            }),
        },
    });
    defer sandbox.deinit();
    _ = try sandbox.fs.writeFile(.{ .mode = .create, .path = "log", .data = "21" });

    // Drop jobs and private files before sharing the view.
    const view = try sandbox.scope(.{ .programs = &.{ "js", "market" } });
    var result = try view.js.exec(.{
        .source = "const n: number = 2; text(n * await sandbox.market.price())",
    });
    defer result.deinit();
    if (result.status != .exited or result.status.exited != 0) return error.Unexpected;
    if (result.output.len != 1 or !std.mem.eql(u8, result.output[0].text, "42"))
        return error.Unexpected;
    var buf: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try stdout.interface.print("{s}\n", .{result.output[0].text});
    try stdout.interface.flush();

    // Two views in one cell share the same counter across a tool call.
    var counter = try view.js.exec(.{ .source =
        \\const buffer = new SharedArrayBuffer(4)
        \\Atomics.add(new Int32Array(buffer), 0, await sandbox.market.price())
        \\text(Atomics.load(new Int32Array(buffer), 0))
    });
    defer counter.deinit();
    if (counter.output.len != 1 or !std.mem.eql(u8, counter.output[0].text, "21"))
        return error.Unexpected;

    try checkScope(view);
    try checkPrograms(init, sandbox, view);
    try checkRevocation(init.io, sandbox, &started);
    started.reset();
    try checkClose(init.io, sandbox, view, &started);
}

fn checkClose(
    io: std.Io,
    sandbox: sdk.Sandbox,
    view: sdk.Sandbox.View,
    started: *std.Io.Event,
) !void {
    var active = try io.concurrent(sdk.Sandbox.JavaScript.exec, .{
        sandbox.js, .{ .source = "await sandbox.jobs.hold()" },
    });
    defer if (active.cancel(io)) |receipt| {
        var owned = receipt;
        owned.deinit();
    } else |_| {};
    try started.waitTimeout(io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    sandbox.close();
    const cancelled = try active.await(io);
    if (cancelled.status != .cancelled) return error.Unexpected;
    if (view.js.exec(.{ .source = "text(1)" })) |_| return error.Unexpected else |err| {
        if (err != error.Closed) return err;
    }
}

fn checkRevocation(io: std.Io, sandbox: sdk.Sandbox, started: *std.Io.Event) !void {
    const expectError = std.testing.expectError;
    const parent = try sandbox.scope(.{
        .permissions = .{ .read = &.{ "/work/log", "/work/copy" } },
        .limits = .{ .fuel = 1_000_000, .memory_bytes = 8 << 20 },
    });
    const child = try parent.scope(.{});
    const sibling = try sandbox.scope(.{});
    const grants = child.capabilities;
    try std.testing.expectEqualStrings("/work", grants.cwd.?);
    try std.testing.expectEqual(2, grants.permissions.?.read.len);
    try std.testing.expectEqualStrings("/work/copy", grants.permissions.?.read[1]);
    try std.testing.expect(grants.permissions.?.write.len == 0);
    try std.testing.expectEqual(1_000_000, grants.limits.fuel);
    try std.testing.expectEqual(8 << 20, grants.limits.memory_bytes);
    var active = try io.concurrent(sdk.Sandbox.Scoped.exec, .{
        child.js, .{ .source = "await sandbox.jobs.hold()" },
    });
    defer if (active.cancel(io)) |receipt| {
        var owned = receipt;
        owned.deinit();
    } else |_| {};
    try started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    parent.revoke();
    parent.revoke();
    const cancelled = try active.await(io);
    try std.testing.expect(cancelled.status == .cancelled);
    try std.testing.expect(cancelled.output.len == 0);
    try expectError(error.Closed, parent.scope(.{}));
    try expectError(error.Closed, child.scope(.{}));
    try expectError(error.Closed, child.js.exec(.{ .source = "text(1)" }));
    try expectError(error.Closed, child.invoke(.{ .name = "market.price" }));
    var buf: [8]u8 = undefined;
    const read: sdk.Sandbox.Files.Read = .{ .path = "log", .buffer = &buf };
    try expectError(error.Closed, child.fs.readFile(read));
    try expectError(error.Closed, child.fs.appendFile(.{ .path = "log", .data = "bad" }));
    try std.testing.expectEqualStrings("21", try sibling.fs.readFile(read));
    const answer = try sibling.invoke(.{ .name = "market.price" });
    try std.testing.expectEqualStrings("21", answer.value);
}

// Sixteen independent chains occupy the owner's 256 slots without 256 worker threads.
const Pool = struct {
    ready: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    waiting: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(u32) = .init(0),
    saved: ?sdk.Sandbox.View = null,

    fn run(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const pool: *Pool = @ptrCast(@alignCast(ctx.?));
        if (call.id == 0) {
            pool.saved = call.sandbox.scope(.{}) catch |err| return .{ .message = @errorName(err) };
            return .{ .value = "0" };
        }
        if (call.id < 16) {
            const next: sdk.Sandbox.Invoke = .{ .name = call.name, .id = call.id + 1 };
            return call.sandbox.invoke(next) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                return .{ .message = @errorName(err) };
            };
        }
        if (pool.waiting.fetchAdd(1, .monotonic) == 15) pool.ready.set(io);
        try pool.release.wait(io);
        return .{ .value = "1" };
    }

    fn start(pool: *Pool, view: sdk.Sandbox.View) std.Io.Cancelable!void {
        _ = view.invoke(.{ .name = "pool.run" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (err == error.Closed) _ = pool.closed.fetchAdd(1, .monotonic);
        };
    }
};

fn checkPending(init: std.process.Init) !void {
    var pool: Pool = .{};
    const actions = &[_]sdk.Sandbox.Action{.{ .name = "run", .run = Pool.run, .context = &pool }};
    try std.testing.expectError(error.Unsupported, sdk.Sandbox.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.program(.{ .name = "revoke", .actions = actions })},
    }));
    var owner = try sdk.Sandbox.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.program(.{ .name = "pool", .actions = actions })},
    });
    defer owner.deinit();
    const save: sdk.Sandbox.Invoke = .{ .name = "pool.run", .id = 0 };
    _ = try owner.invoke(save);
    try std.testing.expectError(error.Closed, pool.saved.?.invoke(save));
    const branch = try owner.scope(.{});
    var group: std.Io.Group = .init;
    defer group.cancel(init.io);
    for (0..16) |_| try group.concurrent(init.io, Pool.start, .{ &pool, branch });
    try pool.ready.waitTimeout(init.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    try std.testing.expectError(error.Limit, owner.invoke(save));
    try std.testing.expectError(error.Closed, pool.saved.?.invoke(save));
    branch.revoke();
    try std.testing.expectError(error.Limit, owner.invoke(save));
    pool.release.set(init.io);
    try group.await(init.io);
    try std.testing.expectEqual(16, pool.closed.load(.monotonic));
    _ = try owner.invoke(save);
}

fn checkReuse(init: std.process.Init) !void {
    const Saved = struct {
        view: ?sdk.Sandbox.View = null,

        fn run(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
            const saved: *@This() = @ptrCast(@alignCast(ctx.?));
            if (saved.view) |old| {
                // The slot is live again, but its earlier generation cannot revoke or use it.
                old.revoke();
                var buf: [1]u8 = undefined;
                const read: sdk.Sandbox.Files.Read = .{ .path = "a", .buffer = &buf };
                if (old.fs.readFile(read)) |_| return .{ .message = "Stale read" } else |err| {
                    if (err != error.Closed) return .{ .message = @errorName(err) };
                }
                _ = call.sandbox.fs.readFile(read) catch |err|
                    return .{ .message = @errorName(err) };
            } else saved.view = call.sandbox;
            return .{ .value = "1" };
        }
    };
    var saved: Saved = .{};
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var owner = try sdk.Sandbox.create(allocator.allocator(), init.io, .{
        .files = &.{.{ .path = "/work/a", .data = "a" }},
        .programs = &.{sdk.program(.{
            .name = "test",
            .actions = &.{.{ .name = "save", .run = Saved.run, .context = &saved }},
        })},
    });
    defer owner.deinit();
    const invoke: sdk.Sandbox.Invoke = .{ .name = "test.save" };
    _ = try owner.invoke(invoke);
    _ = try owner.invoke(invoke);
    const retained = allocator.allocated_bytes - allocator.freed_bytes;
    for (0..4096) |_| {
        const answer = try owner.invoke(invoke);
        try std.testing.expect(answer == .value);
    }
    try std.testing.expectEqual(retained, allocator.allocated_bytes - allocator.freed_bytes);
    try std.testing.expectError(error.Closed, saved.view.?.invoke(invoke));
    try std.testing.expectError(error.Closed, saved.view.?.scope(.{}));
    try std.testing.expectError(error.Closed, saved.view.?.js.exec(.{ .source = "text(1)" }));
}

fn checkScope(view: sdk.Sandbox.View) !void {
    try std.testing.expect(view.capabilities.cwd == null);
    try std.testing.expect(view.capabilities.permissions == null);
    if (view.capabilities.programs.len != 1) return error.Unexpected;
    const disabled = try view.scope(.{ .programs = &.{} });
    if (disabled.capabilities.programs.len != 0) return error.Unexpected;
    if (disabled.js.exec(.{ .source = "text(1)" })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    if (view.js.exec(.{ .source = "text(1)", .programs = &.{} })) |receipt| {
        var unexpected = receipt;
        unexpected.deinit();
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    var once = try view.js.exec(.{
        .source = "await sandbox.market.price()",
        .programs = &.{"js"},
    });
    defer once.deinit();
    if (once.status.failed != .permission_denied) return error.Unexpected;
    const bare = try view.scope(.{ .programs = &.{"js"} });
    var denied = try bare.js.exec(.{ .source = "await sandbox.market.price()" });
    defer denied.deinit();
    if (denied.status.failed != .permission_denied) return error.Unexpected;
    if (bare.scope(.{ .programs = &.{"market"} })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    var first = try bare.js.exec(.{ .source = "globalThis.x=1" });
    defer first.deinit();
    var second = try bare.js.exec(.{ .source = "text([typeof x,Date.now(),performance.now()])" });
    defer second.deinit();
    if (!std.mem.eql(u8, second.output[0].text, "[\"undefined\",0,0]")) return error.Unexpected;
    var failed = try bare.js.exec(.{ .source = "throw 'the cell ran past its step budget'" });
    defer failed.deinit();
    if (failed.status.failed != .guest) return error.Unexpected;
    var limited = try bare.js.exec(.{ .source = "for(;;){}", .limits = .{ .fuel = 21_000 } });
    defer limited.deinit();
    if (limited.status.limited != .fuel) return error.Unexpected;
}

fn checkPrograms(init: std.process.Init, sandbox: sdk.Sandbox, view: sdk.Sandbox.View) !void {
    const expectError = std.testing.expectError;
    const native = try sandbox.invoke(.{ .name = "market.price" });
    try std.testing.expectEqualStrings("21", native.value);
    try expectError(error.Denied, view.invoke(.{ .name = "jobs.hold" }));
    try expectError(error.InvalidJson, view.invoke(.{ .name = "market.price", .input = "[" }));
    const scoped = try view.invoke(.{ .name = "market.batch" });
    try std.testing.expectEqualStrings("255", scoped.value);
    const nested = try view.invoke(.{ .name = "market.depth" });
    try std.testing.expectEqualStrings("16", nested.value);
    const wire = try view.invoke(.{ .name = "market.bytes" });
    try std.testing.expectEqualStrings("63", wire.value);
    var limited = try view.js.exec(.{ .source =
        \\text(await sandbox.market.batch())
        \\await sandbox.market.price()
    });
    defer limited.deinit();
    try std.testing.expect(limited.status.limited == .operations);
    var files = try sandbox.js.exec(.{ .source =
        \\const file = await sandbox.fs.readText({path: 'log'})
        \\await sandbox.fs.writeText({path: 'copy', text: file.text})
    });
    defer files.deinit();
    try std.testing.expect(files.status == .exited);
    var buf: [2]u8 = undefined;
    const copy = try sandbox.fs.readFile(.{ .path = "copy", .buffer = &buf });
    try std.testing.expectEqualStrings("21", copy);
    var plain = try sdk.Sandbox.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{ .typescript = false })},
    });
    defer plain.deinit();
    var typed = try plain.js.exec(.{ .source = "const n: number = 2; text(n)" });
    defer typed.deinit();
    try std.testing.expect(typed.status.failed == .guest);
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}

const message: [1 << 20]u8 = @splat('x');

fn bytes(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    // The input bytes leave room for 63 replies of one MiB, not 64.
    if (!call.omitted) return .{ .message = &message };
    for (0..64) |i| {
        const reply = call.sandbox.invoke(.{ .name = call.name, .input = "0" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return .{ .message = @errorName(err) };
        };
        if (i == 63 and std.mem.eql(u8, reply.message, "Limit")) return .{ .value = "63" };
        if (reply.message.len != message.len) return .{ .message = "Premature limit" };
    }
    return .{ .message = "Unbounded bytes" };
}

fn depth(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    if (call.id > 16) return .{ .message = "Unbounded depth" };
    return call.sandbox.invoke(.{ .name = call.name, .id = call.id + 1 }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        if (err == error.Limit and call.id == 16) return .{ .value = "16" };
        return .{ .message = @errorName(err) };
    };
}

fn batch(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    if (call.sandbox.scope(.{ .programs = &.{"fs"} })) |_| {
        return .{ .message = "Unexpected grant" };
    } else |err| if (err != error.Denied) return .{ .message = @errorName(err) };
    // The outer action consumes one of the 256 calls.
    for (0..256) |i| {
        _ = call.sandbox.invoke(.{ .name = "market.price" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (i == 255 and err == error.Limit) return .{ .value = "255" };
            return .{ .message = @errorName(err) };
        };
    }
    return .{ .message = "Unbounded" };
}

fn hold(ctx: ?*anyopaque, io: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    const started: *std.Io.Event = @ptrCast(@alignCast(ctx.?));
    started.set(io);
    var pending: std.Io.Event = .unset;
    const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
    pending.waitTimeout(io, timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => return .{ .message = "Timeout" },
    };
    unreachable;
}
