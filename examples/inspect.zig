//! Inspect a script before it runs, to run it here only when every command can.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/app.log", .data = "ok\nERROR disk\nok\nERROR net\n" }},
        .tools = &.{ sdk.fs(.{}), sdk.sh() },
    });
    defer sandbox.deinit();

    // No command runs. `deploy` is unknown here, so the whole script belongs elsewhere.
    var inspection = try sandbox.sh.inspect("grep -c ERROR app.log && deploy --env prod", .{});
    defer inspection.deinit();
    const report = inspection.report;
    for (report.commands) |command| std.debug.print("{t} ", .{command.kind}); // utility unknown
    std.debug.print("{}\n", .{report.runnable()}); // false
}
