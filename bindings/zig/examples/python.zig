//! Total an order with Python on the private files.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/order.csv", .data = "apple,3,0.5\npear,2,1.25\n" }},
        .tools = &.{ sdk.fs(.{}), sdk.python() },
    });
    defer runtime.deinit();

    // Python reads and writes the files the host sees. No code reaches the host.
    var result = try runtime.py.exec(
        \\rows = [line.split(',') for line in open('order.csv')]
        \\total = sum(int(n) * float(price) for _, n, price in rows)
        \\open('total.txt', 'w').write(f'{total:.2f}')
        \\print(total)
    , .{});
    defer result.deinit();
    std.debug.print("{s}", .{result.stdout});
}
