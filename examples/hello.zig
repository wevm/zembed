//! Run one script with the default sandbox.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    // The script's last expression is its value, as JSON text.
    var result = try sandbox.js.exec("6 * 7", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.value.?});
}
