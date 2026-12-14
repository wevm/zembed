//! Python's volatile kernel adapter. Each process keeps its own machine and pending
//! file ID (PY-009). The job owns all borrowed requests and output until teardown.
const std = @import("std");
const kernel = @import("kernel");
const python = @import("root.zig");
const assert = std.debug.assert;

/// Keep one host at a stable address per job, including through cancellation.
pub const Host = struct {
    allocator: std.mem.Allocator,
    slots: [16]?*Process = @splat(null),

    pub fn program(self: *Host) kernel.Program {
        return .{ .name = "python", .context = self, .run = poll };
    }

    pub fn python3(self: *Host) kernel.Program {
        return .{ .name = "python3", .context = self, .run = poll };
    }

    /// Release suspended machines too, after the kernel drops their borrowed bytes.
    pub fn deinit(self: *Host) void {
        for (&self.slots) |*slot| {
            if (slot.*) |process| self.allocator.destroy(process);
            slot.* = null;
        }
    }
};

const Process = struct {
    machine: python.Machine,
    // Match the finite input bound of the standalone Python command.
    stdin: [256 << 10]u8,
    phase: union(enum) {
        reading: u32,
        running,
        waiting: u32,
        writing: python.Result,
    },

    fn read(self: *Process, ctx: *kernel.Context) kernel.Action {
        const len = self.phase.reading;
        assert(len <= self.stdin.len);
        if (ctx.input.len > self.stdin.len - len) return .fail;
        @memcpy(self.stdin[len..][0..ctx.input.len], ctx.input);
        const end = len + @as(u32, @intCast(ctx.input.len));
        assert(end <= self.stdin.len);
        if (!ctx.eof) {
            self.phase = .{ .reading = end };
            // At capacity, distinguish EOF from an extra byte without truncation.
            return .{ .read = @intCast(@max(1, self.stdin.len - end)) };
        }

        // Job.resolve admits at most 128 arguments besides the program name.
        var argv: [129][]const u8 = undefined;
        assert(ctx.args.len < argv.len);
        argv[0] = ctx.name;
        @memcpy(argv[1..][0..ctx.args.len], ctx.args);
        self.machine.init(.{
            .argv = argv[0 .. ctx.args.len + 1],
            .stdin = self.stdin[0..end],
            .fuel = ctx.allowance,
        }) catch return .fail;
        // Compilation and script requests consume fuel before the first run.
        assert(self.machine.fuel <= ctx.allowance);
        ctx.used = @max(1, ctx.allowance - self.machine.fuel);
        self.phase = .running;
        return .yield;
    }

    fn output(self: *Process, count: u32) kernel.Action {
        assert(self.phase == .writing);
        const result = &self.phase.writing;
        const stream = if (result.stdout.len != 0) &result.stdout else &result.stderr;
        if (count > stream.len) return .fail;
        stream.* = stream.*[count..];
        if (result.stdout.len != 0) return .{ .stdout = result.stdout };
        assert(result.stdout.len == 0);
        if (result.stderr.len != 0) return .{ .stderr = result.stderr };
        return .{ .exit = result.code };
    }
};

fn poll(ctx: *kernel.Context) kernel.Action {
    // Job.submit charges at least one unit even for a pure I/O poll.
    ctx.used = 1;
    const host: *Host = @ptrCast(@alignCast(ctx.host orelse return .fail));
    assert(ctx.slot < host.slots.len);
    const slot = &host.slots[ctx.slot];
    if (ctx.initial) {
        if (slot.* == null) slot.* = host.allocator.create(Process) catch return .fail;
        slot.*.?.phase = .{ .reading = 0 };
        return .{ .read = slot.*.?.stdin.len };
    }
    const process = slot.* orelse return .fail;
    if (ctx.broken) return .fail;
    switch (process.phase) {
        .reading => return process.read(ctx),
        .writing => return if (ctx.count == 0) .fail else process.output(ctx.count),
        .waiting, .running => {},
    }

    const machine = &process.machine;
    const before = machine.fuel;
    defer {
        assert(machine.fuel <= before);
        ctx.used = @max(1, before - machine.fuel);
    }
    if (process.phase == .waiting) {
        const reply = ctx.reply orelse return .fail;
        machine.@"resume"(process.phase.waiting, switch (reply) {
            .ok => |data| .{ .ok = data },
            .missing => .missing,
            .denied => .denied,
            .uncertain => .uncertain,
        }) catch return .fail;
        process.phase = .running;
    }
    const remaining = ctx.allowance -| (before - machine.fuel);
    if (remaining == 0) return .yield;
    const stop = machine.run(@min(10_000, remaining));
    // Let the kernel report exhaustion before publishing another effect or diagnostic.
    if (before - machine.fuel >= ctx.allowance) return .yield;
    switch (stop) {
        .paused => return .yield,
        .request => |request| {
            assert(request.id != 0);
            process.phase = .{ .waiting = request.id };
            return .{ .file = .{
                .id = request.id,
                .kind = switch (request.kind) {
                    .read => .read,
                    .write => .write,
                    .append => .append,
                },
                .path = request.path,
                .data = request.data,
            } };
        },
        .done => |result| {
            process.phase = .{ .writing = result };
            return process.output(0);
        },
    }
}
