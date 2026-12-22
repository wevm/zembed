//! The C API bridge (PY-001) through the Zig SDK, on a core that links the test extension
//! of tests/python/capi/ext. Each case's expected output is what CPython 3.15 printed for
//! the same script against the same extension.
const std = @import("std");
const sdk = @import("sdk");
const cases = @import("capi_cases");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Sandbox = sdk.Sandbox;

/// Run one case in a fresh sandbox and compare its output with CPython's.
fn expectCase(case: cases.Case) !void {
    var box = try Sandbox.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 } });
    var result = try view.py.exec(case.source, .{});
    defer result.deinit();
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings(case.expected, result.stdout);
    try testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "capi: module functions with every calling convention" {
    try expectCase(cases.all[0]);
}

test "capi: values cross in both directions" {
    try expectCase(cases.all[1]);
}

test "capi: C raises and catches exceptions" {
    try expectCase(cases.all[2]);
}

test "capi: a static type and a heap type" {
    try expectCase(cases.all[3]);
}

test "capi: callbacks that collect and objects C holds" {
    try expectCase(cases.all[4]);
}

test "capi: capsules with names, contexts and destructors" {
    try expectCase(cases.all[5]);
}

test "capi: number parsing, hashes, errno errors and guest constructors" {
    try expectCase(cases.all[6]);
}
