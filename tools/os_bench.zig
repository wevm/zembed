//! Alternate isolated workers. Publish metrics only after every requested round succeeds.
const std = @import("std");
const Io = std.Io;
const Text = []const u8;
const eql = std.mem.eql;
const max_rounds = 100;
const fields = [_]Text{ "wall", "cpu", "resume", "peak", "snapshot" };
const phases = [_]Text{ "cold", "warm" };
const Sample = [fields.len]u64;
const Pair = [2]Sample;
const Stack = struct { name: Text, command: []const Text, bytes: u64, check: bool };

fn size(io: Io, path: Text) !u64 {
    return (try Io.Dir.cwd().statFile(io, path, .{})).size;
}

fn stack(io: Io, name: Text) !Stack {
    if (eql(u8, name, "wasm")) {
        var total = try size(io, "bindings/ts/dist/internal/zembed-jobs.wasm");
        inline for (.{ "cell", "sh", "python" }) |module| {
            total += try size(io, "zig-out/bin/zembed-" ++ module ++ ".wasm");
        }
        return .{
            .name = name,
            .command = &.{ "node", "--experimental-wasm-custom-descriptors", "bench/os/wasm.mjs" },
            .bytes = total,
            .check = true,
        };
    }
    if (eql(u8, name, "host")) return .{
        .name = name,
        .command = &.{ "node", "bench/os/host.mjs" },
        .bytes = 0,
        .check = false,
    };
    inline for (.{ "native", "nano", "rust" }) |id| {
        if (eql(u8, name, id)) {
            const suffix = if (comptime eql(u8, id, "native")) "" else "-" ++ id;
            const path = "zig-out/bin/bench-os" ++ suffix;
            return .{
                .name = name,
                .command = &.{path},
                .bytes = try size(io, path),
                .check = !eql(u8, name, "nano"),
            };
        }
    }
    return error.UnknownStack;
}

fn run(io: Io, target: Stack, arg: Text) !Pair {
    var argv: [4]Text = undefined;
    const n = target.command.len;
    @memcpy(argv[0..n], target.command);
    argv[n] = arg;
    // Keep pipe growth off the shared allocator during a burst.
    var storage: [64 << 10]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    const child = try std.process.run(scratch.allocator(), io, .{
        .argv = argv[0 .. n + 1],
        .reserve_amount = 4096,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(8192),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(60) } },
    });
    if (child.term != .exited or child.term.exited != 0 or child.stderr.len != 0) {
        std.debug.print("{s} {s}: {any} {s}\n", .{ target.name, arg, child.term, child.stderr });
        return error.WorkerFailed;
    }
    if (eql(u8, arg, "check")) {
        if (!eql(u8, child.stdout, "ok\n")) return error.CheckFailed;
        return std.mem.zeroes(Pair);
    }
    var lines = std.mem.splitScalar(u8, child.stdout, '\n');
    var pair: Pair = undefined;
    for (&pair) |*sample| {
        var parts = std.mem.splitScalar(u8, lines.next() orelse return error.MissingPass, ',');
        for (sample, 0..) |*value, index| {
            value.* = try std.fmt.parseInt(u64, parts.next() orelse return error.MissingValue, 10);
            if (value.* == 0 and (index != 4 or !eql(u8, target.name, "host")))
                return error.EmptyMeasurement;
        }
        if (!eql(u8, parts.rest(), "42/42B")) return error.WrongAnswer;
        if (sample[2] > sample[0]) return error.InvalidTiming;
    }
    if (lines.rest().len != 0) return error.ExtraOutput;
    return pair;
}

// A hot, contiguous copy of the same byte count isolates data movement from decoding.
fn copyNs(io: Io, bytes: u64) !u64 {
    if (bytes == 0) return 0;
    if (bytes > 64 << 20) return error.OversizedControl;
    const gpa = std.heap.smp_allocator;
    const src = try gpa.alloc(u8, bytes);
    defer gpa.free(src);
    const dest = try gpa.alloc(u8, bytes);
    defer gpa.free(dest);
    @memset(src, 0xa5);
    @memset(dest, 0);
    std.mem.doNotOptimizeAway(dest.ptr);
    const repeats = std.math.clamp((16 << 20) / bytes, 8, 4096);
    const start = Io.Timestamp.now(io, .awake);
    for (0..repeats) |_| {
        @memcpy(dest, src);
        std.mem.doNotOptimizeAway(dest.ptr);
    }
    const elapsed: u64 = @intCast(Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds);
    if (!eql(u8, dest, src)) return error.CopyFailed;
    return elapsed / repeats;
}

const Worker = struct {
    result: ?Pair = null,

    fn start(self: *Worker, io: Io, target: Stack) Io.Cancelable!void {
        self.result = run(io, target, "1") catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("{s}: {t}\n", .{ target.name, err });
            return;
        };
    }
};

