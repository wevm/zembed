//! Median warm nanoseconds per operation through the public Zig SDK. Match bindings/ts/scripts/files.ts.
const std = @import("std");
const sdk = @import("sdk");
const workload = @import("workload.zig");
const samples = workload.samples;
const rounds = workload.rounds;
const Operation = enum {
    @"read-line",
    @"read-edit",
    @"resize-first",
    @"append-stream",
};

const Store = struct {
    box: sdk.Runtime,

    pub fn init(process: std.process.Init) !Store {
        return .{ .box = try sdk.Runtime.createLite(process.gpa, process.io, .{
            .tools = &.{sdk.fs(.{})},
            .files = &.{.{ .path = workload.path, .data = "" }},
        }) };
    }

    pub fn deinit(self: *Store) void {
        self.box.deinit();
    }

    pub fn read(self: *Store, at: u32, buf: []u8) !u32 {
        const bytes = try self.box.fs.readFile(.{
            .path = workload.path,
            .offset = at,
            .buffer = buf,
        });
        return @intCast(bytes.len);
    }

    pub fn replace(self: *Store, data: []const u8) !void {
        const r = try self.box.fs.writeFile(.{
            .mode = .replace,
            .path = workload.path,
            .data = data,
        });
        if (r != .committed) return error.BadWrite;
    }

    pub fn append(self: *Store, data: []const u8) !void {
        const r = try self.box.fs.appendFile(.{ .path = workload.path, .data = data });
        if (r != .committed) return error.BadAppend;
    }
};

pub fn main(init: std.process.Init) !void {
    try workload.measure(init, Store, "zembed");
    for ([_]u32{ 64 << 10, 8 << 20 }) |size| {
        const data = try init.gpa.alloc(u8, size);
        defer init.gpa.free(data);
        try workload.fill(data);
        const line = data[0..64];
        const expected = data[size - 128 ..][0..64];
        var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
            .tools = &.{sdk.fs(.{})},
            .files = &.{.{ .path = "/work/log", .data = data }},
        });
        defer box.deinit();
        var buf: [65]u8 = undefined;
        const window: sdk.Runtime.Files.Lines = .{
            .path = "log",
            .buffer = buf[0..64],
            .start_line = size / 64 - 1,
            .line_count = 1,
        };
        for (std.enums.values(Operation)) |op| {
            var times: [samples]f64 = undefined;
            for (0..samples + 1) |sample| {
                const start = std.Io.Timestamp.now(init.io, .awake);
                for (0..rounds) |n| switch (op) {
                    .@"read-line" => {
                        const text = try box.fs.readText(window);
                        if (!std.mem.eql(u8, text.text, expected)) return error.BadLine;
                    },
                    .@"read-edit", .@"resize-first" => {
                        const text = try box.fs.readText(if (op == .@"read-edit") window else .{
                            .path = "log",
                            .buffer = buf[0..65],
                            .line_count = 1,
                        });
                        const other: []const u8 = if (op == .@"read-edit") "B" else "BB";
                        const even = n % 2 == 0;
                        const result = try box.fs.edit(.{
                            .file = text.file,
                            .old_text = if (even) "A" else other,
                            .new_text = if (even) other else "A",
                        });
                        if (result != .committed) return error.BadEdit;
                    },
                    .@"append-stream" => {
                        const r = try box.fs.appendFile(.{ .path = "log", .data = line });
                        if (r != .committed) return error.BadAppend;
                    },
                };
                if (sample > 0) times[sample - 1] = workload.elapsed(init.io, start, rounds);
            }
            workload.report("zembed", size, @tagName(op), &times);
        }
        const end = size + (samples + 1) * rounds * 64;
        const tail = try box.fs.readFile(.{ .path = "log", .offset = end - 64, .buffer = &buf });
        if (!std.mem.eql(u8, tail, line)) return error.BadTail;
        try replaceAndRead(init.io, &box, data, window);
    }
}

// Include the first text lookup. Deferring indexing must not hide work from the benchmark.
fn replaceAndRead(
    io: std.Io,
    box: *sdk.Runtime,
    data: []u8,
    window: sdk.Runtime.Files.Lines,
) !void {
    const count = (8 << 20) / @as(u32, @intCast(data.len)) + 1;
    const expected = data[data.len - 128 ..][0..64];
    for ([_][]const u8{ "replace-line", "replace-utf8", "replace-invalid" }, 0..) |name, j| {
        if (j == 1) {
            for (0..data.len / 64) |i| @memcpy(data[i * 64 + 16 ..][0..4], "🐈");
        }
        if (j == 2) data[data.len - 2] = 0xff;
        var times: [samples]f64 = undefined;
        for (0..samples + 1) |sample| {
            const start = std.Io.Timestamp.now(io, .awake);
            for (0..count) |_| {
                expected[0] ^= 1;
                const r = try box.fs.writeFile(.{ .mode = .replace, .path = "log", .data = data });
                if (r != .committed) return error.BadWrite;
                const text = box.fs.readText(window) catch |err| {
                    if (j == 2 and err == error.InvalidText) continue;
                    return err;
                };
                if (j == 2 or !std.mem.eql(u8, text.text, expected)) return error.BadLine;
            }
            if (sample > 0) times[sample - 1] = workload.elapsed(io, start, count);
        }
        workload.report("zembed", @intCast(data.len), name, &times);
    }
}
