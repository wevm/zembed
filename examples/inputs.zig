//! Attach JSON context to one cell without interpolating it into the source.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    // The source stays fixed. Only the context changes between cells.
    var cell = try sandbox.js.spawn(
        \\import * as cell from 'zembed:cell'
        \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
    , .{ .context = "{\"user\":\"Ada\",\"items\":[1,2]}" });
    defer cell.deinit();

    const events = cell.state().events;
    if (events.len != 1) return error.Unexpected;
    const text = events[0].output.text;
    if (!std.mem.eql(u8, text, "Ada has 2 items")) return error.Unexpected;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{text});
    try stdout.interface.flush();
}
