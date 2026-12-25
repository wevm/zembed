//! Count the errors in a log with a shell pipeline on the private files.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/app.log", .data = "ok\nERROR disk\nok\nERROR net\n" }},
        .tools = &.{sdk.sh()},
    });
    defer runtime.deinit();

    // The shell and its utilities run in the runtime. No command reaches the host.
    var result = try runtime.sh.exec("grep ERROR app.log | sort > errors.txt; wc -l < errors.txt");
    defer result.deinit();
    std.debug.print("{s}", .{result.stdout});
}
