//! Attach JSON context and single-use bytes to one cell, and receive its messages as events.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();

    // The source stays fixed. Only the context changes between cells.
    var cell = try runtime.js.spawn(
        \\import * as cell from 'zembed:cell'
        \\const data = cell.bytes.take('input')
        \\cell.emit('progress', { user: cell.context.user, length: data.length })
        \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
    , .{
        .bytes = &.{.{ .name = "input", .data = &.{ 1, 2, 3 } }},
        .context = "{\"user\":\"Ada\",\"items\":[1,2]}",
    });
    defer cell.deinit();

    // The message arrives as an event before the text and never joins the output.
    const events = cell.state().events;
    if (events.len != 2) return error.Unexpected;
    if (!std.mem.eql(u8, events[0].message.data, "{\"user\":\"Ada\",\"length\":3}")) return error.Unexpected;
    const text = events[1].output.text;
    if (!std.mem.eql(u8, text, "Ada has 2 items")) return error.Unexpected;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{text});
    try stdout.interface.flush();
}
