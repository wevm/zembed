//! Drives the runtime core through its C ABI (`include/zembed.h`), as the Rust and Swift SDKs
//! do. A host may pass a late backend answer from another thread at any moment after the core
//! calls its backend, even before the callback returns `Pending`.
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Buf = extern struct { ptr: ?[*]u8, len: usize };
const Runtime = opaque {};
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

/// The current `zembed_host`, whose files the options name by slot.
const Seeding = extern struct {
    host: Host,
    files: ?[*]const Str,
    files_len: u32,
};
const Reserve = extern struct {
    context: ?*anyopaque,
    allocate: *const fn (?*anyopaque, u32) callconv(.c) ?[*]u8,
};
const Commit = extern struct {
    status: u32,
    revision: u32,
    incarnation: [16]u8,
    path_len: u32,
    path: [4096]u8,
};
const Stat = extern struct {
    times: [4]f64,
    size: u32,
    type: u32,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
};

extern fn zembed_runtime_open(options: Str, host: *const Host, store: ?*anyopaque, out: *?*Runtime) i32;
extern fn zembed_runtime_spawn(view: *Runtime, source: Str, options: Str, out: *?*Job) i32;
extern fn zembed_runtime_restore_checkpoint(view: *Runtime, language: Str, bytes: Str, replies: Str, out: *?*Job) i32;
extern fn zembed_job_step(job: *Job, out: *Buf) i32;
extern fn zembed_job_checkpoint(job: *Job, out: *Buf) i32;
extern fn zembed_job_resolve(job: *Job, id: u32, value: Str, now: f64) i32;
extern fn zembed_job_state(job: *Job, out: *Buf) i32;
extern fn zembed_job_delta(job: *Job, out: *Buf) i32;
extern fn zembed_job_release(job: *Job) void;
extern fn zembed_runtime_fs_read(view: *Runtime, path: Str, offset: u64, length: u32, reserve: ?*const Reserve, out: *Str) i32;
extern fn zembed_runtime_fs_write(view: *Runtime, mode: u32, path: Str, data: Str, out: *Commit) i32;
extern fn zembed_runtime_fs_stat(view: *Runtime, path: Str, follow: u32, out: *Stat) i32;
extern fn zembed_runtime_fs_readdir(view: *Runtime, path: Str, reserve: ?*const Reserve, out: *Str) i32;
extern fn zembed_runtime_fs_bytes(view: *Runtime, action: Str, input: Str, data: Str, out: *Buf) i32;
extern fn zembed_backend_answer(runtime: *Runtime, op: u32, path: Str, arg: Str, code: u32, reply: Str) i32;
extern fn zembed_sink_reserve(sink: *Sink, len: u32) ?[*]u8;
extern fn zembed_runtime_release(view: *Runtime) void;
extern fn zembed_free(buf: Buf) void;

// Values from `include/zembed.h` and the status table in `src/abi/contract.blood`.
const op_read: u32 = 0;
const op_list: u32 = 2;
const op_stat: u32 = 3;
const backend_ok: u32 = 0;
const backend_not_found: u32 = 1;
const backend_pending: u32 = 10;
const status_invalid_json: i32 = 7;
const status_not_found: i32 = 20;
const status_pending: i32 = 43;
const mode_append: u32 = 3;
const max_backend_retries: u32 = 64;

fn str(bytes: []const u8) Str {
    return .{ .ptr = bytes.ptr, .len = bytes.len };
}

/// A storage of one file, `/a`, whose worker answers on its own before it reports `Pending`.
const Early = struct {
    owner: ?*Runtime = null,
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
        // Before the runtime opens, no answer can land, so the reply goes back at once.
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
    var owner: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str(options), &host, null, &owner));
    defer zembed_runtime_release(owner.?);
    early.owner = owner;
    var out: Buf = .{ .ptr = null, .len = 0 };
    var tries: u32 = 0;
    // Each try replays the answers that landed, so the read finishes within the host's bound.
    const code = while (tries < max_backend_retries) : (tries += 1) {
        const status = zembed_runtime_fs_bytes(owner.?, str("readFile"), str("{\"path\":\"a\"}"), str(""), &out);
        if (status != status_pending) break status;
    } else status_pending;
    defer if (out.ptr != null) zembed_free(out);
    try testing.expectEqual(0, code);
    try testing.expectEqualStrings("hello", out.ptr.?[0..out.len]);
    try testing.expect(tries < max_backend_retries);
}

