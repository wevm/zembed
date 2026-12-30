//! Runs JavaScript on a runtime core in a shared object that is larger than its host program, as
//! an extension module is. Each cell must then map the realm from the shared object's file.
const std = @import("std");
const testing = std.testing;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Buf = extern struct { ptr: ?[*]u8, len: usize };
const Runtime = opaque {};
const Job = opaque {};

const Host = extern struct {
    size: u32,
    context: ?*anyopaque = null,
    wall: ?*const anyopaque = null,
    monotonic: ?*const anyopaque = null,
    number: ?*const anyopaque = null,
    bytes: ?*const anyopaque = null,
    sync_tool: ?*const anyopaque = null,
    backend: ?*const anyopaque = null,
};

extern fn zembed_runtime_open(options: Str, host: *const Host, store: ?*anyopaque, out: *?*Runtime) i32;
extern fn zembed_runtime_spawn(view: *Runtime, source: Str, options: Str, out: *?*Job) i32;
extern fn zembed_job_state(job: *Job, out: *Buf) i32;
extern fn zembed_job_release(job: *Job) void;
extern fn zembed_runtime_release(view: *Runtime) void;
extern fn zembed_free(buf: Buf) void;

fn str(bytes: []const u8) Str {
    return .{ .ptr = bytes.ptr, .len = bytes.len };
}

/// Counts the writable mappings of the shared object's file.
fn writable() !u32 {
    var file = try std.Io.Dir.openFileAbsolute(testing.io, "/proc/self/maps", .{});
    defer file.close(testing.io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(testing.io, &buf);
    var count: u32 = 0;
    while (try reader.interface.takeDelimiter('\n')) |line| {
        if (std.mem.find(u8, line, " rw-p ") == null) continue;
        if (std.mem.find(u8, line, "libzembedshared") != null) count += 1;
    }
    return count;
}

test "a core in a shared object maps the realm from its own file" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const host: Host = .{ .size = @sizeOf(Host) };
    var box: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str("{}"), &host, null, &box));
    defer zembed_runtime_release(box.?);
    const before = try writable();
    // The first cell finds the file, and the second opens it again.
    for (0..2) |_| {
        var job: ?*Job = null;
        const source = "await tools.t([3, 1, 2].sort().join())";
        try testing.expectEqual(0, zembed_runtime_spawn(box.?, str(source), str("{}"), &job));
        defer zembed_job_release(job.?);
        try testing.expect(try writable() > before);
        var report: Buf = undefined;
        try testing.expectEqual(0, zembed_job_state(job.?, &report));
        defer zembed_free(report);
        try testing.expect(std.mem.find(u8, report.ptr.?[0..report.len], "1,2,3") != null);
    }
}
