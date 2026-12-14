//! Drive exact operands through the buffer host against GNU 9.7 and diffutils 3.10 in C.
const std = @import("std");
const utils = @import("utils");
const Bytes = []const u8;

const Case = struct {
    name: Bytes,
    args: []const Bytes,
    input: Bytes = "a\nc\n",
    output: Bytes = "",
    diagnostic: Bytes = "",
    status: u8 = 0,
    failure: ?utils.Error = null,
    capacity: u8 = 128,
};

pub fn main() !void {
    try base32Tails();
    const cases = [_]Case{
        .{ .name = "wc", .args = &.{"f"}, .output = "2 2 4 f\n" },
        .{ .name = "wc", .args = &.{ "-l", "f" }, .output = "2 f\n" },
        .{ .name = "wc", .args = &.{ "-l", "-", "f" }, .failure = error.Unsupported },
        .{ .name = "base64", .args = &.{"f"}, .output = "YQpiCg==\n" },
        .{ .name = "base64", .args = &.{"missing"}, .failure = error.Denied },
        .{ .name = "cksum", .args = &.{"f"}, .output = "2174511615 4 f\n" },
        .{
            .name = "sha256sum",
            .args = &.{ "--tag", "f" },
            .output = "SHA256 (f) = " ++
                "911169ddaaf146aff539f58c26c489af3b892dff0fe283c1c264c65ae5aa59a2\n",
        },
        .{ .name = "sed", .args = &.{ "-n", "2p", "-" }, .output = "c\n" },
        .{ .name = "sed", .args = &.{ "-n", "2p", "f" }, .output = "b\n" },
        .{ .name = "uniq", .args = &.{"f"}, .output = "a\nb\n" },
        .{ .name = "cmp", .args = &.{ "-", "-" } },
        .{ .name = "diff", .args = &.{ "-", "-" } },
        .{ .name = "cmp", .args = &.{ "f", "-" }, .input = "a\nb\n" },
        .{ .name = "cmp", .args = &.{ "-s", "-", "f" }, .status = 1 },
        .{ .name = "cmp", .args = &.{"f"}, .status = 1, .output = "f - differ: char 3, line 2\n" },
        .{
            .name = "cmp",
            .args = &.{ "-", "f" },
            .status = 1,
            .input = "",
            .diagnostic = "cmp: EOF on - which is empty\n",
        },
        .{
            .name = "diff",
            .args = &.{ "-q", "f", "-" },
            .status = 1,
            .output = "Files f and - differ\n",
        },
        .{ .name = "diff", .args = &.{ "--brief", "-", "f" }, .input = "a\nb\n" },
        .{ .name = "cmp", .args = &.{ "-", "missing" }, .failure = error.Denied },
        .{ .name = "diff", .args = &.{ "-q", "missing", "-" }, .failure = error.Denied },
        .{ .name = "ls", .args = &.{"-"}, .failure = error.Unsupported },
        .{ .name = "split", .args = &.{ "-n", "l/1/2" }, .output = "a\n", .capacity = 2 },
        .{ .name = "split", .args = &.{ "-n", "l/2/2", "f" }, .output = "b\n" },
        .{
            .name = "split",
            .args = &.{ "-n", "l/1/3", "-" },
            .input = "abcdef\nX\nY",
            .output = "abcdef\n",
        },
        .{ .name = "split", .args = &.{ "-n", "l/1/2" }, .input = "" },
        .{ .name = "split", .args = &.{ "-n", "l/2/3" }, .input = "abcdef\nX\nY" },
        .{ .name = "split", .args = &.{ "-n", "l/3/3" }, .input = "abcdef\nX\nY", .output = "X\nY" },
        .{ .name = "split", .args = &.{ "-n", "l/1/2" }, .input = "a\nb\nc", .output = "a\nb\n" },
        .{ .name = "split", .args = &.{ "-n", "l/3/5" }, .output = "c\n" },
        .{ .name = "split", .args = &.{ "-n", "l/1/2" }, .capacity = 1, .failure = error.Limit },
        .{ .name = "split", .args = &.{ "-n", "l/1/2", "missing" }, .failure = error.Denied },
        .{ .name = "split", .args = &.{ "-l", "1" }, .failure = error.Denied },
    };
    for (cases) |case| try check(case);
    for ([_]Bytes{ "l/0/2", "l/3/2", "l/1/0", "l/1/", "l/1/2/", "l/1/4294967296" }) |bad| {
        try check(.{ .name = "split", .args = &.{ "-n", bad }, .failure = error.Unsupported });
    }
}

fn base32Tails() !void {
    const invalid = "base32: invalid input\n";
    for ([_]Bytes{ "AA=", "MY=====", "MZXQ==", "MZXW6=", "MY!=" }) |input| {
        try check(.{
            .name = "base32",
            .args = &.{"-d"},
            .input = input,
            .status = 1,
            .diagnostic = invalid,
        });
    }
    try check(.{
        .name = "base32",
        .args = &.{"-di"},
        .input = "MZXW6YTBMY======MY=\n",
        .output = "foobaf",
        .capacity = 6,
        .status = 1,
        .diagnostic = invalid,
    });
    for ([_]Bytes{ "MY=AAAAA", "MZ======", "MY!" }) |input| {
        try check(.{
            .name = "base32",
            .args = &.{"-d"},
            .input = input,
            .output = "f",
            .status = 1,
            .diagnostic = invalid,
        });
    }
    for ([_]Bytes{ "MY", "MY======", "MY=\n" }) |tail| {
        try check(.{ .name = "base32", .args = &.{"-d"}, .input = tail, .output = "f" });
    }
}

fn check(case: Case) !void {
    var output: [128]u8 = undefined;
    var diagnostic: [64]u8 = undefined;
    const actual = utils.run(case.name, .{
        .args = case.args,
        .stdin = case.input,
        .files = &.{ .{ .name = "f", .value = "a\nb\n" }, .{ .name = "-", .value = "shadow" } },
        .stdout = output[0..case.capacity],
        .stderr = &diagnostic,
        .scratch = &.{},
    });
    if (case.failure) |failure| return std.testing.expectError(failure, actual);
    const result = try actual;
    try std.testing.expectEqual(case.status, result.status);
    try std.testing.expectEqualStrings(case.output, result.stdout);
    try std.testing.expectEqualStrings(case.diagnostic, result.stderr);
}
