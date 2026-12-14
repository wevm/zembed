//! Drive optional stages with a scoped registry, a bounded clock and an exclusive output file.
const std = @import("std");
const kernel = @import("kernel");
const install = @import("install");
const jobs = @import("jobs");
const expect = std.testing.expect;
const Allocator = std.mem.Allocator;

fn equal(a: []const u8, b: []const u8) !void {
    try expect(std.mem.eql(u8, a, b));
}

fn reject(expected: anytype, result: anytype) !void {
    if (result) |_| return error.ExpectedFailure else |err| try expect(err == expected);
}

pub fn exercise(gpa: Allocator) !void {
    try simulation(gpa);
    try children(gpa);
    try siblings(gpa);
    try filters(gpa);
}

fn filters(gpa: Allocator) !void {
    const payload = "abc\x00def";
    const registry = [_]kernel.Program{ jobs.program("gzip"), jobs.program("gunzip"), jobs.program("zcat") };
    const compressed = try kernel.Job.init(gpa, &registry, .{
        .name = "gzip",
        .stdin = payload,
    }, .{ .portable = true });
    defer compressed.deinit();
    const result = compressed.wait();
    try expect(result.code == 0);
    for (registry[1..]) |reader| {
        const job = try kernel.Job.init(gpa, &registry, .{
            .name = reader.name,
            .stdin = result.stdout,
        }, .{ .portable = true });
        defer job.deinit();
        const decoded = job.wait();
        try expect(decoded.code == 0);
        try equal(payload, decoded.stdout);
    }
}

const programs = [_]kernel.Program{
    jobs.program("xargs"),    jobs.program("yes"),   jobs.program("sleep"), jobs.program("timeout"),
    jobs.program("gtimeout"), jobs.program("false"), jobs.program("true"),  jobs.program("echo"),
};

fn pair(ctx: *kernel.Context) kernel.Action {
    if (!ctx.initial) return .{ .exit = ctx.code };
    return .{ .pipeline = &.{
        .{ .name = "sleep", .args = &.{".003"} },
        .{ .name = "sleep", .args = &.{".001"} },
    } };
}

fn siblings(gpa: Allocator) !void {
    var clock: kernel.Timer = .{ .now_ns = 0, .ceiling_ns = 3_000_000 };
    const registry = [_]kernel.Program{ jobs.program("sleep"), .{ .name = "pair", .run = pair } };
    const job = try kernel.Job.init(gpa, &registry, .{ .name = "pair", .clock = &clock }, .{});
    defer job.deinit();
    for ([_]u64{ 1_000_000, 3_000_000 }) |wake| {
        for (0..5) |_| {
            if (!job.step()) break;
        } else return error.Stalled;
        try expect(clock.wake_ns == wake);
        try clock.advance(wake);
    }
    try expect(job.wait().code == 0);
    try expect(job.wait().fuel == 6);
}

pub fn main(init: std.process.Init) !void {
    try exercise(init.gpa);
    try realClock(init.gpa, init.io);
    try destination(init.gpa, init.io);
    for ([_]kernel.Request{
        .{ .name = "sleep", .args = &.{"1.0000000001"} },
        .{ .name = "sleep", .args = &.{ "1d", ".1" } },
        .{ .name = "timeout", .args = &.{ "1", "/bin/true" } },
        .{ .name = "gtimeout", .args = &.{ "1", "yes" } },
        .{ .name = "xargs", .args = &.{ "-P", "4" } },
        .{ .name = "xargs", .args = &.{"sh"} },
    }) |request| try reject(error.Invalid, kernel.Job.init(init.gpa, &programs, request, .{}));
}

