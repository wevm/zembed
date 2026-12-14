//! Run a private pipeline and remove sort from a child scope.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{ sdk.fs(), sdk.sh() } });
    defer os.deinit();
    const script: sdk.Os.Shell.Script = .{ .source = "printf '[31,11]' | jq '.[]' | sort -n | cat" };
    var result = try os.sh.exec(script);
    defer result.deinit();
    try std.testing.expectEqualStrings("11\n31\n", result.stdout);
    try std.testing.expect(result.exit_code == 0);
    const view = try os.scope(.{ .programs = &.{ "sh", "printf", "jq", "cat" } });
    try std.testing.expectError(error.Denied, view.sh.exec(script));
}
