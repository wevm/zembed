//! A host lends explicit bytes to one utility and withholds them from the next.
const std = @import("std");
const utils = @import("utils");

pub fn main() !void {
    var buf: [64]u8 = undefined;
    var err: [64]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var options: utils.Options = .{ .stdout = &buf, .stderr = &err, .scratch = &scratch };
    options.args = &.{ "%s\\n", "31", "11" };
    const result = try utils.run("printf", options);
    try std.testing.expectEqualStrings("31\n11\n", result.stdout);
    try std.testing.expect(!utils.supports("/bin/cat"));
    try std.testing.expect(!utils.supportsOptions("cat", &.{"-z"}));
    options.args = &.{"log"};
    try std.testing.expectError(error.Denied, utils.run("cat", options));
    options.files = &.{.{ .name = "log", .value = "A\x00B" }};
    try std.testing.expectEqualStrings("A\x00B", (try utils.run("cat", options)).stdout);
    try std.testing.expectError(error.Denied, utils.run("printenv", options));
    options.env = &.{.{ .name = "log", .value = "ok" }};
    try std.testing.expectEqualStrings("ok\n", (try utils.run("printenv", options)).stdout);
    options.stdout = buf[0..2];
    try std.testing.expectError(error.Limit, utils.run("cat", options));
}