fn simulation(gpa: Allocator) !void {
    var clock = kernel.Timer{ .now_ns = 10, .ceiling_ns = 100_000_010 };
    const req: kernel.Request = .{ .name = "sleep", .args = &.{".001s"}, .clock = &clock };
    try reject(error.Denied, kernel.Job.init(gpa, &programs, req, .{ .portable = true }));
    const exhausted = try kernel.Job.init(gpa, &programs, req, .{ .fuel = 1 });
    defer exhausted.deinit();
    try expect(exhausted.step());
    try expect(!exhausted.step());
    try expect(clock.wake_ns == null);
    try expect(exhausted.wait().status == .limited);
    const job = try kernel.Job.init(gpa, &programs, req, .{});
    defer job.deinit();
    try expect(job.step());
    try expect(clock.wake_ns == 1_000_010);
    try reject(error.InvalidClock, clock.advance(9));
    try clock.advance(1_000_009);
    try expect(!job.step());
    try expect(clock.wake_ns == 1_000_010);
    try clock.advance(1_000_010);
    try expect(job.wait().code == 0);
    const cancel = try kernel.Job.init(gpa, &programs, req, .{});
    defer cancel.deinit();
    try expect(cancel.step());
    try expect(cancel.cancel().status == .cancelled);
    const sleep: kernel.Request = .{ .name = "sleep", .args = &.{"1"} };
    try reject(error.Denied, kernel.Job.init(gpa, &programs, sleep, .{}));
    try reject(error.Denied, kernel.Job.init(gpa, &programs, sleep, .{ .portable = true }));
    try reject(error.Limit, kernel.Job.init(gpa, &programs, .{
        .name = "sleep",
        .args = &.{"1"},
        .clock = &clock,
    }, .{}));
    for ([_][]const u8{ "timeout", "gtimeout" }) |name| {
        for ([_][]const u8{ "0", ".001", ".003" }, [_]u8{ 0, 124, 0 }) |limit, code| {
            clock = .{ .now_ns = 0, .ceiling_ns = 5_000_000 };
            const wrapper = try kernel.Job.init(gpa, &programs, .{
                .name = name,
                .args = &.{ limit, "sleep", ".002" },
                .clock = &clock,
            }, .{});
            defer wrapper.deinit();
            try expect(wrapper.step());
            try expect(wrapper.step());
            try expect(clock.wake_ns == @as(u64, if (code == 124) 1_000_000 else 2_000_000));
            try clock.advance(clock.wake_ns.?);
            try expect(wrapper.wait().code == code);
        }
    }
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn realClock(gpa: Allocator, io: std.Io) !void {
    for ([_]bool{ false, true }) |wrapped| {
        const start = now(io);
        var clock = kernel.Timer{ .now_ns = start, .ceiling_ns = start + 2_000_000_000 };
        const job = try kernel.Job.init(gpa, &programs, .{
            .name = if (wrapped) "timeout" else "sleep",
            .args = if (wrapped) &.{ ".002", "sleep", "1" } else &.{".002"},
            .clock = &clock,
        }, .{});
        defer job.deinit();
        for (0..12) |_| {
            try clock.advance(now(io));
            if (!job.step()) break;
            if (clock.wake_ns) |end| try io.sleep(.fromNanoseconds(end -| now(io)), .awake);
        } else return error.Stalled;
        try expect(now(io) - start >= 2_000_000);
        try expect(job.wait().code == @as(u8, if (wrapped) 124 else 0));
    }
}

fn children(gpa: Allocator) !void {
    const req: kernel.Request = .{
        .name = "xargs",
        .args = &.{ "-0", "-n", "2", "echo", "id" },
        .stdin = "a b\x00c\x00d\x00",
    };
    const allowed = try kernel.Job.init(gpa, &programs, req, .{ .portable = true });
    defer allowed.deinit();
    try equal("id a b c\nid d\n", allowed.wait().stdout);
    try reject(error.Denied, kernel.Job.init(gpa, programs[0..7], req, .{ .portable = true }));
    var shadow = programs;
    shadow[7].run = pair;
    try reject(error.Denied, kernel.Job.init(gpa, &shadow, req, .{}));
    const failed = try kernel.Job.init(gpa, &programs, .{
        .name = "xargs",
        .args = &.{"false"},
        .stdin = "x",
    }, .{});
    defer failed.deinit();
    try expect(failed.wait().code == 123);
    const stream = try kernel.Job.init(gpa, &programs, .{
        .name = "yes",
        .args = &.{ "a", "B" },
    }, .{ .fuel = 2, .output_bytes = 9 });
    defer stream.deinit();
    const result = stream.wait();
    try expect(result.status == .limited);
    try expect(result.truncated);
    try equal("a B\na B\na", result.stdout);
}

fn destination(gpa: Allocator, io: std.Io) !void {
    const registry = [_]kernel.Program{.{
        .name = "install",
        .run = install.poll,
        .admit = install.admit,
    }};
    const cwd = std.Io.Dir.cwd();
    var random: [12]u8 = undefined;
    io.random(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    try cwd.createDir(io, &name, .fromMode(0o700));
    defer cwd.deleteTree(io, &name) catch unreachable;
    var dir = try cwd.openDir(io, &name, .{});
    defer dir.close(io);
    const request: kernel.Request = .{
        .name = "install",
        .args = &.{ "-m", "0640", "in", "out" },
        .host = &dir,
    };
    try reject(error.Invalid, kernel.Job.init(gpa, &registry, .{
        .name = "install",
        .args = &.{ "in", "../out" },
        .host = &dir,
    }, .{}));
    for ([_]bool{ false, true, true }, [_]u16{ 0, 0o600, 0o640 }) |write, applied| {
        const job = try kernel.Job.init(gpa, &registry, request, .{ .write = write });
        defer job.deinit();
        try expect(job.step());
        const read = job.pending(0) orelse return error.NoRead;
        try equal("in", read.path);
        try expect(job.complete(0, read.id, .{ .ok = "payload" }));
        try expect(job.step());
        if (!write) {
            try expect(job.pending(0) == null);
            try expect(job.wait().status == .failed);
            continue;
        }
        const put = job.pending(0) orelse return error.NoWrite;
        try equal("out", put.path);
        try equal("payload", put.data);
        const file = try dir.createFile(io, put.path, .{ .exclusive = true, .read = true });
        defer dir.deleteFile(io, put.path) catch unreachable;
        defer file.close(io);
        try file.writeStreamingAll(io, put.data);
        try file.setPermissions(io, .fromMode(applied));
        const actual: u16 = @intCast((try file.stat(io)).permissions.toMode() & 0o777);
        try expect(actual == applied);
        var data: [8]u8 = undefined;
        try equal("payload", data[0..try file.readPositionalAll(io, &data, 0)]);
        var ack: [2]u8 = undefined;
        std.mem.writeInt(u16, &ack, actual, .little);
        try expect(job.complete(0, put.id, .{ .ok = &ack }));
        if (actual == 0o640) {
            try expect(job.wait().code == 0);
        } else try expect(job.wait().status == .failed);
    }
}
