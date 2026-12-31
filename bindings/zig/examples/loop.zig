//! Let the runtime run its own tools and answer only the calls the harness owns.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{
        sdk.javascript(.{}),
        sdk.tool(.{ .name = "weather", .actions = &.{.{ .name = "today", .run = today }} }),
    } });
    defer runtime.deinit();

    // The runtime supplies `weather`, so `next` runs it. `approve` reaches the harness.
    var cell = try runtime.js.spawn(
        \\const sky = await tools.weather.today()
        \\const ok = await tools.approve({ plan: 'picnic', sky })
        \\text(ok ? 'picnic is on' : 'stay in')
    , .{});
    defer cell.deinit();

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    while (try cell.next()) |state| {
        for (state.pending) |call| {
            try out.print("{s} {s}\n", .{ call.tool, call.input });
            try cell.resolve(.{ .id = call.id, .value = "true" });
        }
    }
    var run = try cell.result(null);
    defer run.deinit();
    if (!std.mem.eql(u8, run.output[0].text, "picnic is on")) return error.Unexpected;
    try out.print("{s}\n", .{run.output[0].text});
    try out.flush();
}

fn today(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "\"sunny\"" };
}
