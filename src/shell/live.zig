//! Runs an admitted command list to completion on the private volume. A single command runs
//! directly, and a pipeline runs as a kernel job whose stages share bounded pipes.
const std = @import("std");
const kernel = @import("kernel");
const grammar = @import("parse.zig");
const runtime = @import("execute.zig");
const pipe = @import("pipeline.zig");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Error = runtime.Error;
const Fixed = std.heap.FixedBufferAllocator;
const capacity = 65536;
// Only the children accumulate input. Slot zero starts the pipeline and returns its status.
const programs = [_]kernel.Program{
    .{ .name = "sh", .run = pipe.poll, .state_bytes = 0 },
    .{ .name = "stage", .run = pipe.poll, .state_bytes = capacity },
};
// The widest pipe between two stages, in bytes.
const pipe_bytes = 4096;

pub const Run = struct {
    fixed: Fixed,
    state: runtime.State,
    commands: []const grammar.Command,
    enabled: bool = true,
    end: u32 = 0,
    mark: u32 = 0,
    host: pipe.Host = undefined,

    /// The run borrows `options` and the parsed commands until it finishes.
    pub fn start(
        fixed: *Fixed,
        commands: []const grammar.Command,
        options: runtime.Options,
    ) Error!*Run {
        assert(commands.len <= max_len);
        const self = try fixed.allocator().create(Run);
        self.* = .{ .fixed = fixed.*, .state = undefined, .commands = commands };
        self.state = try runtime.init(self.fixed.allocator(), options);
        assert(self.state.fuel <= options.fuel);
        return self;
    }

    /// Runs every command the list reaches, or stops at `exit`.
    pub fn finishAll(self: *Run) Error!void {
        while (self.commands.len != 0) {
            self.end = 1;
            while (self.commands[self.end - 1].next == .pipe) self.end += 1;
            assert(self.end <= self.commands.len);
            const cmd = self.commands[0];
            if (self.enabled) {
                if (self.end == 1) {
                    try self.state.single(try self.state.stage(cmd, false));
                } else try self.pipeline(self.commands[0..self.end]);
            }
            if (self.state.stop) return;
            self.advance();
        }
    }

    fn pipeline(self: *Run, group: []const grammar.Command) Error!void {
        assert(group.len > 1);
        if (group.len >= 16) return error.Limit;
        assert(group.len < 16);
        self.mark = @intCast(self.fixed.end_index);
        const job = try self.launch(group);
        while (job.step()) {
            if (self.host.failure) |err| return err;
            const slot = self.host.pending orelse continue;
            const file = job.pending(slot) orelse return error.Limit;
            self.host.pending = null;
            const tree = self.state.options.tree orelse return error.Denied;
            const reply = try pipe.apply(tree, self.state.options.access, file);
            if (!job.complete(slot, file.id, reply)) return error.Limit;
        }
        const result = job.wait();
        if (result.truncated or result.status != .exited) return error.Limit;
        assert(result.fuel <= self.state.fuel);
        self.state.fuel -= result.fuel;
        try self.state.send(.stdout, result.stdout);
        try self.state.send(.stderr, result.stderr);
        // An `exit` stage ends its own subshell, never the list.
        self.state.status = result.code.?;
        job.deinit();
        self.fixed.end_index = self.mark;
    }

    fn launch(self: *Run, group: []const grammar.Command) Error!*kernel.Job {
        assert(group.len <= max_len);
        const state = &self.state;
        const gpa = state.gpa;
        self.host = .{
            .pipeline = try gpa.alloc(kernel.Stage, group.len),
            .processes = try gpa.alloc(pipe.Process, group.len),
            .scratch = try runtime.buffer(gpa),
        };
        for (self.host.processes, self.host.pipeline, group) |*p, *stage, cmd| {
            p.* = .{
                .stage = try state.stage(cmd, true),
                .stdout = try runtime.buffer(gpa),
                .stderr = try runtime.buffer(gpa),
            };
            stage.* = .{ .name = "stage" };
        }
        const job = kernel.Job.init(gpa, &programs, .{ .name = "sh", .host = &self.host }, .{
            .fuel = state.fuel,
            .pipe_bytes = pipe_bytes,
            .memory_bytes = state.options.memory,
        }) catch |err| switch (err) {
            error.Invalid => return error.Limit,
            else => |failure| return failure,
        };
        if (!job.step() or job.image.status != null) return error.Limit;
        return job;
    }

    fn advance(self: *Run) void {
        assert(self.end > 0);
        self.enabled = switch (self.commands[self.end - 1].next) {
            .and_if => self.state.status == 0,
            .or_if => self.state.status != 0,
            .seq, .end => true,
            .pipe => unreachable,
        };
        self.commands = self.commands[self.end..];
    }
};
