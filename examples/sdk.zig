//! Save a pending TypeScript call and supply its answer after restore.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{});
    defer os.deinit();

    var bytes: std.Io.Writer.Allocating = .init(init.gpa);
    defer bytes.deinit();
    {
        var cell = try os.js.spawn(.{
            .language = .ts,
            .source = "const price: number = await tools.price(); text(2 * price)",
        });
        defer cell.deinit();
        try cell.snapshot(&bytes.writer);
    }

    var restored = try os.js.restore(bytes.written());
    defer restored.deinit();

    const call = restored.state().pending[0];
    try restored.resolve(.{ .id = call.id, .value = "21" });
    std.debug.print("Total: {s}\n", .{restored.state().events[0].output.text});
}
