//! The C API bridge's cases: Python scripts against the test extension of `ext/`, each with
//! the output CPython 3.15 printed. To record a reply, build the extension for CPython with
//! `zig cc -shared -fPIC -I<include/python3.15> ext/_capi_test/_capi_test.c -o
//! _capi_test.cpython-315-x86_64-linux-gnu.so`, then run `python3.15 cases/NAME.py` with
//! that directory on `PYTHONPATH`.

/// One script and the output CPython printed for it.
pub const Case = struct {
    /// The case's file name, without its extension.
    name: []const u8,
    /// The script.
    source: []const u8,
    /// What CPython 3.15 wrote to standard output.
    expected: []const u8,
};

/// Every case, in the order the suite runs them.
pub const all = [_]Case{
    .{ .name = "calls", .source = @embedFile("cases/calls.py"), .expected = @embedFile("cases/calls.out") },
    .{ .name = "values", .source = @embedFile("cases/values.py"), .expected = @embedFile("cases/values.out") },
    .{ .name = "errors", .source = @embedFile("cases/errors.py"), .expected = @embedFile("cases/errors.out") },
    .{ .name = "classes", .source = @embedFile("cases/classes.py"), .expected = @embedFile("cases/classes.out") },
    .{ .name = "memory", .source = @embedFile("cases/memory.py"), .expected = @embedFile("cases/memory.out") },
    .{ .name = "capsules", .source = @embedFile("cases/capsules.py"), .expected = @embedFile("cases/capsules.out") },
    .{ .name = "derived", .source = @embedFile("cases/derived.py"), .expected = @embedFile("cases/derived.out") },
    .{ .name = "hooks", .source = @embedFile("cases/hooks.py"), .expected = @embedFile("cases/hooks.out") },
    .{ .name = "text", .source = @embedFile("cases/text.py"), .expected = @embedFile("cases/text.out") },
    .{ .name = "imports", .source = @embedFile("cases/imports.py"), .expected = @embedFile("cases/imports.out") },
    .{ .name = "threads", .source = @embedFile("cases/threads.py"), .expected = @embedFile("cases/threads.out") },
    .{ .name = "cycles", .source = @embedFile("cases/cycles.py"), .expected = @embedFile("cases/cycles.out") },
    .{ .name = "buffers", .source = @embedFile("cases/buffers.py"), .expected = @embedFile("cases/buffers.out") },
    .{ .name = "cython", .source = @embedFile("cases/cython.py"), .expected = @embedFile("cases/cython.out") },
    .{ .name = "datetimes", .source = @embedFile("cases/datetimes.py"), .expected = @embedFile("cases/datetimes.out") },
};
