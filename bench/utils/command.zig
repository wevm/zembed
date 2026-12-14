//! Run one benchmark command in a fresh process over the fixture directory.
const std = @import("std");
const kernel = @import("kernel");
const jobs = @import("utility_jobs");
const utils = @import("utils");
const Bytes = []const u8;
const assert = std.debug.assert;

fn environment(ctx: *kernel.Context) kernel.Action {
    return jobs.pollWithEnv(ctx, &.{
        .{ .name = "LC_ALL", .value = "C" },
        .{ .name = "PATH", .value = "/usr/bin" },
    });
}

fn serve(io: std.Io, file: kernel.File, buffer: []u8) !Bytes {
    const cwd = std.Io.Dir.cwd();
    assert(file.path.len > 0);
    assert(buffer.len == 16384);
    switch (file.kind) {
        .read => return cwd.readFile(io, file.path, buffer),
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

fn run(init: std.process.Init, args: []const Bytes, input: Bytes) !u8 {
    const name = args[0];
    if (!jobs.supports(name)) return @import("extra.zig").run(init, args, input);
    var registry: [jobs.names.len]kernel.Program = undefined;
    for (jobs.names, &registry) |key, *entry| {
        entry.* = jobs.program(key);
        for ([_]Bytes{ "env", "envsubst", "printenv" }) |env| {
            if (std.mem.eql(u8, key, env)) entry.run = environment;
        }
    }
    const io = init.io;
    const start = now(io);
    var clock = kernel.Timer{ .now_ns = start, .ceiling_ns = start + 5 * std.time.ns_per_s };
    const bounded = std.mem.eql(u8, name, "yes");
    const job = try kernel.Job.init(init.gpa, &registry, .{
        .name = name,
        .args = args[1..],
        .stdin = input,
        .clock = &clock,
    }, .{ .fuel = if (bounded) 4 else 1_000_000, .output_bytes = 16384 });
    defer job.deinit();
    var buffer: [16384]u8 = undefined;
    for (0..4096) |_| {
        try clock.advance(now(io));
        if (!job.step()) break;
        if (clock.wake_ns) |wake| try io.sleep(.fromNanoseconds(wake -| now(io)), .awake);
        if (job.pending(0)) |file| {
            const bytes = try serve(io, file, &buffer);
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

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1) {
        for (jobs.names) |name| std.debug.print("job {s}\n", .{name});
        for (utils.names) |name| {
            if (!jobs.supports(name)) std.debug.print("library {s}\n", .{name});
        }
        return 0;
    }
    var input: [16385]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const length = try reader.interface.readSliceShort(&input);
    if (length == input.len) return error.InputLimit;
    return run(init, args[1..], input[0..length]);
}
