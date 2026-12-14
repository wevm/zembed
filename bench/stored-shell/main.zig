//! Compare cold and warm scoped shells over the serialized worker from tests/sdk/examples/mounts.zig.
const std = @import("std");
const sdk = @import("sdk");
const Trace = @import("Trace.zig");
const Recycle = @import("Recycle.zig");
const recycle = @import("config").recycle;
const advance = @import("config").advance;
const linux = std.os.linux;
const M = sdk.Mount;
const source = "printf AB >> /w/log; cat /w/log";
const limits: sdk.Os.Budget = .{ .fuel = 100000, .memory_bytes = 8388608 };
const grants: M.Grants = .{ .read = true, .write = true, .max_bytes = 128 };
const original: M.Binding = .{
    .tenant = "team",
    .provider = "local",
    .workspace = "project",
    .incarnation = "one",
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Count;
    const count = try std.fmt.parseInt(u32, args[1], 10);
    if (count != 1 and count != 10 and count != 50) return error.Count;
    const cold = std.mem.eql(u8, args[2], "cold");
    const audit = std.mem.eql(u8, args[2], "audit");
    if (!cold and !audit and !std.mem.eql(u8, args[2], "warm")) return error.Mode;
    var worker = Worker{};
    const cold_cpu = try now(.PROCESS_CPUTIME_ID);
    const cold_wall = try now(.MONOTONIC);
    var pool = Recycle{ .backing = init.gpa };
    defer if (recycle) pool.deinit();
    const allocator = if (recycle) pool.allocator() else init.gpa;
    var owner = try sdk.Os.createLite(allocator, init.io, .{
        .programs = &.{ sdk.fs(), sdk.sh() },
        .limits = limits,
        .mount = .{ .binding = original, .worker = worker.adapter(), .grants = grants },
    });
    defer owner.deinit();
    const os = try owner.scope(.{
        .programs = &.{ "sh", "fs", "printf", "cat" },
        .mount = grants,
        .limits = limits,
    });
    var ids: [50][3]u8 = undefined;
    for (ids[0..count], 0..) |*id, i| {
        id.* = .{ 'j', @intCast('0' + i / 10), @intCast('0' + i % 10) };
    }
    var expected: [100]u8 = undefined;
    for (&expected, 0..) |*byte, i| byte.* = "AB"[i % 2];
    const passes: u32 = if (cold) 1 else 4;
    for (0..passes) |pass| {
        // Each batch starts with a fresh logical file, journal and job store.
        worker.used = 0;
        worker.dispatches = 0;
        worker.file = .{};
        var memory: sdk.Os.MemoryStore = .{ .gpa = init.gpa, .io = init.io };
        defer if (advance) memory.deinit();
        var trace = Trace{ .inner = memory.store(), .audit = if (audit) init.io else null };
        if (advance) worker.trace = &trace;
        const hits = if (cold) 0 else pool.hits;
        const cpu = if (cold) cold_cpu else try now(.PROCESS_CPUTIME_ID);
        const start = if (cold) cold_wall else try now(.MONOTONIC);
        var calls: u32 = 0;
        for (ids[0..count], 0..) |*job, i| {
            const want = expected[0 .. (i + 1) * 2];
            trace.job = job;
            var result = if (advance)
                try stored(os, &trace)
            else
                try os.sh.exec(.{ .source = source });
            defer result.deinit();
            calls = if (advance) trace.loads else calls + 1;
            if (result.exit_code != 0 or result.stderr.len != 0) return error.Shell;
            if (!std.mem.eql(u8, result.stdout, want)) return error.Stdout;
            try worker.check(want);
        }
        const wall = try now(.MONOTONIC) - start;
        const spent = try now(.PROCESS_CPUTIME_ID) - cpu;
        if (recycle and pool.hits == hits) return error.NoReuse;
        if (pass + 1 == passes)
            try report(init.io, wall, spent, calls, worker.used, &trace, pool.hits - hits);
    }
}

fn stored(os: sdk.Os.View, trace: *Trace) !sdk.Os.Shell.Output {
    for (0..5) |i| {
        const previous = trace.writes;
        const result = try os.sh.advance(.{
            .job = trace.job,
            .source = source,
            .store = trace.store(),
        });
        if (trace.writes != previous + 1 or trace.loads != trace.writes) return error.Checkpoint;
        if (result) |out| {
            if (i != 4) return error.EarlyTerminal;
            return out;
        }
    }
    return error.NoTerminal;
}

fn now(clock: linux.clockid_t) !u64 {
    var t: linux.timespec = undefined;
    if (linux.clock_gettime(clock, &t) != 0) return error.Clock;
    std.debug.assert(t.nsec >= 0);
    std.debug.assert(t.nsec < std.time.ns_per_s);
    return @intCast(t.sec * std.time.ns_per_s + t.nsec);
}

fn report(
    io: std.Io,
    wall: u64,
    cpu: u64,
    calls: u32,
    records: u32,
    trace: *Trace,
    hits: u32,
) !void {
    var ru: linux.rusage = undefined;
    if (linux.getrusage(0, &ru) != 0) return error.NoUsage;
    var line: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "{d},{d},{d},{d},{d},{d},{x},{d}\n", .{
        wall, cpu, ru.maxrss * 1024, calls, records, trace.writes, trace.hash.final(), hits,
    });
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

