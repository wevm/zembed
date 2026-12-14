//! Drive the portable host ABI at reservations, checkpoints and effect acceptance.
const std = @import("std");
const kernel = @import("kernel");
const recovery = @import("recovery");
const expect = std.testing.expect;

const Host = struct {
    buf: []u8,
    grants: u32 = 15,
    head: [recovery.capacity]u8 = undefined,
    len: u32 = 0,

    fn call(self: *Host, op: u32, input: []const u8, expected: u32) ![]const u8 {
        const buf = self.buf;
        @memset(buf[0..128], 0);
        buf[0] = 'm';
        @memcpy(buf[64..68], "copy");
        @memcpy(buf[128..][0..self.len], self.head[0..self.len]);
        @memcpy(buf[128 + self.len ..][0..input.len], input);
        const size: u32 = @intCast(input.len);
        const status = recovery.recovery_run(buf.ptr, op, self.len, size, 64, self.grants);
        try std.testing.expectEqual(expected, status);
        if (status != 0) return "";
        const n = std.mem.readInt(u32, buf[0..4], .little);
        const result = buf[4..][0..n];
        if (op != 6 and op != 17 and op != 22 and op != 24) {
            @memcpy(self.head[0..n], result);
            self.len = n;
        }
        return result;
    }
};

fn effects(buf: []u8) !void {
    // The journal treats the authenticated snapshot as opaque bytes.
    const snapshot = "snapshot";
    const arguments = "[1]";
    var intent: [72 + snapshot.len + arguments.len]u8 = @splat(0);
    std.mem.writeInt(u32, intent[0..4], 1, .little);
    @memcpy(intent[4..10], "append");
    std.mem.writeInt(u32, intent[68..72], snapshot.len, .little);
    @memcpy(intent[72..], snapshot ++ arguments);
    const call = intent[0..68];
    const reply = "\x01\x00\x00\x00ok";
    for ([_]bool{ false, true }) |takeover| {
        var host: Host = .{ .buf = buf, .grants = 16 };
        _ = try host.call(0, "", 0);
        _ = try host.call(14, &intent, 0);
        _ = try host.call(16, reply, 3);
        _ = try host.call(15, call, 0);
        _ = try host.call(15, call, 3);
        _ = try host.call(4, "", 3);
        if (takeover) {
            _ = try host.call(7, "", 0);
        } else {
            _ = try host.call(16, reply, 0);
        }
        _ = try host.call(15, call, 3);
        _ = try host.call(16, reply, 3);
        const receipt = try host.call(17, "", 0);
        try expect(receipt[0] == @as(u8, if (takeover) 1 else 2));
        try expect(std.mem.readInt(u32, receipt[1..5], .little) == 1);
        const payload = if (takeover) "snapshot[1]" else "snapshot[1]ok";
        try std.testing.expectEqualStrings(payload, receipt[5 + 76 ..]);
    }
}

