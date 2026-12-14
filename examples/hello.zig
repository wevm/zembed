//! Calculate a total with one market action.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{sdk.program(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .run = price }},
        })},
    });
    defer sandbox.deinit();

    var result = try sandbox.js.exec(.{ .source = "text(2 * await sandbox.market.price())" });
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}
