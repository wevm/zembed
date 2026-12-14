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
    try std.testing.expect(!utils.supportsOptions("printf", &.{"\\0101"}));
    options.args = &.{"log"};
    try std.testing.expectError(error.Denied, utils.run("cat", options));
    options.files = &.{.{ .name = "log", .value = "A\x00B" }};
    try std.testing.expectEqualStrings("A\x00B", (try utils.run("cat", options)).stdout);
    try std.testing.expectError(error.Denied, utils.run("printenv", options));
    options.env = &.{.{ .name = "log", .value = "ok" }};
    try std.testing.expectEqualStrings("ok\n", (try utils.run("printenv", options)).stdout);
    options.stdout = buf[0..2];
    try std.testing.expectError(error.Limit, utils.run("cat", options));
    try pipeline();
}

fn pipeline() !void {
    var lines: [64]u8 = undefined;
    var scratch: [16384]u8 = undefined;
    var err: [128]u8 = undefined;
    const selected = try utils.run("jq", .{
        .args = &.{".[]"},
        .stdin = "[31,11]",
        .stdout = &lines,
        .stderr = &err,
        .scratch = &scratch,
    });
    try std.testing.expectEqualStrings("31\n11\n", selected.stdout);
    var sorted: [64]u8 = undefined;
    const result = try utils.run("sort", .{
        .args = &.{"-n"},
        .stdin = selected.stdout,
        .stdout = &sorted,
        .stderr = &err,
        .scratch = &scratch,
    });
    try std.testing.expectEqualStrings("11\n31\n", result.stdout);
    // Each mask cuts the output into one of the 32 possible sequences of positive counts.
    for (0..32) |mask| {
        var stream = utils.Stream{};
        try stream.append(result.stdout);
        var start: u32 = 0;
        for (1..7) |end| {
            if (end < 6 and mask & (@as(u32, 1) << @intCast(end - 1)) == 0) continue;
            const count: u32 = @intCast(end - start);
            const checkpoint = stream;
            var restored = checkpoint;
            try restored.acknowledge(count);
            try std.testing.expectEqualStrings(result.stdout[end..], try restored.pending());
            stream = restored;
            start = @intCast(end);
        }
    }
}
