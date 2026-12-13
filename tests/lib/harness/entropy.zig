//! Run multipart conformance through the native SDK with only a random byte provider.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.debug.assert(args.len == 2);
    var io = init.io;
    var runtime = sdk.Runtime.init(init.gpa, .{ .sandbox = .{ .context = &io, .bytes = fill } });
    defer runtime.deinit();
    var result = try runtime.exec(io, .{ .source = args[1] });
    defer result.deinit();
    if (result.status != .done or result.output.len != 1) return error.Unexpected;
    try std.Io.File.stdout().writeStreamingAll(io, result.output[0].text);
}

fn fill(context: ?*anyopaque, bytes: []u8) bool {
    const io: *const std.Io = @ptrCast(@alignCast(context.?));
    io.randomSecure(bytes) catch return false;
    return true;
}
