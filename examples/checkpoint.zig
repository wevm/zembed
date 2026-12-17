//! Resume an order when its freight quote arrives.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();
    const id, const checkpoint = save: {
        var order = try sandbox.js.spawn(
            \\const subtotal = 48
            \\return subtotal + await tools.freight('Lisbon')
        , .{});
        defer order.deinit();
        const wait = (try order.next()).?;
        break :save .{ wait.pending[0].id, try order.checkpoint() };
    };
    defer init.gpa.free(checkpoint);

    var resumed = try sandbox.js.restoreCheckpoint(checkpoint, &.{
        .{ .resolve = .{ .id = id, .value = "7" } },
    });
    defer resumed.deinit();
    _ = try resumed.next();

    var result = try resumed.result(null);
    defer result.deinit();
    try std.testing.expectEqualStrings("55", result.value.?);
}
