//! Drives the sandbox core through its C ABI (`include/zembed.h`), as the Rust and Swift SDKs
//! do. A host may pass a late backend answer from another thread at any moment after the core
//! calls its backend, even before the callback returns `Pending`.
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Buf = extern struct { ptr: ?[*]u8, len: usize };
const Sandbox = opaque {};
const Sink = opaque {};
const Job = opaque {};

const Host = extern struct {
    size: u32,
    context: ?*anyopaque,
    wall: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    monotonic: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    number: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    bytes: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) bool = null,
    sync_tool: ?*const fn (?*anyopaque, Str, Str, *Str) callconv(.c) i32 = null,
    backend: ?*const fn (?*anyopaque, u32, [*]const u8, u32, [*]const u8, u32, *Sink) callconv(.c) u32,
};

extern fn zembed_sandbox_open(options: Str, host: *const Host, store: ?*anyopaque, out: *?*Sandbox) i32;
extern fn zembed_sandbox_spawn(view: *Sandbox, source: Str, options: Str, out: *?*Job) i32;
extern fn zembed_job_resolve(job: *Job, id: u32, value: Str, now: f64) i32;
extern fn zembed_job_state(job: *Job, out: *Buf) i32;
extern fn zembed_job_delta(job: *Job, out: *Buf) i32;
extern fn zembed_job_release(job: *Job) void;
extern fn zembed_sandbox_fs_bytes(view: *Sandbox, action: Str, input: Str, data: Str, out: *Buf) i32;
extern fn zembed_backend_answer(sandbox: *Sandbox, op: u32, path: Str, arg: Str, code: u32, reply: Str) i32;
extern fn zembed_sink_reserve(sink: *Sink, len: u32) ?[*]u8;
extern fn zembed_sandbox_release(view: *Sandbox) void;
extern fn zembed_free(buf: Buf) void;

// Values from `include/zembed.h` and the status table in `src/abi/contract.zon`.
const op_read: u32 = 0;
const op_list: u32 = 2;
const op_stat: u32 = 3;
const backend_ok: u32 = 0;
const backend_not_found: u32 = 1;
const backend_pending: u32 = 10;
const status_pending: i32 = 43;
const max_backend_retries: u32 = 64;

fn str(bytes: []const u8) Str {
    return .{ .ptr = bytes.ptr, .len = bytes.len };
}

/// A storage of one file, `/a`, whose worker answers on its own before it reports `Pending`.
const Early = struct {
    owner: ?*Sandbox = null,
    calls: u32 = 0,

    // The reply code and bytes for one storage call.
    fn reply(op: u32, path: []const u8, out: *[9]u8) struct { code: u32, len: u32 } {
        const root = path.len == 0 or std.mem.eql(u8, path, "/");
        const file = std.mem.eql(u8, std.mem.trimStart(u8, path, "/"), "a");
        assert(!(root and file));
        if (op == op_stat and (root or file)) {
            // A stat is the kind byte, 0 file or 1 directory, then the size as a u64.
            out[0] = if (root) 1 else 0;
            std.mem.writeInt(u64, out[1..9], if (root) 0 else 5, .little);
            return .{ .code = backend_ok, .len = 9 };
        }
        if (op == op_list and root) {
            out[0..3].* = .{ 0, 'a', 0 };
            return .{ .code = backend_ok, .len = 3 };
        }
        if (op == op_read and file) {
            out[0..5].* = "hello".*;
            return .{ .code = backend_ok, .len = 5 };
        }
        return .{ .code = backend_not_found, .len = 0 };
    }

    fn serve(context: ?*anyopaque, op: u32, path_ptr: [*]const u8, path_len: u32, arg_ptr: [*]const u8, arg_len: u32, sink: *Sink) callconv(.c) u32 {
        const self: *Early = @ptrCast(@alignCast(context.?));
        const path = path_ptr[0..path_len];
        var out: [9]u8 = undefined;
        const answer = reply(op & 0xff, path, &out);
        assert(answer.len <= out.len);
        self.calls += 1;
        // Before the sandbox opens, no answer can land, so the reply goes back at once.
        const owner = self.owner orelse {
            const into = zembed_sink_reserve(sink, answer.len) orelse return 7;
            @memcpy(into[0..answer.len], out[0..answer.len]);
            return answer.code;
        };
        // As the Swift SDK does, the host ignores a refused answer and retries once its loads
        // land. The core keeps the answer only when it notes the request before the call.
        _ = zembed_backend_answer(owner, op, str(path), str(arg_ptr[0..arg_len]), answer.code, str(out[0..answer.len]));
        return backend_pending;
    }
};

