//! Drive print rules through the buffer host against GNU awk 5.2.1 in C.
const std = @import("std");
const utils = @import("utils");
const Bytes = []const u8;

const Case = struct {
    name: Bytes = "awk",
    args: []const Bytes,
    input: Bytes = "a 2\nb 10\nc 02\nd word\ne -2.5\nf\n\n",
    output: Bytes = "",
    failure: ?utils.Error = null,
    capacity: u8 = 64,
};

pub fn main() !void {
    const cases = [_]Case{
        .{ .args = &.{"NR <= 2"}, .output = "a 2\nb 10\n" },
        .{ .name = "gawk", .args = &.{"NF == 1 {print NR,$0}"}, .output = "6 f\n" },
        .{ .name = "mawk", .args = &.{"!NF {print NR}"}, .output = "7\n" },
        .{ .name = "nawk", .args = &.{"NF"}, .input = "\n \t\na", .output = "a\n" },
        .{ .args = &.{"$2 == 2 {print $1}"}, .output = "a\nc\n" },
        .{ .args = &.{"$2 == \"2\" {print $1}"}, .output = "a\n" },
        .{ .args = &.{"$2 > 2 {print $1}"}, .output = "b\nd\n" },
        .{ .args = &.{"$2 < -2.50 {print NR}"}, .output = "6\n7\n" },
        .{ .args = &.{"$NF == \"word\""}, .output = "d word\n" },
        .{ .args = &.{"$0 != \"\" {print NR}"}, .output = "1\n2\n3\n4\n5\n6\n" },
        .{ .args = &.{"/word/"}, .output = "d word\n" },
        .{
            .args = &.{ "-F:", "-v", "OFS=,", "-vORS=;", "--", "NR >= 2 {print $NF,NF}", "-" },
            .input = "head\nx::y\na:",
            .output = "y,3;,2;",
        },
        .{
            .args = &.{ "--field-separator=\\t", "--assign=OFS=", "$2==10 {print $1,$2}" },
            .input = "x\t1e1\ny\t1e1x\n",
            .output = "x1e1\n",
        },
        .{ .args = &.{ "-vORS=", "END{print NR}" }, .input = "", .output = "0" },
        .{ .args = &.{"NR==1"}, .capacity = 3, .failure = error.Limit },
        .{ .args = &.{ "-v", "x=1", "NF" }, .failure = error.Unsupported },
        .{ .args = &.{ "-F::", "NF" }, .failure = error.Unsupported },
    };
    for (cases) |case| try check(case);
    for ([_]Bytes{
        "NR=1",
        "NF ! 1",
        "NR > 1 && NF",
        "$1 == \"x\" || $2 == \"y\"",
        "NF {print $1; exit}",
        "END",
        "NR > 0 {print $1 > file}",
        "NR>0\n{print $1}",
        "$2>1.2.3",
        "NR>1{print $-1}",
    }) |bad| try check(.{ .args = &.{bad}, .input = "", .failure = error.Unsupported });
}

fn check(case: Case) !void {
    var output: [64]u8 = undefined;
    var diagnostic: [64]u8 = undefined;
    const actual = utils.run(case.name, .{
        .args = case.args,
        .stdin = case.input,
        .stdout = output[0..case.capacity],
        .stderr = &diagnostic,
        .scratch = &.{},
    });
    if (case.failure) |failure| return std.testing.expectError(failure, actual);
    const result = try actual;
    try std.testing.expectEqual(@as(u8, 0), result.status);
    try std.testing.expectEqualStrings(case.output, result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}
