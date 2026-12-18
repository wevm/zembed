//! Replay a seeded cell from its answers and get the same release note.
const std = @import("std");
const sdk = @import("sdk");

// The note's id comes from the seed and its time from the clock, which the answers record.
const source =
    \\const id = Math.random().toString(36).slice(2, 8)
    \\const version = await tools.version()
    \\await tools.publish(`${version} ${id} ${new Date().toISOString()}`)
;

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();
    const seeded: sdk.Deterministic = .{ .seed = 7, .started_at = 1797292800000 };

    var first = try sandbox.js.spawn(source, .{ .deterministic = seeded, .id = "release-1" });
    defer first.deinit();
    try first.resolve(.{ .id = 1, .value = "\"1.4.0\"" });
    const note = first.state().pending[0].input;
    var answers = first.takeAnswers();
    defer answers.deinit();

    // The replay reads the recorded clock, so it publishes the same note.
    var again = try sandbox.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items, .id = "release-1" });
    defer again.deinit();
    if (!std.mem.eql(u8, again.state().pending[0].input, note)) return error.Unexpected;
    if (!std.mem.startsWith(u8, note, "\"1.4.0 tj1ffa ")) return error.Unexpected;

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{note[1..13]});
    try stdout.interface.flush();
}
