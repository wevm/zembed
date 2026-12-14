//! Compare one Job pipeline edge with a Linux pipe and one direct copy.
//! The parent rotates subjects and starts one fresh worker per cold and warm pair.
const std = @import("std");
const kernel = @import("kernel");
const linux = std.os.linux;
const assert = std.debug.assert;
const block = 4096;
const payload = 65536;
const widths = [_]u32{ 1, 10, 50 };
const max_width = widths[widths.len - 1];
const stride = 64;
const Input = [payload + stride * (max_width - 1)]u8;
const subjects = [_][]const u8{ "job", "pipe", "copy" };
const phases = [_][]const u8{ "cold", "warm" };
const rounds = 41;

fn pipeline(ctx: *kernel.Context) kernel.Action {
    assert(ctx.state.len != 0);
    if (ctx.initial) return .{ .pipeline = &.{ .{ .name = "cat" }, .{ .name = "cat" } } };
    return .{ .exit = ctx.code };
}

fn cat(ctx: *kernel.Context) kernel.Action {
    assert(ctx.state[0] <= 1);
    if (ctx.broken) return .fail;
    if (ctx.eof) return .{ .exit = 0 };
    if (ctx.state[0] == 0) {
        ctx.state[0] = 1;
        return .{ .read = block };
    }
    assert(ctx.input.len <= block);
    ctx.state[0] = 0;
    return .{ .stdout = ctx.input };
}

const programs = [_]kernel.Program{
    .{ .name = "pipeline", .run = pipeline },
    .{ .name = "cat", .run = cat },
};

const Session = union(enum) {
    job: *kernel.Job,
    pipe: struct { fds: [2]i32, out: []u8 },
    copy: []u8,

    fn open(allocator: std.mem.Allocator, subject: u32, input: []const u8) !Session {
        assert(input.len == payload);
        assert(subject < subjects.len);
        if (subject == 0) return .{ .job = try kernel.Job.init(allocator, &programs, .{
            .name = "pipeline",
            .stdin = input,
        }, .{}) };
        const out = try allocator.alloc(u8, payload);
        if (subject == 2) return .{ .copy = out };
        var fds: [2]i32 = undefined;
        if (linux.pipe(&fds) != 0) return error.PipeOpen;
        return .{ .pipe = .{ .fds = fds, .out = out } };
    }

    fn close(self: Session) void {
        switch (self) {
            .job => |j| j.deinit(),
            .pipe => |p| for (p.fds) |fd| {
                assert(fd >= 0);
                const rc = linux.close(fd);
                assert(rc == 0);
            },
            .copy => {},
        }
    }

    fn transfer(self: Session, input: []const u8) ![]const u8 {
        assert(input.len == payload);
        assert(input.len % block == 0);
        switch (self) {
            .job => |j| {
                const result = j.wait();
                if (result.status != .exited or result.code != 0) return error.JobFailed;
                if (result.truncated or result.stderr.len != 0) return error.BadStreams;
                return result.stdout;
            },
            .pipe => |p| {
                for (0..payload / block) |i| {
                    const at = i * block;
                    if (linux.write(p.fds[1], input[at..].ptr, block) != block)
                        return error.ShortWrite;
                    if (linux.read(p.fds[0], p.out[at..].ptr, block) != block)
                        return error.ShortRead;
                }
                return p.out;
            },
            .copy => |out| {
                @memcpy(out, input);
                return out;
            },
        }
    }
};

fn now(clock: linux.clockid_t) !u64 {
    var t: linux.timespec = undefined;
    if (linux.clock_gettime(clock, &t) != 0) return error.Clock;
    assert(t.nsec >= 0);
    assert(t.nsec < std.time.ns_per_s);
    return @intCast(t.sec * std.time.ns_per_s + t.nsec);
}

// Read the live fleet, not the parent's inherited high-water mark.
fn resident(io: std.Io) !u64 {
    var buffer: [4096]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, "/proc/self/smaps_rollup", &buffer);
    var fields = std.mem.tokenizeAny(u8, text, " \n\t");
    while (fields.next()) |field| {
        if (!std.mem.eql(u8, field, "Rss:")) continue;
        const n = try std.fmt.parseInt(u64, fields.next() orelse break, 10);
        if (!std.mem.eql(u8, fields.next() orelse break, "kB")) break;
        return n * 1024;
    }
    return error.NoRss;
}

const Sample = extern struct {
    wall: u64,
    setup: u64,
    transfer: u64,
    cpu: u64,
    rss: u64,
    bytes: u64,
    errors: u64,
};