test "the job bridge transfers a linear number of bytes across a wide drain" {
    const host: Host = .{ .size = @sizeOf(Host), .context = null, .backend = null };
    var box: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str("{}"), &host, null, &box));
    defer zembed_runtime_release(box.?);
    const small = try drain(box.?, 1000);
    const large = try drain(box.?, 10000);
    // One extra digit per ID and input fits well below twice the change in width.
    try testing.expect(large < 20 * small);
}

fn drain(box: *Runtime, width: u32) !u64 {
    var buf: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\const calls = []
        \\for (let i = 0; i < {d}; ++i) calls.push(tools.t(i))
        \\await Promise.all(calls)
    , .{width});
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_runtime_spawn(box, str(source), str("{}"), &job));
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
    var box: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str("{}"), &host, null, &box));
    defer zembed_runtime_release(box.?);
    const source = "const a=[]; for(let i=0;i<8;i++) a.push(tools.t(i)); await Promise.all(a)";
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_runtime_spawn(box.?, str(source), str("{}"), &job));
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

test "a restored job reports the saved wait and its operation IDs before its first step" {
    const host: Host = .{ .size = @sizeOf(Host), .context = null, .backend = null };
    var first: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str("{}"), &host, null, &first));
    defer zembed_runtime_release(first.?);
    const source = "await Promise.all([tools.price('tea'), tools.stock('tea')]); await tools.order()";
    var job: ?*Job = null;
    try testing.expectEqual(0, zembed_runtime_spawn(first.?, str(source), str("{\"id\":\"turn-7\"}"), &job));
    defer zembed_job_release(job.?);
    var out: Buf = undefined;
    try testing.expectEqual(0, zembed_job_step(job.?, &out));
    zembed_free(out);
    var saved: Buf = undefined;
    try testing.expectEqual(0, zembed_job_checkpoint(job.?, &saved));
    defer zembed_free(saved);

    // An operation ID is the run's ID and the call's number, so the host finds the calls it
    // already runs. The first step delivers a queued reply, so both calls still wait.
    const replies = [_][]const u8{ "[]", "[{\"id\":1,\"value\":4}]" };
    for (replies) |queued| for ([_]bool{ true, false }) |delta| {
        var next: ?*Runtime = null;
        try testing.expectEqual(0, zembed_runtime_open(str("{}"), &host, null, &next));
        defer zembed_runtime_release(next.?);
        var resumed: ?*Job = null;
        try testing.expectEqual(0, zembed_runtime_restore_checkpoint(
            next.?,
            str("js"),
            str(saved.ptr.?[0..saved.len]),
            str(queued),
            &resumed,
        ));
        defer testing.expect(releasesCleanly(resumed.?)) catch @panic("a release wrote to its caller's stack");
        overwriteStack();
        const read = if (delta) zembed_job_delta(resumed.?, &out) else zembed_job_state(resumed.?, &out);
        try testing.expectEqual(0, read);
        defer zembed_free(out);
        try testing.expectEqualStrings(
            \\{"status":"waiting","pending":[
        ++
            \\{"type":"tool","id":1,"name":"price","input":"tea","operationId":"turn-7/1"},
        ++
            \\{"type":"tool","id":2,"name":"stock","input":"tea","operationId":"turn-7/2"}],"events":[]}
        , out.ptr.?[0..out.len]);
    };
}

const stack_bytes = 256 << 10;

// Overwrites the stack that earlier calls used, as any call of a host does.
noinline fn overwriteStack() void {
    var used: [stack_bytes]u8 = undefined;
    @memset(&used, 0xaa);
    std.mem.doNotOptimizeAway(&used);
}

// Whether a release leaves its caller's stack alone, which covers what earlier calls used.
noinline fn releasesCleanly(job: *Job) bool {
    var used: [stack_bytes]u8 = undefined;
    @memset(&used, 0xaa);
    std.mem.doNotOptimizeAway(&used);
    zembed_job_release(job);
    std.mem.doNotOptimizeAway(&used);
    return std.mem.allEqual(u8, &used, 0xaa);
}

/// A reservation into one fixed buffer, which a read fills once.
const Fixed = struct {
    buf: [16384]u8 = undefined,
    asked: u32 = 0,

    fn allocate(context: ?*anyopaque, len: u32) callconv(.c) ?[*]u8 {
        const self: *Fixed = @ptrCast(@alignCast(context.?));
        assert(self.asked == 0);
        self.asked = len;
        if (len > self.buf.len) return null;
        return &self.buf;
    }
};

