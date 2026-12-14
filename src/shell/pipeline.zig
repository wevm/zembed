//! SH-000 pipelines. Bind descriptors after the kernel connects the pipes. Each stage
//! retains its utility output until the kernel acknowledges every byte.
const std = @import("std");
const files = @import("files");
const kernel = @import("kernel");
const utils = @import("utils");
const assert = std.debug.assert;
const Bytes = []const u8;
const Error = files.Error || error{Missing};
const capacity = 64 * 1024;

pub const Stage = struct { name: Bytes, args: []const Bytes, redirects: []const Redirect };
pub const Redirect = struct {
    op: enum { read, write, append, err, err_append, merge },
    path: Bytes,
};
pub const Result = struct { stdout: Bytes, stderr: Bytes, status: u8 };

const Destination = union(enum) { stdout, stderr, file: Bytes };
pub const Process = struct {
    stage: Stage,
    publish: ?Redirect = null,
    next: u32 = 0,
    input: ?Bytes = null,
    used: u32 = 0,
    operand: u32 = 0,
    entries: [128]utils.Entry = undefined,
    count: u32 = 0,
    out: Destination = .stdout,
    err: Destination = .stderr,
    result: ?utils.Result = null,
    writing: bool = false,
    diagnostic: bool = false,
    stdout: []u8,
    stderr: []u8,

    pub fn redirect(self: *Process, r: Redirect, id: u32) kernel.Action {
        assert(self.result == null);
        assert(self.next <= self.stage.redirects.len);
        switch (r.op) {
            .merge => {
                self.err = self.out;
                return .yield;
            },
            .read => {},
            .write, .append => self.out = .{ .file = r.path },
            .err, .err_append => self.err = .{ .file = r.path },
        }
        // Open even a superseded target. Only the open truncates, never a later write.
        return .{ .file = .{
            .id = id,
            .path = r.path,
            .kind = switch (r.op) {
                .read => .read,
                .append, .err_append => .append,
                .write, .err => .write,
                .merge => unreachable,
            },
        } };
    }

    fn accept(self: *Process, ctx: *kernel.Context, reply: kernel.Reply) Error!void {
        const bytes = switch (reply) {
            .ok => |bytes| bytes,
            .missing => return error.NotFound,
            .denied => return error.Denied,
            .uncertain => return error.Unsupported,
        };
        if (self.result != null) return;
        if (self.operand == 0) {
            assert(self.next > 0);
            if (self.stage.redirects[self.next - 1].op != .read) return;
            self.used = 0;
        }
        assert(self.used <= capacity);
        if (bytes.len > capacity - self.used) return error.Limit;
        const data = ctx.state[self.used..][0..bytes.len];
        @memcpy(data, bytes);
        self.used += @intCast(bytes.len);
        if (self.operand == 0) {
            self.input = data;
        } else {
            self.entries[self.count] = .{
                .name = self.stage.args[self.operand - 1],
                .value = data,
            };
            self.count += 1;
        }
    }

    fn advance(self: *Process, host: *Host, ctx: *kernel.Context) Error!kernel.Action {
        assert(self.used <= capacity);
        assert(ctx.state.len >= capacity);
        if (ctx.reply) |reply| try self.accept(ctx, reply);
        if (self.next < self.stage.redirects.len) {
            self.next += 1;
            return self.redirect(self.stage.redirects[self.next - 1], host.id);
        }
        if (self.result == null) {
            const args = self.stage.args;
            if (std.mem.eql(u8, self.stage.name, ":")) return .{ .exit = 0 };
            if (std.mem.eql(u8, self.stage.name, "exit")) {
                if (args.len == 0) return .{ .exit = 0 };
                return .{ .exit = std.fmt.parseInt(u8, args[0], 10) catch 2 };
            }
            const cat = std.mem.eql(u8, self.stage.name, "cat");
            if (cat and args.len != 0 and self.operand == 0) {
                for (args) |path| {
                    if (std.mem.eql(u8, path, "-")) break;
                } else {
                    self.used = 0;
                    self.input = "";
                }
            }
            if (self.input == null) {
                if (ctx.input.len > capacity - self.used) return error.Limit;
                const end = self.used + @as(u32, @intCast(ctx.input.len));
                @memcpy(ctx.state[self.used..end], ctx.input);
                self.used = end;
                // At capacity one more read distinguishes exact fit from overflow.
                if (!ctx.eof) return .{ .read = 4096 };
                self.input = ctx.state[0..end];
            }
            // Pack cat operands beside stdin. A reply borrows kernel bytes for only one poll.
            while (cat and self.operand < args.len) {
                const path = args[self.operand];
                self.operand += 1;
                if (std.mem.eql(u8, path, "-")) continue;
                if (self.count == self.entries.len) return error.Limit;
                return .{ .file = .{ .id = host.id, .kind = .read, .path = path } };
            }
            self.result = try utils.runStream(self.stage.name, .{
                .args = args,
                .files = self.entries[0..self.count],
                .stdin = self.input.?,
                .stdout = self.stdout,
                .stderr = self.stderr,
                .scratch = host.scratch,
            });
        }
        return self.emit(ctx, host.id);
    }

    fn emit(self: *Process, ctx: *kernel.Context, id: u32) kernel.Action {
        const result = &self.result.?;
        if (self.publish) |r| {
            self.publish = null;
            const bytes = result.stdout;
            result.stdout = "";
            return .{ .file = .{
                .id = id,
                .kind = if (r.op == .append) .append else .write,
                .path = r.path,
                .data = bytes,
            } };
        }
        if (ctx.broken) return .{ .exit = 141 };
        if (self.writing) {
            const bytes = if (self.diagnostic) &result.stderr else &result.stdout;
            assert(ctx.count <= bytes.len);
            bytes.* = bytes.*[ctx.count..];
            self.writing = false;
        }
        if (result.stdout.len == 0) self.diagnostic = true;
        assert(!self.diagnostic or result.stdout.len == 0);
        const bytes = if (self.diagnostic) result.stderr else result.stdout;
        if (bytes.len == 0) return .{ .exit = result.status };
        const dest = if (self.diagnostic) self.err else self.out;
        if (dest == .file) {
            if (self.diagnostic) result.stderr = "" else result.stdout = "";
            return .{ .file = .{ .id = id, .kind = .append, .path = dest.file, .data = bytes } };
        }
        self.writing = true;
        return if (dest == .stdout) .{ .stdout = bytes } else .{ .stderr = bytes };
    }
};