fn batches(buf: []u8) !void {
    // Three identical tools with distinct calls arrive in CAB order.
    const start = 16 + 3 * 74;
    var intent: [start + 1]u8 = @splat(0);
    intent[0] = 3;
    intent[12] = 1;
    for (0..3) |i| {
        const entry = intent[16 + 74 * i ..][0..74];
        entry[0] = @intCast(i + 1);
        @memcpy(entry[4..8], "next");
        entry[68] = 2;
        @memcpy(entry[72..], "[]");
    }
    intent[start] = 'S';
    var denied: Host = .{ .buf = buf };
    _ = try denied.call(0, "", 0);
    _ = try denied.call(18, &intent, 6);
    var host: Host = .{ .buf = buf, .grants = 16 };
    _ = try host.call(0, "", 0);
    _ = try host.call(18, &intent, 0);
    try expect(host.head[177] == 32);
    intent[start] = 'X';
    _ = try host.call(19, &intent, 6);
    intent[start] = 'S';
    _ = try host.call(19, &intent, 0);
    const replies = [_][]const u8{ "\x03\x00\x00\x00C", "\x01\x00\x00\x00A", "\x02\x00\x00\x00B" };
    for (replies, 0..) |reply, i| {
        _ = try host.call(21, replies[0], 3);
        var lost = host;
        _ = try lost.call(7, "", 0);
        _ = try lost.call(19, &intent, 3);
        _ = try lost.call(20, reply, 3);
        _ = try lost.call(21, replies[0], 3);
        const partial = try lost.call(22, "", 0);
        try expect(partial[0] == 1);
        try expect(std.mem.readInt(u32, partial[13..17], .little) == i);
        _ = try host.call(20, reply, 0);
        _ = try host.call(20, reply, 3);
    }
    // Grow over the receipt tail, then shrink back to a single byte.
    var large: [4 + (20 << 10)]u8 = @splat('C');
    @memcpy(large[0..4], replies[0][0..4]);
    for (replies, 0..) |reply, i| {
        _ = try host.call(7, "", 0);
        _ = try host.call(19, &intent, 3);
        _ = try host.call(21, replies[(i + 1) % 3], 6);
        const update = if (i == 0) &large else reply;
        _ = try host.call(21, update, 0);
        const saved = try host.call(22, "", 0);
        try expect(saved[0] == 2);
        try expect(std.mem.readInt(u32, saved[1..5], .little) == 3);
        try expect(std.mem.readInt(u32, saved[9..13], .little) == i + 1);
        const snapshot = saved[5 + start ..];
        try std.testing.expectEqualSlices(u8, update[4..], snapshot[0 .. update.len - 4]);
        const tail = snapshot[update.len - 4 ..];
        for (replies, 0..) |item, j| {
            try expect(std.mem.readInt(u32, tail[9 * j ..][0..4], .little) == item[0]);
            try expect(tail[9 * j + 8] == item[4]);
        }
    }
    _ = try host.call(21, replies[2], 3);
}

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