test "a late answer that lands before the backend returns serves the retry" {
    var early: Early = .{};
    const host: Host = .{ .size = @sizeOf(Host), .context = &early, .backend = Early.serve };
    const options = "{\"tools\":[{\"type\":\"fs\",\"backend\":true,\"mounts\":[],\"readOnly\":[0]," ++
        "\"live\":[],\"liveBindings\":[],\"liveBytes\":[],\"github\":[]}]}";
    var owner: ?*Sandbox = null;
    try testing.expectEqual(0, zembed_sandbox_open(str(options), &host, null, &owner));
    defer zembed_sandbox_release(owner.?);
    early.owner = owner;
    var out: Buf = .{ .ptr = null, .len = 0 };
    var tries: u32 = 0;
    // Each try replays the answers that landed, so the read finishes within the host's bound.
    const code = while (tries < max_backend_retries) : (tries += 1) {
        const status = zembed_sandbox_fs_bytes(owner.?, str("readFile"), str("{\"path\":\"a\"}"), str(""), &out);
        if (status != status_pending) break status;
    } else status_pending;
    defer if (out.ptr != null) zembed_free(out);
    try testing.expectEqual(0, code);
    try testing.expectEqualStrings("hello", out.ptr.?[0..out.len]);
    try testing.expect(tries < max_backend_retries);
}

test "the job bridge transfers a linear number of bytes across a wide drain" {
    const host: Host = .{ .size = @sizeOf(Host), .context = null, .backend = null };
    var box: ?*Sandbox = null;
    try testing.expectEqual(0, zembed_sandbox_open(str("{}"), &host, null, &box));
    defer zembed_sandbox_release(box.?);
    const small = try drain(box.?, 1000);
    const large = try drain(box.?, 10000);
    // One extra digit per ID and input fits well below twice the change in width.
    try testing.expect(large < 20 * small);
}

fn drain(box: *Sandbox, width: u32) !u64 {
    var buf: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\const calls = []
        \\for (let i = 0; i < {d}; ++i) calls.push(tools.t(i))
        \\await Promise.all(calls)
    , .{width});
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_sandbox_spawn(box, str(source), str("{}"), &job));
    defer zembed_job_release(job.?);
    var total: u64 = 0;
    var id = width;
    while (true) : (id -= 1) {
        var delta: Buf = undefined;
        try testing.expectEqual(0, zembed_job_delta(job.?, &delta));
        defer zembed_free(delta);
        total += delta.len;
        // A full refresh per answer crosses even one KiB per call early in the small run.
        try testing.expect(total < width * 1024);
        if (id == 0) break;
        try testing.expectEqual(0, zembed_job_resolve(job.?, id, str("null"), std.math.nan(f64)));
    }
    return total;
}

test "a full read never consumes edits and a skipped edit starts a new base" {
    const host: Host = .{ .size = @sizeOf(Host), .context = null, .backend = null };
    var box: ?*Sandbox = null;
    try testing.expectEqual(0, zembed_sandbox_open(str("{}"), &host, null, &box));
    defer zembed_sandbox_release(box.?);
    const source = "const a=[]; for(let i=0;i<8;i++) a.push(tools.t(i)); await Promise.all(a)";
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_sandbox_spawn(box.?, str(source), str("{}"), &job));
    defer zembed_job_release(job.?);
    var report: Buf = undefined;
    try testing.expectEqual(0, zembed_job_delta(job.?, &report));
    zembed_free(report);
    try testing.expectEqual(0, zembed_job_resolve(job.?, 4, str("1"), std.math.nan(f64)));
    try testing.expectEqual(0, zembed_job_state(job.?, &report));
    zembed_free(report);
    try testing.expectEqual(0, zembed_job_delta(job.?, &report));
    {
        defer zembed_free(report);
        try testing.expectEqualStrings(
            \\{"status":"waiting","removed":[3],"pending":[],"events":[]}
        , report.ptr.?[0..report.len]);
    }
    for ([_]u32{ 2, 7 }) |id|
        try testing.expectEqual(0, zembed_job_resolve(job.?, id, str("1"), std.math.nan(f64)));
    var full: Buf = undefined;
    try testing.expectEqual(0, zembed_job_state(job.?, &full));
    defer zembed_free(full);
    try testing.expectEqual(0, zembed_job_delta(job.?, &report));
    defer zembed_free(report);
    try testing.expectEqualStrings(full.ptr.?[0..full.len], report.ptr.?[0..report.len]);
}
