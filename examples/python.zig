//! Total the nonblank orders on stdin at a price from a private file.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/price", .data = "21" }},
        .programs = &.{ sdk.fs(), sdk.python() },
    });
    defer os.deinit();

    const view = try os.scope(.{ .permissions = .{ .read = &.{"/work/price"} } });

    var result = try view.py().exec(.{
        .source =
        \\import sys
        \\
        \\price = int(open('price').readline())
        \\print(sum([price * int(q) for q in sys.stdin if q.strip()]))
        ,
        .stdin = "1\n\n1\n",
    });
    defer result.deinit();

    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
