//! Run a fresh JavaScript module under a narrower view and close a pending host call.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var full = try sdk.Os.create(init.gpa, init.io, .{});
    defer full.deinit();
    try std.testing.expect(full.capabilities.languages.len == 1);
    try std.testing.expect(full.capabilities.host_tools.len == 0);
    _ = try full.fs.writeFile(.{ .mode = .create, .path = "log", .data = "private" });
    var empty = try sdk.Os.createLite(init.gpa, init.io, .{});
    defer empty.deinit();
    try std.testing.expectError(error.Denied, empty.scope(.{ .programs = &.{"fs"} }));
    try std.testing.expectError(error.CapabilityDenied, empty.js.session.create(.{}));

    var started: std.Io.Event = .unset;
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{
            .context = &started,
            .tools = &.{ "price", "hold" },
            .tool = tool,
        })},
    });
    defer os.deinit();
    _ = try os.fs.writeFile(.{ .mode = .create, .path = "log", .data = "21" });

    // Drop hold before sharing the view.
    const view = try os.scope(.{ .tools = &.{"price"} });
    var result = try view.js.exec(.{ .source = "text(2 * await tools.price())" });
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
        \\Atomics.add(new Int32Array(buffer), 0, await tools.price())
        \\text(Atomics.load(new Int32Array(buffer), 0))
    });
    defer counter.deinit();
    if (counter.output.len != 1 or !std.mem.eql(u8, counter.output[0].text, "21"))
        return error.Unexpected;

    try checkScope(view);
    var active = try init.io.concurrent(sdk.Os.JavaScript.exec, .{
        os.js, .{ .source = "await tools.hold()" },
    });
    defer if (active.cancel(init.io)) |receipt| {
        var owned = receipt;
        owned.deinit();
    } else |_| {};
    try started.waitTimeout(init.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    os.close();
    const cancelled = try active.await(init.io);
    if (cancelled.status != .cancelled) return error.Unexpected;
    if (view.js.exec(.{ .source = "text(1)" })) |_| return error.Unexpected else |err| {
        if (err != error.Closed) return err;
    }
}

fn checkScope(view: sdk.Os.View) !void {
    if (view.capabilities.host_tools.len != 1) return error.Unexpected;
    const disabled = try view.scope(.{ .programs = &.{} });
    if (disabled.capabilities.host_tools.len != 1) return error.Unexpected;
    if (disabled.js.exec(.{ .source = "text(1)" })) |_| {
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    if (view.js.exec(.{ .source = "text(1)", .programs = &.{} })) |receipt| {
        var unexpected = receipt;
        unexpected.deinit();
        return error.Unexpected;
    } else |err| if (err != error.Denied) return err;
    var once = try view.js.exec(.{ .source = "await tools.price()", .tools = &.{} });
    defer once.deinit();
    if (once.status.failed != .permission_denied) return error.Unexpected;
    const bare = try view.scope(.{ .tools = &.{} });
    var denied = try bare.js.exec(.{ .source = "await tools.price()" });
    defer denied.deinit();
    if (denied.status.failed != .permission_denied) return error.Unexpected;
    if (bare.scope(.{ .tools = &.{"price"} })) |_| {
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

fn tool(ctx: ?*anyopaque, io: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
    if (std.mem.eql(u8, call.tool, "price")) return .{ .value = "21" };
    const started: *std.Io.Event = @ptrCast(@alignCast(ctx.?));
    started.set(io);
    var pending: std.Io.Event = .unset;
    try pending.wait(io);
    unreachable;
}
