//! Compare Python file workloads on an isolated private SDK volume per process.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "-c")) return error.ExpectedCommand;
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.python(), sdk.fs() },
    });
    defer os.deinit();
    var result = try os.py().exec(.{ .source = args[2] });
    defer result.deinit();
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(init.io, result.stderr);
    return result.code;
}