// PY-011. An append distinguishes a lost approval from a lost settlement on disk.
const Files = struct {
    io: std.Io,
    file: std.Io.File,
    host: Host,
    cut: u32,
    calls: u32 = 0,
    lost: u32 = 0,

    const binding = "0123456789abcdef0123456789abcdef";
    const source = binding ++ "\x03print('a')\n" ++
        "open('log','a').write('ok')\nprint(open('log').read())";
    const requests = [_][]const u8{
        binding ++ "\x01\x00\x00\x00\x02\x03\x00\x00\x00log",
        binding ++ "\x02\x00\x00\x00\x02\x03\x00\x00\x00logok",
        binding ++ "\x03\x00\x00\x00\x00\x03\x00\x00\x00log",
    };

    // Before commit the new owner sees only the previous head, not the proposal.
    fn commit(self: *Files, point: u32, op: u32, input: []const u8) !void {
        var proposal = self.host;
        _ = try proposal.call(op, input, 0);
        if (self.cut != point) self.host = proposal;
        if (self.cut == point or self.cut == point + 1) {
            _ = try self.host.call(7, "", 0);
            if (self.cut == point and (op == 2 or op == 25)) {
                _ = try self.host.call(op, input, 0);
            }
        }
    }

    fn ordinary(self: *Files, point: u32) !void {
        try self.commit(point, 2, "");
        if (self.cut == point + 1 or self.cut == point + 2) {
            if (self.cut == point + 2) try self.commit(point + 2, 3, "");
            self.lost += 1;
            _ = try self.host.call(3, "", 3);
            _ = try self.host.call(2, "", 0);
            _ = try self.host.call(3, "", 0);
        } else try self.commit(point + 2, 3, "");
    }

    fn effect(self: *Files, point: u32, pending: []const u8) !bool {
        try expect(self.calls < requests.len);
        const request = requests[self.calls];
        try expect(pending[0] == 0);
        try std.testing.expectEqualSlices(u8, request, pending[1..]);
        var reply: [48]u8 = @splat(0);
        @memcpy(reply[0..36], request[0..36]);
        const host = &self.host;
        _ = try host.call(2, "", 3);
        _ = try host.call(26, reply[0..37], 3);
        var bad: [46]u8 = undefined;
        @memcpy(bad[0..request.len], request);
        for ([_]u32{ 0, 32, 36, 37, 41, 45 }) |i| {
            if (i >= request.len) continue;
            bad[i] ^= 1;
            _ = try host.call(25, bad[0..request.len], 6);
            bad[i] ^= 1;
        }
        try self.commit(point, 25, request);
        _ = try host.call(25, request, 3);
        _ = try host.call(3, "", 3);
        var n: u32 = 37;
        if (self.cut != point + 1) {
            const approved = try host.call(24, "", 0);
            try expect(approved[0] == 1);
            try std.testing.expectEqualSlices(u8, request, approved[1..]);
            self.calls += 1;
            if (request[36] == 2) {
                try self.file.writeStreamingAll(self.io, approved[45..]);
            } else {
                n += @intCast(try self.file.readPositionalAll(self.io, reply[37..], 0));
            }
            for ([_]u32{ 0, 32 }) |i| {
                reply[i] ^= 1;
                _ = try host.call(26, reply[0..n], 6);
                reply[i] ^= 1;
            }
            try self.commit(point + 2, 26, reply[0..n]);
        }
        _ = try host.call(26, reply[0..n], 3);
        _ = try host.call(25, request, 3);
        try expect((try host.call(24, "", 0)).len == 0);
        return self.cut == point + 1 or self.cut == point + 2;
    }

    fn run(self: *Files) !u32 {
        try self.file.writeStreamingAll(self.io, "old:");
        _ = try self.host.call(0, "", 0);
        _ = try self.host.call(23, source, 0);
        var uncertain = false;
        for (0..64) |i| {
            const result = try self.host.call(6, "", 0);
            try expect(std.mem.readInt(u32, result[1..5], .little) == i + self.lost);
            if (uncertain or result[0] != 0) {
                try expect(result[0] == @as(u8, if (uncertain) 4 else 1));
                const stdout: []const u8 = if (uncertain) "a\n" else "a\nold:ok\n";
                try std.testing.expectEqualStrings(stdout, result[5..]);
                if (uncertain) {
                    const head = self.host.head[0..self.host.len];
                    try expect(std.mem.endsWith(u8, head, "Uncertain\n"));
                } else try expect(self.calls == 3);
                var data: [12]u8 = undefined;
                const n = try self.file.readPositionalAll(self.io, &data, 0);
                const log: []const u8 = if (self.calls >= 2) "old:ok" else "old:";
                try std.testing.expectEqualStrings(log, data[0..n]);
                return @intCast(4 * i);
            }
            const pending = try self.host.call(24, "", 0);
            const point: u32 = @intCast(4 * i);
            if (pending.len == 0) {
                try self.ordinary(point);
            } else uncertain = try self.effect(point, pending);
        }
        return error.NoProgress;
    }
};

fn files(io: std.Io, buf: []u8) !void {
    const cwd = std.Io.Dir.cwd();
    var random: [12]u8 = undefined;
    io.random(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    try cwd.createDir(io, &name, .fromMode(0o700));
    defer cwd.deleteTree(io, &name) catch unreachable;
    var dir = try cwd.openDir(io, &name, .{});
    defer dir.close(io);
    var cuts: u32 = 0;
    for (0..257) |i| {
        const file = try dir.createFile(io, "log", .{ .read = true });
        defer file.close(io);
        var sim: Files = .{
            .io = io,
            .file = file,
            .host = .{ .buf = buf, .grants = 20 },
            .cut = if (i == 0) 256 else @intCast(i - 1),
        };
        const count = try sim.run();
        if (i == 0) cuts = count;
        if (i == cuts) break;
    }
    std.debug.print("recovery: {d} Python file cuts\n", .{cuts});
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
    try effects(buf);
    try batches(buf);
    try files(init.io, buf);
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
