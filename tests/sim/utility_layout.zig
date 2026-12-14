//! Exercise the buffer host against GNU fmt 9.7 and util-linux 2.41.5 output.
const std = @import("std");
const utils = @import("utils");

pub fn main() !void {
    var output: [16384]u8 = undefined;
    var diagnostic: [128]u8 = undefined;
    var scratch: [128 * 1024]u8 = undefined;
    const Example = struct { name: []const u8, input: []const u8, expected: []const u8 };
    const cases = [_]Example{
        .{ .name = "fmt", .input = "abcdefg\tB\n", .expected = "abcdefg B\n" },
        .{ .name = "fmt", .input = "abcdef\tB\n", .expected = "abcdef\tB\n" },
        .{ .name = "rev", .input = "ab\n\ncafé", .expected = "ba\n\néfac" },
        .{ .name = "rev", .input = "ab\n\ncafé\n", .expected = "ba\n\néfac\n" },
        .{
            .name = "hexdump",
            .input = "abc",
            .expected = "0000000 6261 0063" ++ "                              \n0000003\n",
        },
        .{
            .name = "hexdump",
            .input = "abcdefghijklmnop",
            .expected = "0000000 6261 6463 6665 6867 6a69 6c6b 6e6d 706f\n0000010\n",
        },
    };
    for (cases) |case| {
        const result = try utils.run(case.name, .{
            .stdin = case.input,
            .stdout = &output,
            .stderr = &diagnostic,
            .scratch = &scratch,
        });
        try std.testing.expectEqual(0, result.status);
        try std.testing.expectEqualStrings("", result.stderr);
        try std.testing.expectEqualStrings(case.expected, result.stdout);
    }

    // The digest records the complete output of GNU fmt across two word buffer flushes.
    const row = "alpha\t10\nbeta\t20\nbeta\t20\ngamma\t30\n";
    const input: [256][row.len]u8 = @splat(row.*);
    const result = try utils.run("fmt", .{
        .stdin = std.mem.asBytes(&input),
        .stdout = &output,
        .stderr = &diagnostic,
        .scratch = &scratch,
    });
    try std.testing.expectEqual(0, result.status);
    try std.testing.expectEqualStrings("", result.stderr);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(result.stdout, &digest, .{});
    try std.testing.expectEqualStrings(
        "ff270959186b852f6d4bbec70c8bac6f83d72584defad9aadf50b8930dc3c404",
        &std.fmt.bytesToHex(digest, .lower),
    );
}
