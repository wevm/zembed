//! Drive the jq 1.7 subset through the buffer host, including option preflight.
const std = @import("std");
const utils = @import("utils");
const Bytes = []const u8;

const Case = struct {
    args: []const Bytes,
    input: Bytes,
    output: Bytes,
    status: u8 = 0,
    diagnostic: Bytes = "",
    capacity: u16 = 16384,
};

pub fn main() !void {
    const rows = "[{\"id\":1,\"ok\":true},{\"id\":2,\"ok\":false},{\"id\":3}]";
    const obj = "{\"z\":0,\"a\":2}";
    const cases = [_]Case{
        .{ .args = &.{ "-r", ".a", "-" }, .input = obj, .output = "2\n" },
        .{ .args = &.{ "-c", "keys" }, .input = obj, .output = "[\"a\",\"z\"]\n" },
        .{ .args = &.{ "-j", "keys_unsorted[]" }, .input = obj, .output = "za" },
        .{ .args = &.{"keys"}, .input = "[1,2]", .output = "[\n  0,\n  1\n]\n" },
        .{
            .args = &.{ "-ce", ".[] | values" },
            .input = "[null,false]",
            .output = "false\n",
            .status = 1,
        },
        .{ .args = &.{ "-e", "values" }, .input = "null", .output = "", .status = 4 },
        .{ .args = &.{ "-nM", "type" }, .input = "bad", .output = "\"null\"\n" },
        .{
            .args = &.{ "--raw-output", ".[] | type" },
            .input = "[null,true,1,\"x\",[],{}]",
            .output = "null\nboolean\nnumber\nstring\narray\nobject\n",
        },
        .{ .args = &.{".[] | select(.ok == true) | .id"}, .input = rows, .output = "1\n" },
        .{ .args = &.{".[]|select(.ok==null)|.id"}, .input = rows, .output = "3\n" },
        .{ .args = &.{".[]|select(.id==2.0)|.ok"}, .input = rows, .output = "false\n" },
        .{
            .args = &.{ "-r", "select(.s == \"a)|\\u0062\") | .s" },
            .input = "{\"s\":\"a)|b\"} {\"s\":\"no\"}",
            .output = "a)|b\n",
        },
        .{ .args = &.{ "-sc", "." }, .input = "true\nnull", .output = "[true,null]\n" },
        .{
            .args = &.{"keys"},
            .input = "null",
            .output = "",
            .status = 5,
            .diagnostic = "jq: error: incompatible value\n",
        },
    };
    for (cases) |case| try check(case);
    try std.testing.expectError(error.Limit, check(.{
        .args = &.{"keys"},
        .input = obj,
        .output = "",
        .capacity = 0,
    }));
    for ([_]Bytes{
        "keys_extra",
        "values |",
        "select(.x)",
        "select(.x == )",
        "select(.x == true) junk",
        "select(.x == .y)",
        "select(.x == 1+1)",
        "select(.x == \"\\(1)\")",
        ".[]|keys[]",
        ".a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p | type",
        "--arg",
    }) |bad| {
        try std.testing.expect(!utils.supportsOptions("jq", &.{bad}));
        try std.testing.expectError(error.Unsupported, check(.{
            .args = &.{bad},
            .input = "not JSON",
            .output = "",
        }));
    }
}

fn check(case: Case) !void {
    var output: [128]u8 = undefined;
    var diagnostic: [64]u8 = undefined;
    var scratch: [16384]u8 = undefined;
    const result = try utils.run("jq", .{
        .args = case.args,
        .stdin = case.input,
        .stdout = &output,
        .stderr = &diagnostic,
        .scratch = scratch[0..case.capacity],
    });
    try std.testing.expectEqual(case.status, result.status);
    try std.testing.expectEqualStrings(case.output, result.stdout);
    try std.testing.expectEqualStrings(case.diagnostic, result.stderr);
}
