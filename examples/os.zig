//! Run a fresh JavaScript module under a narrower view and close a pending host call.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var full = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer full.deinit();
    try std.testing.expect(full.capabilities.languages.len == 1);
    try std.testing.expect(full.capabilities.tools.len == 0);
    _ = try full.fs.writeFile(.{ .mode = .create, .path = "log", .data = "private" });
    var empty = try sdk.Runtime.createLite(init.gpa, init.io, .{});
    defer empty.deinit();
    try std.testing.expect(empty.capabilities.cwd == null);
    try std.testing.expect(empty.capabilities.permissions == null);
    try std.testing.expectError(error.Denied, empty.scope(.{ .tools = &.{"fs"} }));
    try std.testing.expectError(error.CapabilityDenied, empty.js.session.create(.{}));
    try checkPending(init);
    try checkReuse(init);

    var started: std.Io.Event = .unset;
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{
            sdk.tool(.{
                .name = "market",
                .actions = &.{
                    .{ .name = "price", .run = price },
                    .{ .name = "batch", .run = batch },
                    .{ .name = "files", .run = writeMany },
                    .{ .name = "depth", .run = depth },
                    .{ .name = "bytes", .run = bytes },
                    .{ .name = "confirm", .run = confirm },
                },
            }),
            sdk.tool(.{
                .name = "jobs",
                .actions = &.{.{ .name = "hold", .run = hold, .context = &started }},
            }),
        },
    });
    defer runtime.deinit();
    _ = try runtime.fs.writeFile(.{ .mode = .create, .path = "log", .data = "21" });

    // Drop jobs and private files before sharing the view.
    const view = try runtime.scope(.{ .tools = &.{ "js", "market" } });
    var result = try view.js.exec(
        "const n: number = 2; text(n * await tools.market.price())",
        .{},
    );
    defer result.deinit();
    if (result.output.len != 1 or !std.mem.eql(u8, result.output[0].text, "42"))
        return error.Unexpected;
    var buf: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try stdout.interface.print("{s}\n", .{result.output[0].text});
    try stdout.interface.flush();

    // Two views in one cell share the same counter across a tool call.
    var counter = try view.js.exec(
        \\const buffer = new SharedArrayBuffer(4)
        \\Atomics.add(new Int32Array(buffer), 0, await tools.market.price())
        \\text(Atomics.load(new Int32Array(buffer), 0))
    , .{});
    defer counter.deinit();
    if (counter.output.len != 1 or !std.mem.eql(u8, counter.output[0].text, "21"))
        return error.Unexpected;

    try checkScope(init.gpa, view);
    try checkTools(init, runtime, view);
    try checkRevocation(init.io, runtime, &started);
    started.reset();
    try checkClose(init.io, runtime, view, &started);
}

