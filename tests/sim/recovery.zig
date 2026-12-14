//! Drive the portable host ABI at every reservation and checkpoint of the bounded programs.
const std = @import("std");
const kernel = @import("kernel");
const recovery = @import("recovery");
const expect = std.testing.expect;

const Host = struct {
    buf: []u8,
    head: [recovery.capacity]u8 = undefined,
    len: u32 = 0,

    fn call(self: *Host, op: u32, input: []const u8, expected: u32) ![]const u8 {
        const buf = self.buf;
        @memset(buf[0..128], 0);
        buf[0] = 'm';
        buf[64] = 'j';
        @memcpy(buf[128..][0..self.len], self.head[0..self.len]);
        @memcpy(buf[128 + self.len ..][0..input.len], input);
        const status = recovery.recovery_run(buf.ptr, op, self.len, @intCast(input.len), 64, 15);
        try std.testing.expectEqual(expected, status);
        if (status != 0) return "";
        const n = std.mem.readInt(u32, buf[0..4], .little);
        const result = buf[4..][0..n];
        if (op != 6) {
            @memcpy(self.head[0..n], result);
            self.len = n;
        }
        return result;
    }
};

fn drive(buf: []u8, op: u32, input: []const u8, cut: u32) !u32 {
    var host: Host = .{ .buf = buf };
    const output = switch (op) {
        12 => "42\n",
        13 => "hi",
        else => input,
    };
    _ = try host.call(0, "", 0);
    _ = try host.call(op, input, 0);
    _ = try host.call(op, input, 3);
    var lost: u32 = 0;
    for (0..32) |i| {
        if (op < 12) {
            try expect(host.len == 180 + 37 + input.len);
            try std.testing.expectEqualSlices(u8, input, host.head[217..host.len]);
        }
        const receipt = try host.call(6, "", 0);
        const used = std.mem.readInt(u32, receipt[1..5], .little);
        try expect(used == i + lost);
        try expect(std.mem.startsWith(u8, output, receipt[5..]));
        if (receipt[0] != 0) {
            try expect(receipt[0] == 1);
            try std.testing.expectEqualSlices(u8, output, receipt[5..]);
            const saved = host.head;
            _ = try host.call(5, "", 0);
            try std.testing.expectEqualSlices(u8, saved[0..host.len], host.head[0..host.len]);
            return used - lost;
        }
        if (cut == 2 * i) {
            _ = try host.call(4, "", 0);
            host.head[host.len - 1] ^= 1;
            _ = try host.call(5, "", 7);
            host.head[host.len - 1] ^= 1;
            _ = try host.call(5, "", 0);
        }
        _ = try host.call(2, "", 0);
        if (cut == 2 * i + 1) {
            _ = try host.call(5, "", 3);
            _ = try host.call(7, "", 0);
            _ = try host.call(2, "", 0);
            lost += 1;
        }
        _ = try host.call(3, "", 0);
    }
    return error.NoProgress;
}

fn parent(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{.{ .name = "child" }} };
}

fn child(ctx: *kernel.Context) kernel.Action {
    if (ctx.initial) return .{ .stdout = "started" };
    return .{ .exit = 0 };
}

fn admission(gpa: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |portable| {
        const programs = [_]kernel.Program{
            .{ .name = "parent", .run = parent, .portable = true },
            .{ .name = "child", .run = child, .portable = portable },
        };
        const job = try kernel.Job.init(gpa, &programs, .{ .name = "parent" }, .{
            .portable = true,
            .read = false,
            .write = false,
        });
        defer job.deinit();
        const result = job.wait();
        try expect(result.status == (if (portable) kernel.Status.exited else kernel.Status.failed));
        try expect(result.fuel == (if (portable) @as(u64, 4) else 1));
        try std.testing.expectEqualStrings(if (portable) "started" else "", result.stdout);
    }
}

pub fn main(init: std.process.Init) !void {
    try admission(init.gpa);
    const buf = try init.gpa.alloc(u8, recovery.capacity);
    defer init.gpa.free(buf);
    var input: [4096]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i * 151 + 65);
    var schedules: u32 = 0;
    for ([_]u32{ 1, 9 }) |op| {
        for ([_][]const u8{ "", "A", "AB", "\x00\xffA", &input }) |bytes| {
            const steps = try drive(buf, op, bytes, 99);
            for (0..2 * steps) |cut| {
                try expect(steps == try drive(buf, op, bytes, @intCast(cut)));
                schedules += 1;
            }
        }
    }
    for ([_]u32{ 12, 13 }, [_][]const u8{ "x = 40\nprint(x + 2)", "printf hi | cat" }) |op, source| {
        const steps = try drive(buf, op, source, 99);
        try expect(steps > 1);
        for (0..2 * steps) |cut| {
            try expect(steps == try drive(buf, op, source, @intCast(cut)));
            schedules += 1;
        }
    }
    std.debug.print("recovery: {d} checkpoint and reservation cuts\n", .{schedules});
}
