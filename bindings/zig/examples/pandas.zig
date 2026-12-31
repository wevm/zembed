//! Answer an agent's pandas script from the harness, as a Hand on the host would.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/sales.csv", .data = "region,total\neast,5\nwest,7\neast,7\n" }},
        .tools = &.{ sdk.fs(.{}), sdk.python() },
    });
    defer runtime.deinit();
    var report = try runtime.py.spawn(
        \\import pandas as pd
        \\sales = pd.read_csv('sales.csv')
        \\print(sales.groupby('region')['total'].sum())
    , .{});
    defer report.deinit();

    // pandas is a C extension, so the cell yields the whole script before it runs.
    const call = (try report.next()).?.pending[0];
    try std.testing.expectEqualStrings("py.command", call.tool);
    try report.resolve(.{ .id = call.id, .value =
        \\{"status":0,"stdout":"region\neast    12\nwest     7\nName: total, dtype: int64\n"}
    });
    _ = try report.next();

    var result = try report.result(null);
    defer result.deinit();
    try std.testing.expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"region\neast    12\nwest     7\nName: total, dtype: int64\n"}
    , result.value.?);
}