fn checkClose(
    io: std.Io,
    runtime: sdk.Runtime,
    view: sdk.Runtime.View,
    started: *std.Io.Event,
) !void {
    var active = try io.concurrent(sdk.Runtime.JavaScript.exec, .{
        runtime.js, "await tools.js.exec('await tools.jobs.hold()')", .{},
    });
    defer if (active.cancel(io)) |run| {
        var owned = run;
        owned.deinit();
    } else |_| {};
    try started.waitTimeout(io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    runtime.close();
    try std.testing.expectError(error.Canceled, active.await(io));
    if (view.js.exec("text(1)", .{})) |_| return error.Unexpected else |err| {
        if (err != error.Closed) return err;
    }
}

fn checkRevocation(io: std.Io, runtime: sdk.Runtime, started: *std.Io.Event) !void {
    const expectError = std.testing.expectError;
    const parent = try runtime.scope(.{
        .permissions = .{ .read = &.{ "/work/log", "/work/copy" } },
        .limits = .{ .fuel = 1_000_000, .memory_bytes = 8 << 20 },
    });
    const child = try parent.scope(.{});
    const sibling = try runtime.scope(.{});
    const grants = child.capabilities;
    try std.testing.expectEqualStrings("/work", grants.cwd.?);
    try std.testing.expectEqual(2, grants.permissions.?.read.len);
    try std.testing.expectEqualStrings("/work/copy", grants.permissions.?.read[1]);
    try std.testing.expect(grants.permissions.?.write.len == 0);
    try std.testing.expectEqual(1_000_000, grants.limits.fuel);
    try std.testing.expectEqual(8 << 20, grants.limits.memory_bytes);
    var active = try io.concurrent(sdk.Runtime.Scoped.exec, .{
        child.js, "await tools.js.exec('await tools.jobs.hold()')", .{},
    });
    defer if (active.cancel(io)) |run| {
        var owned = run;
        owned.deinit();
    } else |_| {};
    try started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    parent.revoke();
    parent.revoke();
    try expectError(error.Canceled, active.await(io));
    try expectError(error.Closed, parent.scope(.{}));
    try expectError(error.Closed, child.scope(.{}));
    try expectError(error.Closed, child.js.exec("text(1)", .{}));
    try expectError(error.Closed, child.invoke(.{ .name = "market.price" }));
    var buf: [8]u8 = undefined;
    const read: sdk.Runtime.Files.Read = .{ .path = "log", .buffer = &buf };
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
    saved: ?sdk.Runtime.View = null,

    fn run(ctx: ?*anyopaque, io: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const pool: *Pool = @ptrCast(@alignCast(ctx.?));
        // The input holds the link's place in its chain. A chain starts without one.
        const place = if (call.omitted) 1 else std.fmt.parseUnsigned(u32, call.input, 10) catch unreachable;
        if (place == 0) {
            pool.saved = call.runtime.scope(.{}) catch |err| return .{ .message = @errorName(err) };
            return .{ .value = "0" };
        }
        if (place < 16) {
            var digits: [2]u8 = undefined;
            const next = std.fmt.bufPrint(&digits, "{d}", .{place + 1}) catch unreachable;
            return call.runtime.invoke(.{ .name = call.name, .input = next }) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                return .{ .message = @errorName(err) };
            };
        }
        if (pool.waiting.fetchAdd(1, .monotonic) == 15) pool.ready.set(io);
        try pool.release.wait(io);
        return .{ .value = "1" };
    }

    fn start(pool: *Pool, view: sdk.Runtime.View) std.Io.Cancelable!void {
        _ = view.invoke(.{ .name = "pool.run" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (err == error.Closed) _ = pool.closed.fetchAdd(1, .monotonic);
        };
    }
};

fn checkPending(init: std.process.Init) !void {
    var pool: Pool = .{};
    const actions = &[_]sdk.Runtime.Action{.{ .name = "run", .run = Pool.run, .context = &pool }};
    try std.testing.expectError(error.Unsupported, sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{ .name = "revoke", .actions = actions })},
    }));
    var owner = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{ .name = "pool", .actions = actions })},
    });
    defer owner.deinit();
    const save: sdk.Runtime.Invoke = .{ .name = "pool.run", .input = "0" };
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
        view: ?sdk.Runtime.View = null,

        fn run(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
            const saved: *@This() = @ptrCast(@alignCast(ctx.?));
            if (saved.view) |old| {
                // The slot is live again, but its earlier generation cannot revoke or use it.
                old.revoke();
                var buf: [1]u8 = undefined;
                const read: sdk.Runtime.Files.Read = .{ .path = "a", .buffer = &buf };
                if (old.fs.readFile(read)) |_| return .{ .message = "Stale read" } else |err| {
                    if (err != error.Closed) return .{ .message = @errorName(err) };
                }
                _ = call.runtime.fs.readFile(read) catch |err|
                    return .{ .message = @errorName(err) };
            } else saved.view = call.runtime;
            return .{ .value = "1" };
        }
    };
    var saved: Saved = .{};
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var owner = try sdk.Runtime.create(allocator.allocator(), init.io, .{
        .files = &.{.{ .path = "/work/a", .data = "a" }},
        .tools = &.{sdk.tool(.{
            .name = "test",
            .actions = &.{.{ .name = "save", .run = Saved.run, .context = &saved }},
        })},
    });
    defer owner.deinit();
    const invoke: sdk.Runtime.Invoke = .{ .name = "test.save" };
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
    try std.testing.expectError(error.Closed, saved.view.?.js.exec("text(1)", .{}));
}

