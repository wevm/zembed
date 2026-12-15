//! Run multipart conformance through the native SDK with only a random byte provider.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.debug.assert(args.len == 2);
    var io = init.io;
    var sandbox = try sdk.Sandbox.create(init.gpa, io, .{
        .tools = &.{sdk.javascript(.{})},
        .random = .{ .context = &io, .number = number, .bytes = fill },
    });
    defer sandbox.deinit();
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    var result = try session.exec(args[1], .{});
    defer result.deinit();
    if (result.output.len != 1) return error.Unexpected;
    try std.Io.File.stdout().writeStreamingAll(io, result.output[0].text);
}

fn number(context: ?*anyopaque) f64 {
    var bytes: [8]u8 = undefined;
    if (!fill(context, &bytes)) return 0;
    const bits = std.mem.readInt(u64, &bytes, .little) >> 11;
    return @as(f64, @floatFromInt(bits)) / 0x1p53;
}

fn fill(context: ?*anyopaque, bytes: []u8) bool {
    const io: *const std.Io = @ptrCast(@alignCast(context.?));
    io.randomSecure(bytes) catch return false;
    return true;
}
