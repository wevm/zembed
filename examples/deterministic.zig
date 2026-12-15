//! Replay a seeded cell with the same answer and get the same release note.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    var first: [64]u8 = undefined;
    const note = try release(sandbox, &first);
    var second: [64]u8 = undefined;
    if (!std.mem.eql(u8, note, try release(sandbox, &second))) return error.Unexpected;
    if (!std.mem.eql(u8, note, "1.4.0 tj1ffa 2026-12-15T09:30:00.000Z")) return error.Unexpected;

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{note});
    try stdout.interface.flush();
}

// The note's time and id come from the seed, not the machine, so a replay repeats them.
fn release(sandbox: sdk.Sandbox, out: []u8) ![]const u8 {
    var cell = try sandbox.js.spawn(
        \\const id = Math.random().toString(36).slice(2, 8)
        \\const version: string = await tools.version()
        \\text(`${version} ${id} ${new Date().toISOString()}`)
    , .{ .deterministic = .{ .seed = 7, .started_at = 1797292800000 }, .language = .ts });
    defer cell.deinit();
    const call = cell.state().pending[0];
    try cell.resolve(.{ .id = call.id, .now = 1797327000000, .value = "\"1.4.0\"" });
    const text = cell.state().events[0].output.text;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}