const File = struct {
    data: [128]u8 = undefined,
    len: u32 = 0,
    revision: u32 = 1,

    fn deliver(self: *const File, out: []u8) M.Error!M.Reply {
        if (self.len > out.len) return error.Limit;
        @memcpy(out[0..self.len], self.data[0..self.len]);
        return .{ .bytes = out[0..self.len], .revision = self.revision };
    }
};

const Entry = struct {
    request: M.Request,
    id: [256]u8 = undefined,
    bytes: [128]u8 = undefined,
    result: File,
};

const Worker = struct {
    trace: ?*Trace = null,
    dispatches: u32 = 0,
    file: File = .{},
    epoch: u32 = 0,
    journal: [100]Entry = undefined,
    used: u32 = 0,
    rights: M.Grants = .{ .max_bytes = 128 },

    fn adapter(self: *Worker) M.Worker {
        return .{ .context = self, .binding = binding, .claim = claim, .execute = execute };
    }

    fn binding(_: *anyopaque) M.Binding {
        return original;
    }

    fn claim(ctx: *anyopaque, _: std.Io, expected: M.Binding, rights: M.Grants) M.Error!u32 {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        if (!expected.matches(binding(ctx))) return error.Denied;
        self.rights = try grants.narrow(rights);
        if (self.rights.rights() != grants.rights()) return error.Denied;
        if (rights.max_bytes != grants.max_bytes) return error.Denied;
        self.epoch += 1;
        return self.epoch;
    }

    fn execute(ctx: *anyopaque, _: std.Io, epoch: u32, r: M.Request, out: []u8) M.Error!M.Reply {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        if (!self.rights.read or (r.op != .read and !self.rights.write)) return error.Denied;
        if (!std.mem.eql(u8, r.path, "/w/log")) return error.NotFound;
        if (r.expected_revision != null) return error.Invalid;
        if (r.op != .append and r.op != .read) return error.Invalid;
        self.dispatches += 1;
        if (self.trace) |trace| {
            const intent = if (r.op == .append) @as(u32, 2) else 4;
            if (trace.writes % 5 != intent or trace.loads != trace.writes + 1) return error.Invalid;
            if (!std.mem.eql(u8, &trace.intent, r.id)) return error.Invalid;
        }
        const prior = for (self.journal[0..self.used]) |*entry| {
            if (std.mem.eql(u8, entry.request.id, r.id)) break entry;
        } else null;
        const exact = if (prior) |p| p.request.op == r.op and
            std.mem.eql(u8, p.request.bytes, r.bytes) and
            p.request.expected_revision == r.expected_revision else false;
        switch (M.recovery.decide(
            original.matches(binding(ctx)),
            epoch == self.epoch,
            exact,
            if (prior != null) .saved else .vacant,
            (r.expected_revision orelse self.file.revision) == self.file.revision,
            if (r.op == .append) .append else .replace,
            true,
        )) {
            .reject_binding => return error.Denied,
            .fenced => return error.Fenced,
            .retry, .conflict => return error.Conflict,
            .uncertain => return error.Uncertain,
            .replay => return prior.?.result.deliver(out),
            .commit => {},
        }
        if (self.used == self.journal.len) return error.Limit;
        var next = self.file;
        if (r.op == .replace) next.len = 0;
        if (next.len + r.bytes.len > @min(out.len, next.data.len)) return error.Limit;
        @memcpy(next.data[next.len..][0..r.bytes.len], r.bytes);
        next.len += @intCast(r.bytes.len);
        if (r.op != .read) next.revision += 1;
        const entry = &self.journal[self.used];
        if (r.id.len > entry.id.len) return error.Limit;
        entry.* = .{ .request = r, .result = next };
        @memcpy(entry.id[0..r.id.len], r.id);
        @memcpy(entry.bytes[0..r.bytes.len], r.bytes);
        entry.request.id = entry.id[0..r.id.len];
        entry.request.bytes = entry.bytes[0..r.bytes.len];
        entry.request.path = "/w/log";
        self.file = next;
        self.used += 1;
        return next.deliver(out);
    }

    fn check(self: *const Worker, want: []const u8) !void {
        if (self.dispatches != self.used) return error.DuplicateDispatch;
        if (self.used != want.len or self.file.revision != 1 + want.len / 2) return error.Journal;
        if (!std.mem.eql(u8, self.file.data[0..self.file.len], want)) return error.File;
        for (self.journal[self.used - 2 .. self.used], 0..) |*entry, i| {
            const op: @FieldType(M.Request, "op") = if (i == 0) .append else .read;
            if (entry.request.op != op) return error.Operation;
            if (!std.mem.eql(u8, entry.request.bytes, if (i == 0) "AB" else "")) return error.Bytes;
            if (entry.result.revision != self.file.revision) return error.Revision;
            if (!std.mem.eql(u8, entry.result.data[0..entry.result.len], want)) return error.Result;
        }
    }
};
