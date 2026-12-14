//! Measure the first publication on a fresh fleet and repeated publications on that fleet.
const std = @import("std");
const sdk = @import("sdk");
const sqlite = @import("config").sqlite;
const Store = if (sqlite) @import("sqlite.zig") else Native;
const path = "/work/log";
const data = [2][4096]u8{ @splat('A'), @splat('B') };
const repeats = 64;

const Native = struct {
    os: sdk.Os,

    fn init(process: std.process.Init, seed: []const u8) !Native {
        // Match SQLite's libc allocation, not the ReleaseSafe host's leak tracker.
        return .{ .os = try sdk.Os.createLite(std.heap.c_allocator, process.io, .{
            .programs = &.{sdk.fs()},
            .files = &.{.{ .path = path, .data = seed }},
        }) };
    }

    fn deinit(store: *Native) void {
        store.os.deinit();
    }

    fn check(fs: *const sdk.Os.Files, expected: []const u8) !void {
        var buf: [4097]u8 = undefined;
        const actual = try fs.readFile(.{ .path = path, .buffer = &buf });
        if (!std.mem.eql(u8, actual, expected)) return error.Content;
    }

    fn round(store: *Native, before: []const u8, after: []const u8) !void {
        var branch = try store.os.fork();
        defer branch.deinit();
        const write = try branch.fs.writeFile(.{ .path = path, .mode = .replace, .data = after });
        if (write != .committed) return error.Write;
        var changes = try branch.diff();
        defer changes.deinit();
        try check(store.os.fs, before);
        var entries = changes.entries();
        const entry = try entries.next() orelse return error.Missing;
        if (!std.mem.eql(u8, path, entry.path)) return error.Path;
        if (!std.mem.eql(u8, before, entry.before orelse return error.Missing)) return error.Base;
        if (!std.mem.eql(u8, after, entry.after orelse return error.Change)) return error.Change;
        if (try entries.next() != null) return error.Extra;
        const result = try store.os.apply(.{ .changes = changes });
        if (result != .committed) return error.Conflict;
        try check(store.os.fs, after);
    }
};

fn rss(io: std.Io) !u64 {
    var buf: [8192]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buf);
    var fields = std.mem.tokenizeAny(u8, status, " \t\n");
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field, "VmHWM:")) {
            return std.fmt.parseInt(u64, fields.next() orelse return error.Value, 10);
        }
    }
    return error.Rss;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSessionCount;
    const count = try std.fmt.parseInt(u32, args[1], 10);
    if (count != 1 and count != 10 and count != 50) return error.Count;
    const now = std.Io.Timestamp.now;
    const io = init.io;
    const cpu = now(io, .cpu_process);
    const start = now(io, .awake);
    const stores = try std.heap.c_allocator.alloc(Store, count);
    defer std.heap.c_allocator.free(stores);
    var live: u32 = 0;
    defer for (stores[0..live]) |*store| store.deinit();
    for (stores) |*store| {
        store.* = try Store.init(init, &data[0]);
        live += 1;
    }
    for (stores) |*store| try store.round(&data[0], &data[1]);
    const cold = start.durationTo(now(io, .awake)).nanoseconds;
    const cold_cpu = cpu.durationTo(now(io, .cpu_process)).nanoseconds;

    const warm_cpu = now(io, .cpu_process);
    const warm = now(io, .awake);
    for (0..repeats) |i| {
        for (stores) |*store| try store.round(&data[1 - i % 2], &data[i % 2]);
    }
    const elapsed = warm.durationTo(now(io, .awake)).nanoseconds;
    const used = warm_cpu.durationTo(now(io, .cpu_process)).nanoseconds;
    std.debug.print("{s},{d},{d},{d},{d},{d},{d},{d}\n", .{
        if (sqlite) "sqlite" else "zembed", count,   cold, cold_cpu,
        repeats * count,                    elapsed, used, try rss(io),
    });
}