test "files seed by slot and the binary file calls read, append, stat and list them" {
    // The long file crosses pages, so its read joins several runs of the volume.
    var long: [9000]u8 = undefined;
    for (&long, 0..) |*byte, i| byte.* = @intCast('a' + i % 26);
    const slots = [_]Str{ str(&long), str("x"), str("y"), str("z"), str("w") };
    const seeding: Seeding = .{
        .host = .{ .size = @sizeOf(Seeding), .context = null, .backend = null },
        .files = &slots,
        .files_len = slots.len,
    };
    // `m1-x` sorts before `m1/`, and `m10` after it, so a listing of `m1` must skip both.
    const options =
        \\{"files":[{"path":"/work/m1/long","slot":0},{"path":"/work/m1/b","slot":1},
        \\{"path":"/work/m1-x","slot":2},{"path":"/work/m10/c","slot":3},
        \\{"path":"/work/m1/d/e","slot":4}]}
    ;
    var box: ?*Runtime = null;
    try testing.expectEqual(0, zembed_runtime_open(str(options), &seeding.host, null, &box));
    defer zembed_runtime_release(box.?);

    var fixed: Fixed = .{};
    const reserve: Reserve = .{ .context = &fixed, .allocate = Fixed.allocate };
    var out: Str = .{ .ptr = null, .len = 0 };
    try testing.expectEqual(0, zembed_runtime_fs_read(box.?, str("/work/m1/long"), 0, std.math.maxInt(u32), &reserve, &out));
    try testing.expectEqual(long.len, fixed.asked);
    try testing.expectEqualSlices(u8, &long, out.ptr.?[0..out.len]);

    var commit: Commit = undefined;
    try testing.expectEqual(0, zembed_runtime_fs_write(box.?, mode_append, str("/work/m1/b"), str("yz"), &commit));
    try testing.expectEqual(0, commit.status);
    var stat: Stat = undefined;
    try testing.expectEqual(0, zembed_runtime_fs_stat(box.?, str("/work/m1/b"), 1, &stat));
    try testing.expectEqual(3, stat.size);
    try testing.expectEqual(0, stat.type);
    try testing.expectEqual(status_not_found, zembed_runtime_fs_stat(box.?, str("/work/m1/none"), 1, &stat));

    // A commit names the full path, however the host names the file and whichever file it called on last.
    for ([_][]const u8{ "/work/m1/d/e", "m1/b", "m1/b", "/work/m1/b" }) |name| {
        try testing.expectEqual(0, zembed_runtime_fs_write(box.?, mode_append, str(name), str("!"), &commit));
        const full = if (std.mem.endsWith(u8, name, "e")) "/work/m1/d/e" else "/work/m1/b";
        try testing.expectEqualStrings(full, commit.path[0..commit.path_len]);
    }

    // The first listing scans the names, and the second reads the sorted run.
    for (0..2) |_| {
        try testing.expectEqual(0, zembed_runtime_fs_readdir(box.?, str("/work/m1"), null, &out));
        try testing.expectEqualStrings("b\x00d\x00long", out.ptr.?[0..out.len]);
    }
    try testing.expectEqual(0, zembed_runtime_fs_readdir(box.?, str("/work"), null, &out));
    try testing.expectEqualStrings("m1\x00m1-x\x00m10", out.ptr.?[0..out.len]);
}

test "a file that names a missing slot or both forms is invalid" {
    const slots = [_]Str{str("x")};
    const seeding: Seeding = .{
        .host = .{ .size = @sizeOf(Seeding), .context = null, .backend = null },
        .files = &slots,
        .files_len = slots.len,
    };
    const refused = [_][]const u8{
        \\{"files":[{"path":"/work/a","slot":1}]}
        ,
        \\{"files":[{"path":"/work/a","slot":0,"data":"eA=="}]}
    };
    for (refused) |options| {
        var box: ?*Runtime = null;
        try testing.expectEqual(status_invalid_json, zembed_runtime_open(str(options), &seeding.host, null, &box));
        try testing.expectEqual(null, box);
    }
    // A host built against the older header passes no slots, so a slot names nothing.
    const older: Host = .{ .size = @sizeOf(Host), .context = null, .backend = null };
    var box: ?*Runtime = null;
    try testing.expectEqual(status_invalid_json, zembed_runtime_open(str(
        \\{"files":[{"path":"/work/a","slot":0}]}
    ), &older, null, &box));
}
