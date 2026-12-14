//! Isolate one private shell for each comparison. No host file descriptors reach the guest.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "-c")) return 2;
    var os = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{ sdk.sh(), sdk.fs() } });
    defer os.deinit();
    var result = os.sh.exec(.{ .source = args[2] }) catch |err| {
        try std.Io.File.stderr().writeStreamingAll(init.io, @errorName(err));
        return 2;
    };
    defer result.deinit();
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(init.io, result.stderr);
    return result.exit_code;
}
