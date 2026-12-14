//! Linux cold processes and one cross-process PY-011 wait on the same append and read.
//! Adapt the log pattern from Nanocode 3bd6e6f9, bin/nanocode-sim/src/workspacecrash.rs.
const std = @import("std");
const vm = @import("vm");
const cp = vm.continuation;
const Io = std.Io;
const Text = []const u8;
const cwd = Io.Dir.cwd;
const script =
    \\with open('log', 'a') as f:
    \\    n = f.write('31')
    \\with open('log') as f:
    \\    print(n, f.read())
;
const seed = "11|";
const contents = seed ++ "31";
const expected = "2 11|31\n";

fn effect(io: Io, req: vm.Request, buf: []u8) !vm.Reply {
    if (!vm.eq(req.path, "log")) return error.WrongPath;
    if (req.kind == .read) return .{ .ok = try cwd().readFile(io, "log", buf) };
    if (req.kind != .append) return error.WrongOperation;
    const file = try cwd().openFile(io, "log", .{ .mode = .write_only });
    defer file.close(io);
    try file.writePositionalAll(io, req.data, try file.length(io));
    return .{ .ok = "" };
}

fn emit(io: Io, result: vm.Result) !void {
    if (result.code != 0 or result.stderr.len != 0) return error.GuestFailed;
    try Io.File.stdout().writeStreamingAll(io, result.stdout);
}

fn volatileRun(io: Io, source: Text) !void {
    // Match continuation.fresh without touching unused VM pages.
    const memory = std.heap.smp_allocator.rawAlloc(
        @sizeOf(vm.Machine),
        .of(vm.Machine),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    const m: *vm.Machine = @ptrCast(@alignCast(memory));
    defer std.heap.smp_allocator.destroy(m);
    try m.init(.{ .argv = &.{ "python3", "-c", source }, .fuel = 512 });
    var buf: [4096]u8 = undefined;
    for (0..4) |_| switch (m.run(512)) {
        .paused => return error.Paused,
        .done => |result| return emit(io, result),
        .request => |req| try m.@"resume"(req.id, try effect(io, req, &buf)),
    };
    return error.TooManyWaits;
}

fn durable(io: Io, source: ?Text, token: Text) !void {
    var policy: cp.Policy = .{ .binding = undefined, .read = true, .write = true, .fuel = 512 };
    if (token.len != policy.binding.len * 2) return error.WrongBinding;
    _ = try std.fmt.hexToBytes(&policy.binding, token);
    var body: [cp.capacity]u8 = undefined;
    var buf: [4096]u8 = undefined;
    var len: u32 = if (source) |s|
        cp.startFiles(&body, s, policy) orelse return error.NotAdmitted
    else
        @intCast((try cwd().readFile(io, "checkpoint", &body)).len);
    for (0..512) |i| {
        const request = cp.pending(body[0..len]);
        var receipt: ?cp.Receipt = null;
        if (source == null and (i == 0) != (request != null)) return error.WrongWait;
        if (request) |req| {
            if (source == null) {
                if (req.id != 3 or req.kind != .read or !vm.eq(req.path, "log"))
                    return error.WrongRead;
                receipt = .{ .binding = policy.binding, .request = req, .reply = .{
                    .ok = try cwd().readFile(io, "reply", &buf),
                } };
            } else {
                const reply = try effect(io, req, &buf);
                if (req.kind == .read) {
                    // The next process receives only the checkpoint and the one read result.
                    try cwd().writeFile(io, .{ .sub_path = "reply", .data = reply.ok });
                    return cwd().writeFile(io, .{ .sub_path = "checkpoint", .data = body[0..len] });
                }
                receipt = .{ .binding = policy.binding, .request = req, .reply = reply };
            }
        }
        const step = cp.advanceFiles(&body, len, policy, receipt) orelse return error.BadStep;
        len = step.len;
        if (step.exited) {
            if (source != null) return error.NoRead;
            return emit(io, cp.result(body[0..len]) orelse return error.BadExit);
        }
    }
    return error.OutOfFuel;
}

const Context = struct {
    io: Io,
    dir: Io.Dir,
    out: *Io.Writer,
    round: u32,

    fn trial(self: Context, label: Text, argv: []const Text) !void {
        const io = self.io;
        const park = vm.eq(label, "park");
        const restore = vm.eq(label, "resume");
        if (!restore) try self.dir.writeFile(io, .{ .sub_path = "log", .data = seed });
        const start = Io.Timestamp.now(io, .awake);
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .dir = self.dir },
            .stdout = .pipe,
            .stderr = .inherit,
            .request_resource_usage_statistics = true,
        });
        defer child.kill(io);
        var buf: [128]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &.{});
        const n = try reader.interface.readSliceShort(&buf);
        if (n == buf.len) return error.OutputLimit;
        const term = try child.wait(io);
        const ns = Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (term != .exited or term.exited != 0) return error.ProcessFailed;
        if (!vm.eq(buf[0..n], if (park) "" else expected)) return error.WrongOutput;
        if (!restore and !vm.eq(try self.dir.readFile(io, "log", &buf), contents))
            return error.WrongFile;
        const usage = child.resource_usage_statistics;
        const ru = usage.rusage orelse return error.MissingUsage;
        const us = (ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec;
        const rss = usage.getMaxRss() orelse return error.MissingUsage;
        const checkpoint = if (park) (try self.dir.statFile(io, "checkpoint", .{})).size else 0;
        const reply = if (park) (try self.dir.statFile(io, "reply", .{})).size else 0;
        try self.out.print("{d},{s},{d},{d},{d},{d},{d}\n", .{
            self.round, label, us, ns, rss, checkpoint, reply,
        });
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 3 and vm.eq(args[1], "-c")) return volatileRun(io, args[2]);
    if (args.len == 4 and vm.eq(args[1], "park")) return durable(io, args[2], args[3]);
    if (args.len == 3 and vm.eq(args[1], "resume")) return durable(io, null, args[2]);
    if (args.len != 3 and args.len != 5) return error.ExpectedCPythonRustPythonOptionalLoaderAndLib;
    var random: [32]u8 = undefined;
    io.random(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    try cwd().createDir(io, &name, .default_dir);
    defer cwd().deleteTree(io, &name) catch {};
    const dir = try cwd().openDir(io, &name, .{});
    defer dir.close(io);
    var buf: [4096]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &buf);
    const out = &writer.interface;
    try out.writeAll("round,phase,cpu_us,wall_ns,peak_rss_B,checkpoint_B,reply_B\n");
    const rust: []const Text = if (args.len == 5)
        &.{ args[3], "--library-path", args[4], args[2], "-c", script }
    else
        &.{ args[2], "-c", script };
    for (0..7) |round| {
        const ctx: Context = .{ .io = io, .dir = dir, .out = out, .round = @intCast(round) };
        for (0..4) |i| switch ((round + i) % 4) {
            0 => try ctx.trial("cpython", &.{ args[1], "-c", script }),
            1 => try ctx.trial("rustpython", rust),
            2 => try ctx.trial("zembed", &.{ args[0], "-c", script }),
            3 => {
                io.random(&random);
                const token = std.fmt.bytesToHex(random, .lower);
                try ctx.trial("park", &.{ args[0], "park", script, &token });
                // A replay or a second read cannot produce the expected output without the log.
                try dir.deleteFile(io, "log");
                try ctx.trial("resume", &.{ args[0], "resume", &token });
                try dir.deleteFile(io, "checkpoint");
                try dir.deleteFile(io, "reply");
            },
            else => unreachable,
        };
    }
    try out.flush();
}
