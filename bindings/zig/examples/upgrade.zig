//! Quote an order again when another release wrote its checkpoint.
const std = @import("std");
const sdk = @import("sdk");

const order =
    \\const subtotal = 48
    \\return subtotal + await tools.freight('Lisbon')
;

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();
    const checkpoint = save: {
        var saved = try runtime.js.spawn(order, .{});
        defer saved.deinit();
        _ = try saved.next();
        break :save try saved.checkpoint();
    };
    defer init.gpa.free(checkpoint);
    checkpoint[3] = '4'; // The format byte the previous release wrote.

    const restored = runtime.js.restoreCheckpoint(checkpoint, &.{});
    var resumed = restored catch |err| switch (err) {
        error.IncompatibleFormat => again: {
            std.debug.print("{t}\n", .{err}); // IncompatibleFormat
            break :again try runtime.js.spawn(order, .{});
        },
        else => return err,
    };
    defer resumed.deinit();
    const wait = (try resumed.next()).?;
    try resumed.resolve(.{ .id = wait.pending[0].id, .value = "7" });
    _ = try resumed.next();

    var result = try resumed.result(null);
    defer result.deinit();
    try std.testing.expectEqualStrings("55", result.value.?);
}
