//! Rebuild a deterministic cell after a restart from its stored answers.
const std = @import("std");
const sdk = @import("sdk");

// The harness keeps answers, not snapshots. The same seed and answers rebuild the cell.
const source =
    \\const id = Math.random().toString(36).slice(2, 8)
    \\const version = await tools.version()
    \\const ok = await tools.approve(version)
    \\text(ok ? `ship ${version} ${id}` : 'hold')
;
const seeded: sdk.Deterministic = .{ .seed = 7, .started_at = 1797292800000 };

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();

    // The first process answers `version`, keeps the answers and stops.
    var first = try runtime.js.spawn(source, .{ .deterministic = seeded, .id = "release-1" });
    try first.resolve(.{ .id = 1, .value = "\"1.4.0\"" });
    var answers = first.takeAnswers();
    defer answers.deinit();
    first.deinit();

    // The next process replays them under the run's id and waits on `approve` again.
    var cell = try runtime.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items, .id = "release-1" });
    defer cell.deinit();
    const call = cell.state().pending[0];
    if (!std.mem.eql(u8, call.tool, "approve")) return error.Unexpected;
    try cell.resolve(.{ .id = call.id, .value = "true" });
    const text = cell.state().events[0].output.text;
    if (!std.mem.eql(u8, text, "ship 1.4.0 tj1ffa")) return error.Unexpected;

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{text});
    try stdout.interface.flush();
}