// The concurrent interval includes process launch, both passes and teardown.
fn burst(io: Io, target: Stack, count: u32) !u64 {
    std.debug.assert(count > 0);
    std.debug.assert(count <= 50);
    var workers: [50]Worker = @splat(.{});
    var group: Io.Group = .init;
    defer group.cancel(io);
    const start = Io.Timestamp.now(io, .awake);
    for (workers[0..count]) |*w| try group.concurrent(io, Worker.start, .{ w, io, target });
    try group.await(io);
    const end = Io.Timestamp.now(io, .awake);
    for (workers[0..count]) |w| if (w.result == null) return error.FailedBurst;
    return @intCast(end.nanoseconds - start.nanoseconds);
}

const Series = struct {
    pairs: [max_rounds]Pair = undefined,
    bursts: [max_rounds]u64 = undefined,
    copies: [max_rounds]u64 = undefined,

    fn report(self: *Series, out: *Io.Writer, name: Text, n: Text, rounds: u32) !void {
        var buf: [max_rounds]u64 = undefined;
        const values = buf[0..rounds];
        for (phases, 0..) |phase, p| {
            for (fields, 0..) |field, f| {
                for (values, 0..) |*v, i| v.* = self.pairs[i][p][f];
                std.mem.sort(u64, values, {}, std.sort.asc(u64));
                if (values[0] == 0) continue;
                for ([_]u32{ 50, 95 }) |q| {
                    const unit: Text = if (f < 3) "ns" else "B";
                    try out.print("{s}: os-{s}-{s}-{s}-p{d} {d}{s}\n", .{
                        name, n, phase, field, q, values[(rounds * q - 1) / 100], unit,
                    });
                }
            }
        }
        for ([_]Text{ "burst", "copy" }, [_][]u64{
            self.bursts[0..rounds], self.copies[0..rounds],
        }) |metric, times| {
            std.mem.sort(u64, times, {}, std.sort.asc(u64));
            if (times[0] == 0) continue;
            for ([_]u32{ 50, 95 }) |q| try out.print("{s}: os-{s}-{s}-p{d} {d}ns\n", .{
                name, n, metric, q, times[(rounds * q - 1) / 100],
            });
        }
    }
};

pub fn main(init: std.process.Init) !void {
    // Concurrent spawns must not serialize on the driver's safe allocator.
    var pool = Io.Threaded.init(std.heap.page_allocator, .{ .environ = init.minimal.environ });
    defer pool.deinit();
    const io = pool.io();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len > 8) return error.ExpectedRoundsCsvAndStacks;
    const rounds = try std.fmt.parseInt(u32, args[1], 10);
    if (rounds == 0 or rounds > max_rounds) return error.InvalidRounds;
    const stacks = try arena.alloc(Stack, args.len - 3);
    var metrics: Io.Writer.Allocating = .init(arena);
    const out = &metrics.writer;
    for (stacks, args[3..], 0..) |*s, name, i| {
        for (stacks[0..i]) |prev| if (eql(u8, prev.name, name)) return error.Duplicate;
        s.* = try stack(io, name);
        if (s.check) _ = try run(io, s.*, "check");
        if (s.bytes > 0) try out.print("{s}: os-size {d}B\n", .{ name, s.bytes });
    }
    const file = try Io.Dir.cwd().createFile(io, args[2], .{ .exclusive = true });
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var csv = file.writer(io, &buf);
    const raw = &csv.interface;
    try raw.writeAll("stack,sessions,round,phase,wall_ns,cpu_ns,resume_ns,peak_bytes," ++
        "snapshot_bytes,answer,burst_pair_ns,cold_copy_ns\n");
    const series = try arena.alloc(Series, stacks.len);
    for ([_]Text{ "1", "10", "50" }) |n| {
        const count = try std.fmt.parseInt(u32, n, 10);
        for (0..rounds) |i| {
            for (0..stacks.len) |offset| {
                const j = (i + offset) % stacks.len;
                const s = stacks[j];
                const pair = try run(io, s, n);
                const ns = try burst(io, s, count);
                const copy = try copyNs(io, pair[0][4]);
                series[j].pairs[i] = pair;
                series[j].bursts[i] = ns;
                series[j].copies[i] = copy;
                for (pair, phases) |v, phase| {
                    try raw.print("{s},{s},{d},{s},{d},{d},{d},{d},{d},42/42B,{d},{d}\n", .{
                        s.name, n, i + 1, phase, v[0], v[1], v[2], v[3], v[4], ns, copy,
                    });
                }
                try raw.flush();
            }
        }
        for (series, stacks) |*data, s| try data.report(out, s.name, n, rounds);
    }
    if (init.environ_map.get("UPHILL_METRICS")) |path| {
        const dest = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer dest.close(io);
        try dest.writePositionalAll(io, metrics.written(), try dest.length(io));
    } else try Io.File.stdout().writeStreamingAll(io, metrics.written());
}
