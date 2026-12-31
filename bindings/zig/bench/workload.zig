//! Native path workload. The Rust driver uses the same offsets, bytes and batch sizes.
const std = @import("std");
pub const samples = 7;
pub const rounds = 4096;
const appends = 128;
const window = 64 << 10;
pub const path = "/work/log";

pub fn report(name: []const u8, size: u32, op: []const u8, times: *[samples]f64) void {
    std.mem.sort(f64, times, {}, std.sort.asc(f64));
    std.debug.print("{s} {d} {s} {d:.1} ns/op\n", .{ name, size >> 10, op, times[samples / 2] });
}

pub fn elapsed(io: std.Io, start: std.Io.Timestamp, count: u32) f64 {
    const ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(count));
}

pub fn fill(data: []u8) !void {
    std.debug.assert(data.len % 64 == 0);
    @memset(data, 'x');
    for (0..data.len / 64) |i| {
        const line = data[i * 64 ..][0..64];
        _ = try std.fmt.bufPrint(line, "A{x:0>8}", .{i});
        line[63] = '\n';
    }
}

pub fn measure(init: std.process.Init, comptime Store: type, name: []const u8) !void {
    for ([_]u32{ window, 8 << 20 }) |size| {
        var store = try Store.init(init);
        defer store.deinit();
        const data = try init.gpa.alloc(u8, size);
        defer init.gpa.free(data);
        try fill(data);
        try store.replace(data);
        try reads(init.io, &store, name, data);
        try writes(init, &store, name, data);
    }
}

fn reads(io: std.Io, store: anytype, name: []const u8, data: []const u8) !void {
    const size: u32 = @intCast(data.len);
    var buf: [window]u8 = undefined;
    for ([_][]const u8{ "read-64", "read-64k", "shift-64k", "copy-64k" }) |op| {
        const copy = std.mem.eql(u8, op, "copy-64k");
        if (copy and !std.mem.eql(u8, name, "zembed")) continue;
        const len: u32 = if (std.mem.eql(u8, op, "read-64")) 64 else window;
        const shift: u32 = @intFromBool(std.mem.eql(u8, op, "shift-64k"));
        const windows = (size - shift) / len;
        if (windows == 0) continue;
        var times: [samples]f64 = undefined;
        for (0..samples + 1) |sample| {
            const start = std.Io.Timestamp.now(io, .awake);
            for (0..rounds) |n| {
                const offset: u32 = @intCast(n * 7919 % windows * len + shift);
                const expected = data[offset..][0..len];
                if (copy) {
                    @memcpy(buf[0..len], expected);
                } else if (try store.read(offset, buf[0..len]) != len) return error.ShortRead;
                if (sample == 0 and !std.mem.eql(u8, buf[0..len], expected)) return error.BadRange;
                std.mem.doNotOptimizeAway(&buf);
            }
            if (sample != 0) times[sample - 1] = elapsed(io, start, rounds);
        }
        report(name, size, op, &times);
    }
}

fn writes(init: std.process.Init, store: anytype, name: []const u8, data: []const u8) !void {
    const size: u32 = @intCast(data.len);
    const other = try init.gpa.dupe(u8, data);
    defer init.gpa.free(other);
    std.mem.reverse(u8, other);
    const buf = try init.gpa.alloc(u8, size + appends * 64 + 1);
    defer init.gpa.free(buf);
    for ([_]bool{ false, true }) |append| {
        const count = if (append) appends else (64 << 20) / size + 1;
        var times: [samples]f64 = undefined;
        for (0..samples + 1) |sample| {
            try store.replace(data);
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..count) |i| {
                if (append) {
                    try store.append(data[i * 64 ..][0..64]);
                } else try store.replace(if (i % 2 == 0) other else data);
            }
            if (sample != 0) times[sample - 1] = elapsed(init.io, start, count);
            const end = if (append) size + appends * 64 else size;
            if (try store.read(0, buf) != end) return error.BadSize;
            if (!std.mem.eql(u8, buf[0..size], if (append) data else other)) return error.BadWrite;
            if (!std.mem.eql(u8, buf[size..end], data[0 .. end - size])) return error.BadAppend;
        }
        report(name, size, if (append) "append-64" else "replace", &times);
    }
}
