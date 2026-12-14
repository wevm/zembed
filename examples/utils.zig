//! Sort a JSON array numerically without a shell or temporary files.
const std = @import("std");
const utils = @import("utils");

pub fn main(init: std.process.Init) !void {
    var scratch: [16 * 1024]u8 = undefined;
    var stderr: [128]u8 = undefined;

    var lines: [64]u8 = undefined;
    const numbers = try utils.run("jq", .{
        .args = &.{".[]"},
        .stdin = "[31, 2, 11]",
        .stdout = &lines,
        .stderr = &stderr,
        .scratch = &scratch,
    });

    var sorted: [64]u8 = undefined;
    const result = try utils.run("sort", .{
        .args = &.{"-n"},
        .stdin = numbers.stdout,
        .stdout = &sorted,
        .stderr = &stderr,
        .scratch = &scratch,
    });

    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
