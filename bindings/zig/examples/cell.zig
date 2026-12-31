//! Snapshot a cell that waits for its host. Another runtime resumes it, as a host that restarted
//! between the call and its answer does.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var snapshot: std.Io.Writer.Allocating = .init(init.gpa);
    defer snapshot.deinit();
    const id = save: {
        var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
        defer runtime.deinit();
        // `tools.lookup` is a nested call: the promise waits until the host resolves it.
        var cell = try runtime.js.spawn(
            "const n: number = await tools.lookup({ key: 'answer' }); text(`answer: ${n}`)",
            .{ .typescript = true },
        );
        defer cell.deinit();
        const call = cell.state().pending[0];
        try std.testing.expectEqualStrings("lookup", call.tool);
        try std.testing.expectEqualStrings("{\"key\":\"answer\"}", call.input);
        // The snapshot holds the whole paused cell, so this runtime can close.
        try cell.snapshot(&snapshot.writer);
        break :save call.id;
    };

    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();
    var resumed = try runtime.js.restore(snapshot.written());
    defer resumed.deinit();
    try resumed.resolve(.{ .id = id, .value = "42" });
    if (try resumed.next() != null) return error.Unexpected;
    var result = try resumed.result(null);
    defer result.deinit();
    try std.testing.expectEqualStrings("answer: 42", result.output[0].text);
}
