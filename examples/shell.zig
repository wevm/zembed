//! Count the errors in a log with a shell pipeline on the private files.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/app.log", .data = "ok\nERROR disk\nok\nERROR net\n" }},
        .tools = &.{sdk.sh()},
    });
    defer sandbox.deinit();

    // The shell and its utilities run in the sandbox. No command reaches the host.
    var result = try sandbox.sh.exec("grep ERROR app.log | sort > errors.txt; wc -l < errors.txt");
    defer result.deinit();
    std.debug.print("{s}", .{result.stdout});
}
