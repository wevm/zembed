//! Suspend a pipe and finish it under a new owner of the same store.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var memory: sdk.Os.MemoryStore = .{ .gpa = init.gpa, .io = init.io };
    defer memory.deinit();
    const store = memory.store();

    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();

    try os.spawn(.{ .id = "copy", .name = "pipe", .stdin = "AB" });
    for (0..5) |_| try os.step();

    var output: [2]u8 = undefined;
    const job = try os.getJob(.{ .id = "copy", .buffer = &output });
    std.debug.print("Before suspend: {s}\n", .{job.stdout});
    try os.@"suspend"();

    var next = try sdk.Os.restoreStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer next.deinit();

    const result = try next.wait(.{ .id = "copy", .buffer = &output });
    std.debug.print("After restore: {s}\n", .{result.stdout});
}
