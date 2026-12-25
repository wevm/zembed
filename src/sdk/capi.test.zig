//! The C API bridge (PY-001) through the Zig SDK, on a core that links the test extension
//! of tests/python/capi/ext. Each case's expected output is what CPython 3.15 printed for
//! the same script against the same extension.
const std = @import("std");
const sdk = @import("sdk");
const cases = @import("capi_cases");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;

/// Run one case in a fresh runtime and compare its output with CPython's.
fn expectCase(case: cases.Case) !void {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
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

test "capi: the C runtime's files, stdout, clock and a callback of fewer parameters" {
    try expectCase(cases.all[7]);
}

test "capi: Py_UNICODE_ISSPACE and a block a constructor allocated at load" {
    try expectCase(cases.all[8]);
}

test "capi: an extension imports through importlib" {
    try expectCase(cases.all[9]);
}

test "capi: a thread switch inside C waits for the call's rerun" {
    try expectCase(cases.all[10]);
}

test "capi: collections free cycles through mirrors and C objects" {
    try expectCase(cases.all[11]);
}

test "capi: a C type's buffer export reads through memoryview, bytes and struct" {
    try expectCase(cases.all[12]);
}

test "capi: the functions Cython's modules call beyond numpy's core" {
    try expectCase(cases.all[13]);
}

test "capi: the datetime classes have CPython's structs, and a C subclass keeps its fields" {
    try expectCase(cases.all[14]);
}

// CPython returns each length, 3 and 2. The bridge's memoryviews hold no Py_buffer, so
// PyMemoryView_GET_BUFFER stops its C call with SystemError (derived.c).
test "capi: memoryview buffers in C refuse without a crash" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 } });
    var result = try view.py.exec(
        \\import _capi_test as t
        \\for call in [lambda: t.view_len(b"abc"), lambda: t.passed_view_len(memoryview(b"xy"))]:
        \\    try:
        \\        call()
        \\    except SystemError as e:
        \\        print(type(e).__name__, e)
    , .{});
    defer result.deinit();
    try testing.expectEqualStrings(
        \\SystemError PyMemoryView_GET_BUFFER is not supported
        \\SystemError PyMemoryView_GET_BUFFER is not supported
        \\
    , result.stdout);
}

// CPython reads the same streams, so these expectations are the bytes each call moves.
test "capi: the C runtime's stdin and stderr are the guest's" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 } });
    var result = try view.py.exec(
        \\import _capi_test as t
        \\print(t.c_read_stdin(4), t.c_read_stdin(100))
        \\t.c_warn("once")
    , .{ .stdin = "abcdefg\n" });
    defer result.deinit();
    try testing.expectEqualStrings("b'abcd' b'efg\\n'\n", result.stdout);
    try testing.expectEqualStrings("C warns once\n", result.stderr);
}

// CPython ends the process on abort(). Zembed's contract (zembed_rt.h) raises SystemError
// instead, at the C call that aborted, and the extension keeps working after it.
test "capi: abort raises SystemError at the C call, nested or not" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 } });
    var result = try view.py.exec(
        \\import _capi_test as t
        \\nested = lambda: t.call_with(lambda _: t.c_abort(), 0)
        \\after = lambda: t.c_abort_after(t.c_abort)
        \\for call in [t.c_abort, nested, after, t.c_abort]:
        \\    try:
        \\        call()
        \\    except SystemError as e:
        \\        print(type(e).__name__, e)
        \\print(t.version(), t.call_with(lambda _: t.version(), 0))
    , .{});
    defer result.deinit();
    const line = "SystemError abort() called from C or C++ code\n";
    const expected = line ++ line ++ line ++ line ++ "capi-test 1 capi-test 1\n";
    try testing.expectEqualStrings(expected, result.stdout);
    try testing.expectEqualStrings("", result.stderr);
}
