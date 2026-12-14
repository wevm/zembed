//! Fuzz Python syntax through the command host. A fixed first line stops execution
//! before any generated call. A bad last line must prevent even the first print.
const std = @import("std");
const python = @import("python_vm");
const testing = std.testing;

const prefix = "print(42)\n1 / 0\n";
const suffix = "\n@\n";
const fuel = 8192;

fn run(machine: *python.Machine, source: []const u8) !python.Result {
    try machine.init(.{ .argv = &.{ "python3", "-c", source }, .fuel = fuel });
    const result = switch (machine.run(fuel)) {
        .done => |result| result,
        .paused, .request => return error.UnexpectedStop,
    };
    try testing.expectEqual(1, result.code);
    return result;
}

fn parse(machine: *python.Machine, smith: *testing.Smith) anyerror!void { // tidy: vtable
    var source: [4096]u8 = undefined;
    @memcpy(source[0..prefix.len], prefix);
    const end = prefix.len + smith.slice(source[prefix.len .. source.len - suffix.len]);
    const result = try run(machine, source[0..end]);
    if (std.mem.eql(u8, result.stderr, "ZeroDivisionError\n")) {
        try testing.expectEqualStrings("42\n", result.stdout);
    } else {
        try rejected(result);
    }

    @memcpy(source[end..][0..suffix.len], suffix);
    try rejected(try run(machine, source[0 .. end + suffix.len]));
}

fn rejected(result: python.Result) !void {
    try testing.expectEqualStrings("", result.stdout);
    if (!std.mem.eql(u8, result.stderr, "LimitExceeded\n"))
        try testing.expectEqualStrings("SyntaxError\n", result.stderr);
}

// Smith.slice reads a little-endian length before the bytes even on a corpus run.
fn seed(comptime source: []const u8) []const u8 {
    const bytes = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, source.len)) ++ source.*;
    return &bytes;
}

test "fuzz: Python rejects invalid modules before the first effect" {
    const machine = try testing.allocator.create(python.Machine);
    defer testing.allocator.destroy(machine);
    try testing.fuzz(machine, parse, .{ .corpus = &.{
        seed("import numpy as np, pandas as pd\nimport matplotlib.pyplot as plt"),
        seed("from sys import stderr\nprint('err', file=stderr)"),
        seed("def f(a):\n  print(x)\n  for x in range(a): x += 1\n  return x"),
        seed("try:\n  with open('x') as f: print(f.read())\nexcept OSError as e: raise e"),
        seed("if a: pass\nelif b: pass\nelse:\n  while i: i -= 1"),
        seed("x = [1.2e-3, .5, -2**-3, {'x': 'π\\n'}['x'], # comment\r\n]"),
        seed("x = not y or z is not None and z not in [1, 2]"),
        seed("a = {str(x): [x or y for y in range(x)] for x in xs if x} if b else {}"),
        seed("def f(x, x): pass"),
        seed("if True:\n  pass\n pass"),
        seed("x = 'unfinished\\"),
        seed("a\x00b"),
        seed("'\xff'"),
        seed("print([1,2})"),
    } });
}
