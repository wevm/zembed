//! Run one script with the default sandbox.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    // The script sends its answer to the host through text().
    var result = try sandbox.js.exec("text(6 * 7)", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}