fn checkScope(gpa: std.mem.Allocator, view: sdk.Runtime.View) !void {
    try std.testing.expect(view.capabilities.cwd == null);
    try std.testing.expect(view.capabilities.permissions == null);
    if (view.capabilities.tools.len != 1) return error.Unexpected;
    const disabled = try view.scope(.{ .tools = &.{} });
    if (disabled.capabilities.tools.len != 0) return error.Unexpected;
    if (disabled.js.exec("text(1)", .{})) |_| {
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    if (view.js.exec("text(1)", .{ .tools = &.{} })) |run| {
        var unexpected = run;
        unexpected.deinit();
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    // An ungranted call stops the run. The diagnostics name the call.
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const once = view.js.exec("await tools.market.price()", .{
        .tools = &.{"js"},
        .diagnostics = &diag,
    });
    try std.testing.expectError(error.Denied, once);
    try std.testing.expectEqualStrings("market.price", diag.tool.?);
    const bare = try view.scope(.{ .tools = &.{"js"} });
    // A fresh run fires its timers, then stops at the ungranted call.
    const denied = bare.js.exec(
        "await new Promise((r) => setTimeout(r, 1)); text(1); await tools.market.price()",
        .{ .diagnostics = &diag },
    );
    try std.testing.expectError(error.Denied, denied);
    try std.testing.expectEqualStrings("market.price", diag.tool.?);
    try std.testing.expectEqualStrings("1", diag.output[0].text);
    if (bare.scope(.{ .tools = &.{"market"} })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    var first = try bare.js.exec("globalThis.x=1", .{});
    defer first.deinit();
    // Each run starts with fresh globals on the host clock.
    const fresh = "text([typeof x,Date.now()>1.7e12,performance.now()<1e4])";
    var second = try bare.js.exec(fresh, .{});
    defer second.deinit();
    const want = "[\"undefined\",true,true]";
    if (!std.mem.eql(u8, second.output[0].text, want)) return error.Unexpected;
    const failed = bare.js.exec("throw 'the cell ran past its step budget'", .{
        .diagnostics = &diag,
    });
    try std.testing.expectError(error.Failed, failed);
    try std.testing.expectEqualStrings("the cell ran past its step budget", diag.failure.?.message);
    try std.testing.expect(diag.limit == null);
    const limited = bare.js.exec("for(;;){}", .{
        .limits = .{ .fuel = 21_000 },
        .diagnostics = &diag,
    });
    try std.testing.expectError(error.Limited, limited);
    try std.testing.expectEqual(sdk.Limit.fuel, diag.limit.?);
}

fn checkTools(init: std.process.Init, runtime: sdk.Runtime, view: sdk.Runtime.View) !void {
    const expectError = std.testing.expectError;
    const native = try runtime.invoke(.{ .name = "market.price" });
    try std.testing.expectEqualStrings("21", native.value);
    const written = try runtime.invoke(.{ .name = "market.files" });
    try std.testing.expectEqualStrings("255", written.value);
    try expectError(error.Denied, view.invoke(.{ .name = "jobs.hold" }));
    try expectError(error.InvalidJson, view.invoke(.{ .name = "market.price", .input = "[" }));
    const scoped = try view.invoke(.{ .name = "market.batch" });
    try std.testing.expectEqualStrings("255", scoped.value);
    const nested = try view.invoke(.{ .name = "market.depth" });
    try std.testing.expectEqualStrings("16", nested.value);
    const wire = try view.invoke(.{ .name = "market.bytes" });
    try std.testing.expectEqualStrings("63", wire.value);
    const confirmed = try view.invoke(.{ .name = "market.confirm", .input = "42" });
    try std.testing.expectEqualStrings("42", confirmed.value);
    var session = try runtime.js.session.create(.{});
    defer session.deinit();
    var child = try session.exec(
        \\const result = await tools.js.exec('text(await tools.market.confirm(42))')
        \\text(result.output[0].text)
    , .{ .tools = &.{ "js", "market" } });
    defer child.deinit();
    try std.testing.expectEqualStrings("42", child.output[0].text);
    // A child cannot widen the turn's grant. The session stops the turn at the call.
    var diag = sdk.Diagnostics.init(init.gpa);
    defer diag.deinit();
    try expectError(error.Denied, session.exec("await tools.js.exec('text(1)', {tools: ['jobs']})", .{
        .tools = &.{ "js", "market" },
        .diagnostics = &diag,
    }));
    try std.testing.expectEqualStrings("js.exec", diag.tool.?);
    // Reject the entire batch before the write when a sibling requests an invalid limit.
    try expectError(error.Failed, runtime.js.exec(
        \\await Promise.all([
        \\  tools.fs.writeText('bad', 'partial'),
        \\  tools.js.exec('text(1)', {limits: {fuel: '42'}}).catch(() => 0),
        \\])
    , .{}));
    _ = try runtime.fs.writeFile(.{ .path = "bad", .data = "ok", .mode = .create });
    try expectError(error.Limited, view.js.exec(
        \\text(await tools.market.batch())
        \\await tools.market.price()
    , .{ .diagnostics = &diag }));
    try std.testing.expectEqual(sdk.Limit.operations, diag.limit.?);
    try std.testing.expectEqualStrings("255", diag.output[0].text);
    var files = try runtime.js.exec(
        \\const file = await tools.fs.readText('log')
        \\await tools.fs.writeText('copy', file.text)
    , .{});
    defer files.deinit();
    var buf: [2]u8 = undefined;
    const copy = try runtime.fs.readFile(.{ .path = "copy", .buffer = &buf });
    try std.testing.expectEqualStrings("21", copy);
    var plain = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.javascript(.{ .typescript = false })},
    });
    defer plain.deinit();
    try expectError(error.Failed, plain.js.exec("const n: number = 2; text(n)", .{}));
}

