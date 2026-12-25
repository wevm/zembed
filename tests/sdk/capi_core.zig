//! Runs the C API bridge's cases through the native core's C ABI (`include/zembed.h`), on a
//! core library built with the test extension of `tests/python/capi/ext`, as `-Dpy-ext`
//! builds one. Each case's expected output is what CPython 3.15 printed.
const std = @import("std");
const cases = @import("capi_cases");
const testing = std.testing;
const assert = std.debug.assert;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Buf = extern struct { ptr: ?[*]u8, len: usize };
const Runtime = opaque {};
const Job = opaque {};

const Host = extern struct {
    size: u32,
    context: ?*anyopaque = null,
    wall: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    monotonic: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    number: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    bytes: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) bool = null,
    sync_tool: ?*const fn (?*anyopaque, Str, Str, *Str) callconv(.c) i32 = null,
    backend: ?*const anyopaque = null,
};

extern fn zembed_runtime_create(options: Str, host: *const Host, out: *?*Runtime) i32;
extern fn zembed_runtime_py(view: *Runtime, source: Str, options: Str, out: *?*Job) i32;
extern fn zembed_job_step(job: *Job, out: *Buf) i32;
extern fn zembed_job_result(job: *Job, out: *Buf) i32;
extern fn zembed_job_release(job: *Job) void;
extern fn zembed_runtime_release(view: *Runtime) void;
extern fn zembed_free(buf: Buf) void;

/// The steps a case may take. Each runs one slice of fuel.
const max_steps = 100_000;

/// What `zembed_job_result` reports for a script.
const Outcome = struct { exitCode: i32, stderr: []const u8, stdout: []const u8 };

fn str(bytes: []const u8) Str {
    return .{ .ptr = bytes.ptr, .len = bytes.len };
}

/// Run `source` in a fresh runtime with `options` (stdin and argv), and return its result
/// JSON, which the caller frees with `zembed_free`.
fn run(source: []const u8, options: []const u8) !Buf {
    const host: Host = .{ .size = @sizeOf(Host) };
    var runtime: ?*Runtime = null;
    const tools = "{\"tools\":[{\"type\":\"fs\"},{\"type\":\"py\"}]}";
    try testing.expectEqual(0, zembed_runtime_create(str(tools), &host, &runtime));
    defer zembed_runtime_release(runtime.?);
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_runtime_py(runtime.?, str(source), str(options), &job));
    defer zembed_job_release(job.?);
    var steps: u32 = 0;
    while (steps < max_steps) : (steps += 1) {
        var out: Buf = .{ .ptr = null, .len = 0 };
        try testing.expectEqual(0, zembed_job_step(job.?, &out));
        defer zembed_free(out);
        const report = out.ptr.?[0..out.len];
        if (std.mem.indexOf(u8, report, "\"result\"") != null) break;
    }
    try testing.expect(steps < max_steps);
    var result: Buf = .{ .ptr = null, .len = 0 };
    try testing.expectEqual(0, zembed_job_result(job.?, &result));
    assert(result.ptr != null);
    return result;
}

fn expectOutcome(source: []const u8, options: []const u8, expected: Outcome) !void {
    const result = try run(source, options);
    defer zembed_free(result);
    const json = result.ptr.?[0..result.len];
    const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = try std.json.parseFromSlice(Outcome, testing.allocator, json, lenient);
    defer parsed.deinit();
    try testing.expectEqualStrings(expected.stderr, parsed.value.stderr);
    try testing.expectEqualStrings(expected.stdout, parsed.value.stdout);
    try testing.expectEqual(expected.exitCode, parsed.value.exitCode);
}

test "capi core: every case through the native core's C ABI" {
    for (cases.all) |case| {
        const expected: Outcome = .{ .exitCode = 0, .stderr = "", .stdout = case.expected };
        try expectOutcome(case.source, "", expected);
    }
}

// CPython reads the same streams, so these expectations are the bytes each call moves.
test "capi core: the C runtime's stdin and stderr are the guest's" {
    try expectOutcome(
        \\import _capi_test as t
        \\print(t.c_read_stdin(4), t.c_read_stdin(100))
        \\t.c_warn("once")
    , "{\"stdin\":\"abcdefg\\n\"}", .{
        .exitCode = 0,
        .stderr = "C warns once\n",
        .stdout = "b'abcd' b'efg\\n'\n",
    });
}

// CPython ends the process on abort(). The C runtime's contract (zembed_rt.h) raises
// SystemError at the C call that aborted, and the extension keeps working after it.
test "capi core: abort raises SystemError at the C call" {
    const line = "SystemError abort() called from C or C++ code\n";
    try expectOutcome(
        \\import _capi_test as t
        \\after = lambda: t.c_abort_after(t.c_abort)
        \\for call in [t.c_abort, after]:
        \\    try:
        \\        call()
        \\    except SystemError as e:
        \\        print(type(e).__name__, e)
        \\print(t.version())
    , "", .{ .exitCode = 0, .stderr = "", .stdout = line ++ line ++ "capi-test 1\n" });
}
