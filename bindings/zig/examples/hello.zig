//! Run one script with the default runtime.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();

    // The script's last expression is its value, as JSON text.
    var result = try runtime.js.exec("6 * 7", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.value.?});
}
