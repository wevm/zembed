//! Run one benchmark command in a fresh process over the fixture directory.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const utils = @import("utils");
const Bytes = []const u8;
const assert = std.debug.assert;

// Match the cell's stripped entrypoint. Keep ReleaseSafe checks without a 256 KiB TLS stack.
pub const std_options: std.Options = .{ .signal_stack_size = null, .enable_segfault_handler = false };
pub const panic = std.debug.simple_panic;

// Only link the synchronous capabilities the fixture host uses, including panic diagnostics.
pub const std_options_debug_io: std.Io = blk: {
    const base = std.Io.Threaded.global_single_threaded.io();
    var table = std.Io.failing.vtable.*;
    for (.{
        "operate",            "swapCancelProtection", "fileEnableAnsiEscapeCodes",
        "now",                "sleep",                "randomSecure",
        "dirOpenDir",         "dirClose",             "dirRead",
        "dirCreateDir",       "dirDeleteDir",         "dirCreateFile",
        "dirOpenFile",        "dirDeleteFile",        "dirRename",
        "dirStatFile",        "dirSymLink",           "dirReadLink",
        "fileSetPermissions", "fileClose",            "fileStat",
        "fileReadPositional", "fileWritePositional",
    }) |field| @field(table, field) = @field(base.vtable, field);
    table.lockStderr = lockStderr;
    table.unlockStderr = unlockStderr;
    const vtable = table;
    break :blk .{ .userdata = base.userdata, .vtable = &vtable };
};

// The process has a single writer and never sends terminal escapes.
var stderr: std.Io.File.Writer = undefined;
fn lockStderr(_: ?*anyopaque, _: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    stderr = std.Io.File.stderr().writerStreaming(std_options_debug_io, &.{});
    return .{ .file_writer = &stderr, .terminal_mode = .no_color };
}

fn unlockStderr(_: ?*anyopaque) void {
    if (stderr.err == null) stderr.interface.flush() catch {};
}

const registry = blk: {
    @setEvalBranchQuota(50000);
    var entries: [jobs.names.len]kernel.Program = undefined;
    for (jobs.names, &entries) |key, *entry| {
        entry.* = jobs.program(key);
        for ([_]Bytes{ "env", "envsubst", "printenv" }) |env| {
            if (std.mem.eql(u8, key, env)) entry.run = environment;
        }
    }
    break :blk entries;
};

fn environment(ctx: *kernel.Context) kernel.Action {
    return jobs.pollWithEnv(ctx, &.{
        .{ .name = "LC_ALL", .value = "C" },
        .{ .name = "PATH", .value = "/usr/bin" },
    });
}

fn serve(io: std.Io, file: kernel.File, dest: []u8) !Bytes {
    const cwd = std.Io.Dir.cwd();
    assert(file.path.len > 0);
    assert(dest.len == 16384);
    switch (file.kind) {
        .read => return cwd.readFile(io, file.path, dest),
        .write => try cwd.writeFile(io, .{ .sub_path = file.path, .data = file.data }),
        .append => {
            if (file.data.len != 0) return error.UnexpectedAppend;
            const handle = try cwd.createFile(io, file.path, .{ .truncate = false });
            handle.close(io);
        },
        .rename => try cwd.rename(file.path, cwd, file.data, io),
        .rm => try cwd.deleteFile(io, file.path),
        .list => return error.UnexpectedList,
    }
    return "";
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

// One command owns the process. Admission copies stdin before file completions reuse it.
var buffer: [16385]u8 = undefined;
var job_storage: kernel.Job.Storage = .{};

fn run(io: std.Io, gpa: std.mem.Allocator, args: []const Bytes) !u8 {
    var reader = std.Io.File.stdin().readerStreaming(io, &.{});
    const length = try reader.interface.readSliceShort(&buffer);
    if (length == buffer.len) return error.InputLimit;
    const input = buffer[0..length];
    const name = args[0];
    if (!jobs.supports(name)) return @import("extra.zig").run(io, gpa, args, input);
    const start = now(io);
    var clock = kernel.Timer{ .now_ns = start, .ceiling_ns = start + 5 * std.time.ns_per_s };
    const bounded = std.mem.eql(u8, name, "yes");
    const job = try job_storage.open(&registry, .{
        .name = name,
        .args = args[1..],
        .stdin = input,
        .clock = &clock,
    }, .{ .fuel = if (bounded) 4 else 1_000_000, .output_bytes = 16384 });
    defer job.deinit();
    for (0..4096) |_| {
        try clock.advance(now(io));
        if (!job.step()) break;
        if (clock.wake_ns) |wake| try io.sleep(.fromNanoseconds(wake -| now(io)), .awake);
        if (job.pending(0)) |file| {
            const bytes = try serve(io, file, buffer[0..16384]);
            if (!job.complete(0, file.id, .{ .ok = bytes })) return error.BadReply;
        }
    } else return error.Stalled;
    const result = job.wait();
    if (bounded) {
        if (result.status != .limited or result.stdout.len != 16384) return error.BadLimit;
    } else if (result.status != .exited or result.truncated) return error.BadExit;
    try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
    return result.code orelse 125;
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    return execute(init, std_options_debug_io, std.heap.page_allocator);
}

pub fn execute(init: std.process.Init.Minimal, io: std.Io, gpa: std.mem.Allocator) !u8 {
    const argv = init.args.vector;
    if (argv.len == 1) {
        for (jobs.names) |name| std.debug.print("job {s}\n", .{name});
        for (utils.names) |name| {
            if (!jobs.supports(name)) std.debug.print("library {s}\n", .{name});
        }
        return 0;
    }
    // The kernel accepts at most 128 arguments in addition to the program name.
    var storage: [129]Bytes = undefined;
    if (argv.len < 2 or argv.len > storage.len + 1) return error.InvalidArguments;
    const args = storage[0 .. argv.len - 1];
    for (argv[1..], args) |arg, *value| value.* = std.mem.span(arg);
    return run(io, gpa, args);
}
