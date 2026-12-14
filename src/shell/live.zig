//! SH-009. Keep the list cursor across a mount wait or an embedded Python command.
//! Only mounts need a worker claim. Neither kind of wait permits a source restart.
const std = @import("std");
const kernel = @import("kernel");
const grammar = @import("parse.zig");
const runtime = @import("execute.zig");
const pipe = @import("pipeline.zig");
const portable = @import("portable.zig");
const assert = std.debug.assert;
const Bytes = []const u8;
const Error = runtime.Error;
const Fixed = std.heap.FixedBufferAllocator;

pub fn mounted(path: Bytes) bool {
    return std.mem.eql(u8, path, "/w") or std.mem.startsWith(u8, path, "/w/");
}

pub const Request = struct {
    op: enum { read, append, replace, python, remove, list },
    path: Bytes = "",
    bytes: Bytes = "",
    argv: []const Bytes = &.{},
    fuel: u64 = 0,
};

pub const Run = struct {
    fixed: Fixed,
    state: runtime.State,
    commands: []const grammar.Command,
    enabled: bool = true,
    end: u32 = 0,
    mark: u32 = 0,
    host: pipe.Host = undefined,
    job: ?*kernel.Job = null,
    request: Request = undefined,

    // The next file operation overwrites the input frame. A suspended list owns
    // both its parsed words and its grants until the last command returns.
    pub fn start(fixed: *Fixed, commands: []const grammar.Command, options: runtime.Options) Error!*Run {
        const self = try fixed.allocator().create(Run);
        self.* = .{ .fixed = fixed.*, .state = undefined, .commands = commands };
        const gpa = self.fixed.allocator();
        if (options.rights == 0 and options.python != .granted) {
            self.state = try runtime.init(gpa, options);
            return self;
        }
        var owned = options;
        inline for (.{ "cwd", "read", "write" }) |field|
            @field(owned.access, field) = try gpa.dupe(u8, @field(options.access, field));
        if (options.programs) |names| {
            const list = try gpa.alloc(Bytes, names.len);
            for (list, names) |*dest, name| dest.* = try gpa.dupe(u8, name);
            owned.programs = list;
        }
        self.state = try runtime.init(gpa, owned);
        return self;
    }

    pub fn complete(self: *Run, bytes: Bytes) Error!void {
        if (self.request.op == .list or self.request.op == .remove) {
            assert(self.job == null);
            if (bytes.len > 65536 or (self.request.op == .remove and bytes.len != 0)) return error.Limit;
            try self.state.send(.stdout, bytes);
            self.state.status = 0;
            self.finish();
            return;
        }
        const job = self.job.?;
        const slot = self.host.pending.?;
        const file = job.pending(slot).?;
        assert(mounted(file.path));
        assert(self.host.id == file.id + 1);
        if (bytes.len > 65536 or (file.kind != .read and bytes.len != 0)) return error.Limit;
        self.host.pending = null;
        if (!job.complete(slot, file.id, .{ .ok = bytes })) return error.Limit;
    }

    fn launch(self: *Run, group: []const grammar.Command) Error!void {
        assert(self.job == null);
        assert(group.len > 0);
        if (group.len >= 16) return error.Limit;
        self.mark = @intCast(self.fixed.end_index);
        self.job = portable.launch(&self.state, &self.host, group, 4096) catch |err| switch (err) {
            error.InvalidHead, error.Uncertain, error.Syntax => return error.Limit,
            else => |failure| return failure,
        };
        // Publish one result, not an empty open followed by another mutation. Keep
        // explicit opens when another redirect or file operand can observe the open.
        for (self.host.processes) |*p| {
            const stage = p.stage;
            if (stage.redirects.len != 1) continue;
            const r = stage.redirects[0];
            if (!mounted(r.path) or (r.op != .write and r.op != .append)) continue;
            if (runtime.contains(&.{ ":", "exit" }, stage.name)) continue;
            if (std.mem.eql(u8, stage.name, "cat") and stage.args.len != 0) continue;
            p.publish = r;
            p.next = 1;
        }
    }

    fn poll(self: *Run) Error!bool {
        const job = self.job.?;
        while (job.step()) {
            if (self.host.failure) |err| return err;
            const slot = self.host.pending orelse continue;
            const file = job.pending(slot) orelse return error.Limit;
            if (mounted(file.path)) {
                if (self.state.options.rights == 0) return error.Denied;
                self.request = .{
                    .op = switch (file.kind) {
                        .read => .read,
                        .append => .append,
                        .write => .replace,
                        .rename, .rm, .list => return error.Denied,
                    },
                    .path = file.path,
                    .bytes = file.data,
                };
                return true;
            }
            self.host.pending = null;
            const tree = self.state.options.tree orelse return error.Denied;
            const reply = try pipe.apply(tree, self.state.options.access, file);
            if (!job.complete(slot, file.id, reply)) return error.Limit;
        }
        const result = job.wait();
        if (result.truncated or result.status != .exited) return error.Limit;
        assert(result.fuel <= self.state.fuel);
        self.state.fuel -= result.fuel;
        if (self.state.options.rights == 0) {
            try self.state.send(.stdout, result.stdout);
            try self.state.send(.stderr, result.stderr);
        } else {
            self.state.out.writeAll(result.stdout) catch return error.Limit;
            self.state.err.writeAll(result.stderr) catch return error.Limit;
        }
        const words = self.commands[0].words;
        self.state.stop = self.end == 1 and words.len != 0 and std.mem.eql(u8, words[0].text, "exit");
        if (!self.state.stop or words.len > 1) self.state.status = result.code.?;
        job.deinit();
        self.job = null;
        self.fixed.end_index = self.mark;
        return false;
    }

    pub fn next(self: *Run) Error!bool {
        while (self.commands.len != 0) {
            if (self.job == null) {
                self.end = 1;
                while (self.commands[self.end - 1].next == .pipe) self.end += 1;
                var cmd = self.commands[0];
                if (self.enabled) {
                    if (cmd.words.len != 0 and runtime.python(cmd.words[0].text)) {
                        if (self.state.options.python != .granted) return error.Denied;
                        assert(self.end == 1);
                        assert(cmd.redirects.len == 0);
                        // The command API returns no unused fuel. Reserve half for the list.
                        const fuel = @min(self.state.fuel / 2, 10_000_000);
                        if (fuel == 0) return error.Limit;
                        try self.state.charge(fuel + 1);
                        const argv = try self.state.gpa.alloc(Bytes, cmd.words.len);
                        for (argv, cmd.words) |*arg, word| arg.* = word.text;
                        self.request = .{ .op = .python, .argv = argv, .fuel = fuel };
                        return true;
                    } else if (self.end == 1 and self.state.options.rights == 0) {
                        try self.state.single(try self.state.stage(cmd, false));
                    } else if (cmd.words.len != 0 and runtime.assignment(cmd.words[0]) != null) {
                        // Keep variables below the job mark, even for a redirected assignment.
                        assert(self.end == 1);
                        try self.state.assign(cmd.words);
                        cmd.words = &.{};
                        if (cmd.redirects.len == 0) {
                            try self.state.single(try self.state.stage(cmd, false));
                        } else try self.launch(&.{cmd});
                    } else if (cmd.words.len != 0 and runtime.workspace(cmd.words[0].text)) {
                        const path = cmd.words[cmd.words.len - 1].text;
                        if (mounted(path)) {
                            assert(self.end == 1);
                            assert(cmd.redirects.len == 0);
                            try self.state.charge(1);
                            const name = cmd.words[0].text;
                            const op: @FieldType(Request, "op") = if (std.mem.eql(u8, name, "ls"))
                                .list
                            else if (std.mem.eql(u8, name, "rm")) .remove else return error.Unsupported;
                            self.request = .{ .op = op, .path = path };
                            return true;
                        }
                        try self.state.single(try self.state.stage(cmd, false));
                    } else try self.launch(self.commands[0..self.end]);
                }
            }
            if (self.job != null and try self.poll()) return true;
            if (self.state.stop) break;
            self.finish();
        }
        return false;
    }

    pub fn finish(self: *Run) void {
        self.enabled = switch (self.commands[self.end - 1].next) {
            .and_if => self.state.status == 0,
            .or_if => self.state.status != 0,
            .seq, .end => true,
            .pipe => unreachable,
        };
        self.commands = self.commands[self.end..];
    }
};