fn confirm(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    var result = call.runtime.js.exec("text(2 * await tools.market.price())", .{}) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return .{ .message = @errorName(err) };
    };
    defer result.deinit();
    if (result.output.len != 1 or
        !std.mem.eql(u8, result.output[0].text, call.input))
        return .{ .message = "Unexpected result" };
    return .{ .value = call.input };
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}

const message: [1 << 20]u8 = @splat('x');

fn bytes(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    // The input bytes leave room for 63 replies of one MiB, not 64.
    if (!call.omitted) return .{ .message = &message };
    for (0..64) |i| {
        // The reply over budget fails the invoke with `error.Limit`, apart from any message.
        const reply = call.runtime.invoke(.{ .name = call.name, .input = "0" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (i == 63 and err == error.Limit) return .{ .value = "63" };
            return .{ .message = @errorName(err) };
        };
        if (reply.message.len != message.len) return .{ .message = "Premature limit" };
    }
    return .{ .message = "Unbounded bytes" };
}

fn depth(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    // The input counts the levels above this call.
    const level = if (call.omitted) 1 else std.fmt.parseUnsigned(u32, call.input, 10) catch unreachable;
    if (level > 16) return .{ .message = "Unbounded depth" };
    var digits: [2]u8 = undefined;
    const next = std.fmt.bufPrint(&digits, "{d}", .{level + 1}) catch unreachable;
    return call.runtime.invoke(.{ .name = call.name, .input = next }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        if (err == error.Limit and level == 16) return .{ .value = "16" };
        return .{ .message = @errorName(err) };
    };
}

fn batch(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    if (call.runtime.scope(.{ .tools = &.{"fs"} })) |_| {
        return .{ .message = "Unexpected grant" };
    } else |err| if (err != error.Denied) return .{ .message = @errorName(err) };
    // The outer action consumes one of the 256 calls.
    for (0..256) |i| {
        _ = call.runtime.invoke(.{ .name = "market.price" }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (i == 255 and err == error.Limit) return .{ .value = "255" };
            return .{ .message = @errorName(err) };
        };
    }
    return .{ .message = "Unbounded" };
}

fn writeMany(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    // File operations share the run's 256 calls with the outer action.
    for (0..256) |i| {
        _ = call.runtime.fs.writeFile(.{ .path = "budget", .data = "x" }) catch |err| {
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