pub const Host = struct {
    processes: []Process,
    pipeline: []kernel.Stage,
    scratch: []u8,
    pending: ?u32 = null,
    failure: ?Error = null,
    id: u32 = 1,
};

pub fn poll(ctx: *kernel.Context) kernel.Action {
    const host: *Host = @ptrCast(@alignCast(ctx.host.?));
    if (ctx.slot == 0) {
        if (ctx.initial) return .{ .pipeline = host.pipeline };
        return .{ .exit = ctx.code };
    }
    // Only the root spawns. The kernel reserves the next slots in pipeline order.
    assert(ctx.slot <= host.processes.len);
    const process = &host.processes[ctx.slot - 1];
    const action = process.advance(host, ctx) catch |err| {
        host.failure = err;
        return .fail;
    };
    if (action == .file) {
        assert(host.pending == null);
        // The kernel serves /tmp internally. Shell redirects must reach the volume instead.
        if (std.mem.startsWith(u8, action.file.path, "/tmp/")) {
            host.failure = error.Denied;
            return .fail;
        }
        host.pending = ctx.slot;
        host.id += 1;
    }
    return action;
}

pub fn apply(tree: *files.Volume, access: files.Access, file: kernel.File) Error!kernel.Reply {
    assert(file.id != 0);
    assert(file.data.len <= capacity);
    const request: files.Request = .{
        .op = switch (file.kind) {
            .read => .read,
            .write => .put,
            .append => .append,
        },
        .path = file.path,
        .a = file.data,
        .end = capacity + 1,
    };
    const reply = try tree.apply(access, request);
    if (reply.status == .conflict) {
        assert(file.kind == .write);
        _ = try tree.apply(access, .{ .op = .overwrite, .path = file.path, .a = file.data });
    }
    if (reply.data.len > capacity) return error.Limit;
    // Job.complete copies the bytes before the next volume operation.
    return .{ .ok = reply.data };
}

/// The caller's arena owns both streams and all temporary stage buffers.
pub fn run(
    gpa: std.mem.Allocator,
    stages: []const Stage,
    tree: ?*files.Volume,
    access: files.Access,
    fuel: *u64,
) Error!Result {
    assert(stages.len >= 2);
    if (stages.len >= 16 or fuel.* == 0) return error.Limit;
    // Reserve untouched tails together. Only the two result prefixes outlive this job.
    const size = (3 + stages.len * 2) * capacity;
    const ptr = gpa.rawAlloc(size, .@"8", @returnAddress()) orelse return error.Limit;
    const output = ptr[0..size];
    var retained: u32 = 0;
    defer if (retained == 0) gpa.rawFree(output, .@"8", @returnAddress()) else {
        _ = gpa.rawResize(output, .@"8", retained, @returnAddress());
    };
    const processes = try gpa.alloc(Process, stages.len);
    defer gpa.free(processes);
    const pipeline = try gpa.alloc(kernel.Stage, stages.len);
    defer gpa.free(pipeline);
    var host: Host = .{
        .processes = processes,
        .pipeline = pipeline,
        .scratch = output[2 * capacity .. 3 * capacity],
    };
    for (stages, processes, pipeline, 0..) |stage, *p, *child, i| {
        const buffers = output[(3 + 2 * i) * capacity ..][0 .. 2 * capacity];
        p.* = .{ .stage = stage, .stdout = buffers[0..capacity], .stderr = buffers[capacity..] };
        child.* = .{ .name = "sh" };
    }
    const programs = [_]kernel.Program{.{ .name = "sh", .run = poll }};
    const job = kernel.Job.init(gpa, &programs, .{
        .name = "sh",
        .host = &host,
    }, .{ .fuel = fuel.* }) catch |err| switch (err) {
        error.Invalid => unreachable,
        else => |failure| return failure,
    };
    defer job.deinit();
    errdefer fuel.* -= job.cancel().fuel;
    while (job.step()) {
        if (host.failure) |err| return err;
        const slot = host.pending orelse continue;
        host.pending = null;
        const file = job.pending(slot) orelse return error.Limit;
        const reply = try apply(tree orelse return error.Denied, access, file);
        if (!job.complete(slot, file.id, reply)) return error.Limit;
    }
    const result = job.wait();
    if (result.truncated or result.status != .exited) return error.Limit;
    assert(result.fuel <= fuel.*);
    fuel.* -= result.fuel;
    retained = @intCast(result.stdout.len + result.stderr.len);
    const stdout = output[0..result.stdout.len];
    const stderr = output[result.stdout.len..retained];
    @memcpy(stdout, result.stdout);
    @memcpy(stderr, result.stderr);
    return .{
        .status = result.code.?,
        .stdout = stdout,
        .stderr = stderr,
    };
}