fn measure(io: std.Io, allocator: std.mem.Allocator, id: u32, input: *const Input) !Sample {
    var slots: [max_width]Session = undefined;
    var outputs: [max_width][]const u8 = undefined;
    const width = widths[id / subjects.len];
    const subject: u32 = @intCast(id % subjects.len);
    assert(width <= slots.len);
    var live: u32 = 0;
    defer for (slots[0..live]) |s| s.close();
    const cpu = try now(.PROCESS_CPUTIME_ID);
    const start = try now(.MONOTONIC);
    for (slots[0..width], 0..) |*s, i| {
        s.* = try Session.open(allocator, subject, input[i * stride ..][0..payload]);
        live += 1;
    }
    const ready = try now(.MONOTONIC);
    for (slots[0..width], outputs[0..width], 0..) |s, *out, i| {
        out.* = try s.transfer(input[i * stride ..][0..payload]);
    }
    const end = try now(.MONOTONIC);
    const spent = try now(.PROCESS_CPUTIME_ID) - cpu;
    assert(live == width);
    var bytes: u64 = 0;
    var errors: u64 = 0;
    for (outputs[0..width], 0..) |out, i| {
        bytes += out.len;
        if (!std.mem.eql(u8, input[i * stride ..][0..payload], out)) errors += 1;
    }
    return .{
        .wall = end - start,
        .setup = ready - start,
        .transfer = end - ready,
        .cpu = spent,
        .rss = try resident(io),
        .bytes = bytes,
        .errors = errors,
    };
}

const Pair = [phases.len]Sample;
const cases = widths.len * subjects.len;

fn worker(io: std.Io, id: u32) !void {
    if (id >= cases) return error.BadCase;
    var input: Input align(stride) = undefined;
    var random = std.Random.DefaultPrng.init(123);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var pair: Pair = undefined;
    for (0..3) |i| {
        random.random().bytes(&input);
        const row = try measure(io, arena.allocator(), id, &input);
        assert(row.errors <= widths[id / subjects.len]);
        assert(row.wall == row.setup + row.transfer);
        if (i == 0) pair[0] = row;
        if (i == 1 and row.errors != 0) return error.BadPrime;
        if (i == 2) pair[1] = row;
        if (i != 2 and !arena.reset(.retain_capacity)) return error.NoReuse;
    }
    try std.Io.File.stdout().writeStreamingAll(io, std.mem.asBytes(&pair));
}

fn collect(init: std.process.Init, exe: []const u8, id: u32) !Pair {
    assert(id < cases);
    var buf: [10]u8 = undefined;
    const child = try std.process.run(init.gpa, init.io, .{
        .argv = &.{ exe, try std.fmt.bufPrint(&buf, "{d}", .{id}) },
        .stdout_limit = .limited(@sizeOf(Pair) + 1),
        .stderr_limit = .limited(4096),
    });
    defer init.gpa.free(child.stdout);
    defer init.gpa.free(child.stderr);
    if (child.term != .exited or child.term.exited != 0 or child.stdout.len != @sizeOf(Pair)) {
        std.debug.print("case {d}: {any} {s}\n", .{ id, child.term, child.stderr });
        return error.WorkerFailed;
    }
    assert(child.stdout.len == @sizeOf(Pair));
    return std.mem.bytesToValue(Pair, child.stdout);
}

const Rows = [cases][phases.len][rounds]Sample;

fn report(out: *std.Io.Writer, rows: *const Rows) !void {
    for (rows, 0..) |*group, id| {
        const subject = subjects[id % subjects.len];
        const width = widths[id / subjects.len];
        for (group, phases) |*samples, phase| {
            const keys = .{ "wall", "setup", "transfer", "cpu", "rss", "bytes", "errors" };
            const units = .{ "ns", "ns", "ns", "ns", "B", "B", "" };
            inline for (keys, units) |key, unit| {
                var values: [rounds]u64 = undefined;
                for (samples, &values) |s, *v| v.* = @field(s, key);
                std.mem.sort(u64, &values, {}, std.sort.asc(u64));
                for ([_]u32{ 50, 95 }) |p| {
                    const rank = (rounds * p + 99) / 100;
                    assert(rank > 0);
                    assert(rank <= rounds);
                    try out.print("{s}: jobs-{s}-p{d} {s}-{d} {d}{s}\n", .{
                        subject, key, p, phase, width, values[rank - 1], unit,
                    });
                }
            }
        }
    }
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2) return worker(init.io, try std.fmt.parseInt(u32, args[1], 10));
    if (args.len != 1) return error.BadArguments;
    var buffer: [8192]u8 = undefined;
    var stream = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stream.interface;
    try out.writeAll("subject,sessions,phase,round,wall_ns,setup_ns,transfer_ns,cpu_ns," ++
        "rss_bytes,output_bytes,errors\n");
    var rows: Rows = undefined;
    var errors: u64 = 0;
    for (0..rounds) |r| {
        for (0..cases) |offset| {
            const id: u32 = @intCast((offset + r) % cases);
            const pair = try collect(init, args[0], id);
            for (pair, phases, 0..) |s, phase, i| {
                assert(s.wall >= s.setup);
                assert(s.wall >= s.transfer);
                rows[id][i][r] = s;
                errors += s.errors;
                try out.print("{s},{d},{s},{d},{d},{d},{d},{d},{d},{d},{d}\n", .{
                    subjects[id % subjects.len], widths[id / subjects.len], phase,      r + 1,
                    s.wall,                      s.setup,                   s.transfer, s.cpu,
                    s.rss,                       s.bytes,                   s.errors,
                });
            }
        }
        try out.flush();
    }
    if (errors != 0) return error.OutputMismatch;
    if (init.environ_map.get("UPHILL_METRICS")) |path| {
        const file = try std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = false });
        defer file.close(init.io);
        var metrics = file.writer(init.io, &buffer);
        try metrics.seekTo(try file.length(init.io));
        return report(&metrics.interface, &rows);
    }
    var metrics = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    try report(&metrics.interface, &rows);
}
