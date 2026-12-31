//! Runs Python from the packed package on the library its release pins.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/order.csv", .data = "apple,3,0.5\npear,2,1.25\n" }},
        .tools = &.{ sdk.fs(.{}), sdk.python() },
    });
    defer runtime.deinit();

    var result = try runtime.py.exec(
        \\rows = [line.split(',') for line in open('order.csv')]
        \\print(sum(int(n) * float(price) for _, n, price in rows))
    , .{});
    defer result.deinit();
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.writeAll(result.stdout);
    try stdout.interface.flush();
}
