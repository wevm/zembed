//! Resume a TypeScript cell manually and run JavaScript with a host tool and a timer.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = sdk.Runtime.init(init.gpa, .{});
    defer runtime.deinit();

    // The snapshot carries the promise, not the host's answer.
    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try runtime.start(.{
            .all_tools = "[\"lookup\"]",
            .language = .ts,
            .source = "const n: number = await tools[ALL_TOOLS[0]](); text(n)",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }
    var restored = try runtime.restore(bytes.written());
    defer restored.deinit();
    const call = restored.state().pending[0];
    if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
    if (!call.omitted) return error.Unexpected;
    try restored.resolve(.{ .id = call.id, .value = "42" });
    if (restored.state().status != .done) return error.Unexpected;

    // The driver settles both calls and fires the timer before the module returns.
    var result = try runtime.run(init.io, .{
        .source =
        \\const [a, b] = await Promise.all([tools.echo(load('a')), tools.echo(2)])
        \\await new Promise(resolve => setTimeout(resolve, 1))
        \\store('sum', a + b)
        \\text(load('sum'))
        ,
        .stored = &.{.{ .key = "a", .value = "40" }},
        .host = .{ .tool = tool },
    });
    defer result.deinit();
    if (result.status != .done) return error.Unexpected;
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("lookup: {s}, sum: {s}\n", .{
        restored.state().events[0].output.text,
        result.output[0].text,
    });
    try stdout.interface.flush();
}

fn tool(_: ?*anyopaque, _: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
    if (std.mem.eql(u8, call.tool, "echo")) return .{ .value = call.input };
    return .{ .message = "Unknown tool" };
}
