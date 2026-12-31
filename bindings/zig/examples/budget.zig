//! Stop a hung build script at the fuel of the cell that started it.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh() },
    });
    defer runtime.deinit();

    // Each script borrows half the fuel its cell holds, so the hung build stops at its loan
    // and the cell keeps the rest for the lint.
    var result = try runtime.js.exec(
        \\const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
        \\const lint = await tools.sh.exec('echo clean')
        \\text(build + ' ' + lint.stdout)
    , .{ .limits = .{ .fuel = 2_000_000 } });
    defer result.deinit();
    try std.testing.expectEqualStrings("Limit clean\n", result.output[0].text);
    std.debug.print("{s}", .{result.output[0].text});
}
