//! Cooperative jobs. One driver owns each job. Only the driver touches host resources.
//! Image holds continuation bytes and indices. A driver must bind the same ordered registry.
const std = @import("std");
const assert = std.debug.assert;
const Pipe = @import("pipe.zig").Pipe;
pub const Timer = @import("timer.zig").Driver;
const none = 16;
const size = 65536;
const Bytes = []const u8;
pub const Error = error{ Denied, Invalid, Limit, OutOfMemory, Missing };
pub const Program = struct {
    name: Bytes,
    run: *const fn (*Context) Action,
    /// Check the entire pipeline before any stage can submit a write.
    admit: ?*const fn (Bytes, []const Bytes) bool = null,
    authorize: ?*const fn (Stage, []const Program, ?*const Timer, bool) Error!void = null,
    context: ?*anyopaque = null,
    /// Certifies a canonical, pointer-free continuation without external state.
    portable: bool = false,
};
pub const Stage = struct { name: Bytes, args: []const Bytes = &.{} };
pub const Request = struct {
    name: Bytes,
    args: []const Bytes = &.{},
    stdin: Bytes = "",
    host: ?*anyopaque = null,
    /// Borrow the host's explicit timer driver until deinit. Portable jobs reject it.
    clock: ?*Timer = null,
};
pub const Limits = struct {
    fuel: u64 = 1_000_000,
    memory_bytes: u32 = 64 << 20,
    pipe_bytes: u32 = 4096,
    output_bytes: u32 = size,
    io_bytes: u64 = 64 << 20,
    read: bool = true,
    write: bool = true,
    scratch_read: bool = true,
    scratch_write: bool = true,
    portable: bool = false,
};
pub const File = struct {
    id: u32,
    // The SDK bridges use this order. A rename carries its destination in data.
    kind: enum { read, write, append, rename, rm, list },
    path: Bytes,
    data: Bytes = "",
};
pub const Reply = union(enum) { ok: Bytes, missing, denied, uncertain };
pub const Context = struct {
    slot: u32,
    host: ?*anyopaque,
    clock: ?*Timer = null,
    /// Scratch for one child action. The driver copies its arguments during submit.
    child: *Stage,
    child_args: *[128]Bytes,
    name: Bytes,
    args: []const Bytes,
    state: []align(8) u8,
    initial: bool,
    input: Bytes,
    count: u32,
    code: u8,
    eof: bool,
    broken: bool,
    allowance: u64,
    used: u64 = 1,
    reply: ?Reply,
};
pub const Action = union(enum) {
    yield,
    fail,
    exit: u8,
    read: u32,
    stdout: Bytes,
    stderr: Bytes,
    pipeline: []const Stage,
    file: File,
};
pub const Status = enum { exited, failed, limited, cancelled, uncertain };
pub const Result = struct {
    status: Status,
    code: ?u8,
    stdout: Bytes,
    stderr: Bytes,
    truncated: bool,
    fuel: u64,
};

const Buffer = struct {
    bytes: [size]u8 = undefined,
    len: u32 = 0,

    fn view(self: *const Buffer) Bytes {
        assert(self.len <= size);
        return self.bytes[0..self.len];
    }

    fn set(self: *Buffer, bytes: Bytes) void {
        assert(bytes.len <= size);
        self.len = @intCast(bytes.len);
        @memmove(self.bytes[0..self.len], bytes);
    }
};
const Process = struct {
    phase: enum { free, ready, reading, writing, children, done, file } = .free,
    program: u32 = 0,
    generation: u32 = 0,
    parent: u32 = none,
    reader: u32 = none,
    writer: u32 = none,
    last: bool = false,
    initial: bool = true,
    argc: u32 = 0,
    ends: [128]u32 = undefined,
    argv: [16384]u8 = undefined,
    state: [size]u8 align(8) = undefined,
    input: Buffer = .{},
    pending_bytes: Buffer = .{},
    count: u32 = 0,
    code: u8 = 0,
    broken: bool = false,
    eof: bool = false,
    path: [4096]u8 = undefined,
    path_len: u32 = 0,
    kind: @FieldType(File, "kind") = .read,
    id: ?u32 = null,
    response: ?std.meta.Tag(Reply) = null,

    fn open(p: *Process, program: u32, args: []const Bytes) void {
        assert(p.phase == .free);
        assert(args.len <= p.ends.len);
        p.generation +%= 1;
        p.phase = .ready;
        p.program = program;
        p.parent = none;
        p.reader = none;
        p.writer = none;
        p.last = false;
        p.initial = true;
        p.argc = 0;
        p.input.len = 0;
        p.pending_bytes.len = 0;
        p.count = 0;
        p.code = 0;
        p.broken = false;
        p.eof = false;
        p.path_len = 0;
        p.kind = .read;
        p.id = null;
        p.response = null;
        @memset(&p.state, 0);
        var end: u32 = 0;
        for (args) |arg| {
            @memcpy(p.argv[end..][0..arg.len], arg);
            end += @intCast(arg.len);
            p.ends[p.argc] = end;
            p.argc += 1;
        }
    }
};

pub const Image = struct {
    limits: Limits,
    fuel: u64 = 0,
    transferred: u64 = 0,
    cursor: u32 = 0,
    status: ?Status = null,
    truncated: bool = false,
    stdin: Buffer = .{},
    offset: u32 = 0,
    stdout: Buffer = .{},
    stderr: Buffer = .{},
    processes: [none]Process = undefined,
    pipes: [none]Pipe = undefined,
    scratch: [8]struct { name: [255]u8, len: u32, data: Buffer } = undefined,
    files: u32 = 0,
};

pub const Job = struct {
    allocator: std.mem.Allocator,
    programs: []const Program,
    host: ?*anyopaque,
    clock: ?*Timer = null,
    sleeping: [none]u64 = @splat(0),
    image: Image,
    args: [128]Bytes = undefined,
    child: Stage = undefined,
    child_args: [128]Bytes = undefined,
    active: ?u32 = null,

    /// Borrows the immutable registry and host until deinit. Copies argv and stdin.
    pub fn init(
        gpa: std.mem.Allocator,
        programs: []const Program,
        request: Request,
        limits: Limits,
    ) Error!*Job {
        // Reserve the same space on native and Wasm, including the private exchange buffer.
        comptime assert(@sizeOf(Job) <= 4608 << 10);
        if (limits.memory_bytes < 5 << 20 or request.stdin.len > size) return error.Limit;
        if (limits.pipe_bytes == 0 or limits.pipe_bytes > 4096) return error.Invalid;
        if (limits.output_bytes > size or programs.len > 1024) return error.Limit;
        if (limits.portable and (request.host != null or request.clock != null)) return error.Denied;
        for (programs, 0..) |program, i| {
            if (program.name.len == 0) return error.Invalid;
            for (programs[0..i]) |other| {
                if (std.mem.eql(u8, program.name, other.name)) return error.Invalid;
            }
        }
        // Allocator.create poisons every page in safe builds, including all inactive slots.
        const storage = gpa.rawAlloc(@sizeOf(Job), .of(Job), @returnAddress()) orelse
            return error.OutOfMemory;
        const job: *Job = @ptrCast(@alignCast(storage));
        job.allocator = gpa;
        errdefer job.deinit();
        job.programs = programs;
        job.host = request.host;
        job.clock = request.clock;
        job.sleeping = @splat(0);
        job.active = null;
        const image = &job.image;
        // Avoid touching inactive slots and unoccupied buffer tails on admission.
        image.limits = limits;
        image.fuel = 0;
        image.transferred = 0;
        image.cursor = 0;
        image.status = null;
        image.truncated = false;
        image.offset = 0;
        image.stdout.len = 0;
        image.stderr.len = 0;
        image.files = 0;
        image.stdin.set(request.stdin);
        for (&image.processes) |*p| {
            p.phase = .free;
            p.generation = 0;
        }
        const index = try job.resolve(.{ .name = request.name, .args = request.args }, true);
        image.processes[0].open(index, request.args);
        return job;
    }

    pub fn deinit(self: *Job) void {
        self.allocator.rawFree(std.mem.asBytes(self), .of(Job), @returnAddress());
    }

    fn resolve(self: *Job, stage: Stage, root: bool) Error!u32 {
        if (stage.args.len > 128) return error.Limit;
        var left: u32 = 16384;
        for (stage.args) |arg| {
            if (arg.len > left) return error.Limit;
            left -= @intCast(arg.len);
        }
        for (self.programs, 0..) |program, i| {
            if (!std.mem.eql(u8, program.name, stage.name)) continue;
            if (self.image.limits.portable and (!program.portable or program.context != null))
                return error.Denied;
            if (program.admit) |admit| {
                if (!admit(stage.name, stage.args)) return error.Invalid;
            }
            if (program.authorize) |check| try check(stage, self.programs, self.clock, root);
            return @intCast(i);
        }
        return error.Missing;
    }

    fn spawn(self: *Job, parent: u32, stages: []const Stage) Error!void {
        if (stages.len == 0) return error.Invalid;
        if (stages.len >= none) return error.Limit;
        const image = &self.image;
        var slots: [none]u32 = undefined;
        var indices: [none]u32 = undefined;
        var n: u32 = 0;
        // Reserve the whole batch before a child can produce an effect.
        for (&image.processes, 0..) |*p, i| {
            if (p.phase != .free) continue;
            slots[n] = @intCast(i);
            indices[n] = try self.resolve(stages[n], false);
            n += 1;
            if (n == stages.len) break;
        } else return error.Limit;
        const owner = &image.processes[parent];
        owner.phase = .children;
        for (stages, 0..) |stage, i| {
            const slot = slots[i];
            const p = &image.processes[slot];
            p.open(indices[i], stage.args);
            p.parent = parent;
            p.last = i + 1 == n;
            p.reader = if (i == 0) owner.reader else slots[i - 1];
            p.writer = if (p.last) owner.writer else slot;
            if (!p.last) image.pipes[slot] = .{ .capacity = image.limits.pipe_bytes };
        }
    }

    fn finish(self: *Job, p: *Process, code: u8) void {
        const im = &self.image;
        p.phase = .done;
        p.code = code;
        if (p.parent == none) return self.stop(.exited);
        const parent = &im.processes[p.parent];
        assert(parent.phase == .children);
        if (p.reader != parent.reader) im.pipes[p.reader].closeReader();
        if (p.writer != parent.writer) im.pipes[p.writer].closeWriter();
        if (p.last) parent.code = code;
        for (&im.processes) |*child| {
            if (child.phase != .free and child.parent == p.parent and child.phase != .done) return;
        }
        for (&im.processes) |*child| {
            if (child.phase == .done and child.parent == p.parent) child.phase = .free;
        }
        parent.phase = .ready;
    }

    pub fn stop(self: *Job, status: Status) void {
        if (self.image.status != null) return;
        self.image.status = status;
        for (&self.image.processes) |*p| {
            if (p.phase == .file and p.kind != .read and p.kind != .list)
                self.image.status = .uncertain;
            if (p.phase != .free) p.phase = .done;
        }
        self.active = null;
    }

    pub fn charge(self: *Job, n: u32) bool {
        const im = &self.image;
        assert(im.transferred <= im.limits.io_bytes);
        if (n > im.limits.io_bytes - im.transferred) {
            self.stop(.limited);
            return false;
        }
        im.transferred += n;
        return true;
    }

    fn read(self: *Job, p: *Process) bool {
        const im = &self.image;
        const dst = p.input.bytes[0..p.count];
        if (p.reader == none) {
            const src = im.stdin.view()[im.offset..];
            const n: u32 = @intCast(@min(src.len, dst.len));
            if (!self.charge(n)) return true;
            p.input.set(src[0..n]);
            im.offset += n;
        } else {
            const pipe = &im.pipes[p.reader];
            if (!self.charge(@min(p.count, pipe.len))) return true;
            p.input.len = pipe.read(dst) catch return false;
        }
        p.eof = p.input.len == 0 and p.count != 0;
        p.count = p.input.len;
        p.phase = .ready;
        return true;
    }

    fn write(self: *Job, p: *Process, bytes: Bytes) bool {
        const pipe = &self.image.pipes[p.writer];
        const n: u32 = @intCast(@min(bytes.len, pipe.capacity - pipe.len));
        if (!pipe.reader_closed and !self.charge(n)) return true;
        p.count = pipe.write(bytes) catch |err| switch (err) {
            error.WouldBlock => return false,
            error.BrokenPipe => broken: {
                p.broken = true;
                break :broken 0;
            },
        };
        p.phase = .ready;
        return true;
    }

    fn capture(self: *Job, p: *Process, dest: *Buffer, bytes: Bytes) void {
        const im = &self.image;
        if (bytes.len > std.math.maxInt(u32)) return self.stop(.limited);
        if (!self.charge(@intCast(bytes.len))) return;
        const n: u32 = @intCast(@min(im.limits.output_bytes - dest.len, bytes.len));
        @memcpy(dest.bytes[dest.len..][0..n], bytes[0..n]);
        dest.len += n;
        im.truncated = im.truncated or n != bytes.len;
        p.count = @intCast(bytes.len);
    }

    /// Pair each poll with one submit. On idle, wait for the earliest timer before polling again.
    pub fn next(self: *Job) ?Context {
        const im = &self.image;
        assert(self.active == null);
        var earliest: ?u64 = null;
        if (self.clock) |clock| clock.wake_ns = null;
        for (0..none) |_| {
            if (im.status != null) return null;
            const slot = im.cursor;
            im.cursor = (slot + 1) % none;
            const p = &im.processes[slot];
            if (self.clock) |clock| {
                const end = self.sleeping[slot];
                if (end > clock.now_ns) {
                    earliest = @min(earliest orelse end, end);
                    continue;
                }
            }
            switch (p.phase) {
                .reading => if (!self.read(p)) continue,
                .writing => if (!self.write(p, p.pending_bytes.view())) continue,
                .ready => {},
                else => continue,
            }
            if (im.status != null) return null;
            if (im.fuel == im.limits.fuel) {
                self.stop(.limited);
                return null;
            }
            self.active = slot;
            const program = self.programs[p.program];
            var start: u32 = 0;
            for (p.ends[0..p.argc], 0..) |end, i| {
                self.args[i] = p.argv[start..end];
                start = end;
            }
            return .{
                .slot = slot,
                .host = self.host orelse program.context,
                .clock = self.clock,
                .child = &self.child,
                .child_args = &self.child_args,
                .name = program.name,
                .args = self.args[0..p.argc],
                .state = &p.state,
                .initial = p.initial,
                .input = p.input.view(),
                .eof = p.eof,
                .count = p.count,
                .code = p.code,
                .broken = p.broken,
                .allowance = im.limits.fuel - im.fuel,
                .reply = if (p.response) |tag| switch (tag) {
                    .ok => .{ .ok = p.pending_bytes.view() },
                    .denied => .denied,
                    .missing => .missing,
                    .uncertain => .uncertain,
                } else null,
            };
        }
        // A wake needs another poll. Never wait if the job cannot pay for it.
        if (earliest != null and im.fuel == im.limits.fuel) {
            self.stop(.limited);
            return null;
        }
        if (self.clock) |clock| clock.wake_ns = earliest;
        return null;
    }

    pub fn submit(self: *Job, action: Action, used: u64) void {
        const slot = self.active orelse return;
        self.active = null;
        const im = &self.image;
        const p = &im.processes[slot];
        assert(p.phase == .ready);
        if (used == 0 or used > im.limits.fuel - im.fuel) return self.stop(.limited);
        im.fuel += used;
        p.initial = false;
        p.response = null;
        p.broken = false;
        switch (action) {
            .yield => if (self.clock) |clock| {
                self.sleeping[slot] = clock.wake_ns orelse 0;
            },
            .fail => self.stop(.failed),
            .exit => |code| self.finish(p, code),
            .read => |n| {
                p.phase = .reading;
                p.count = @min(n, size);
                _ = self.read(p);
            },
            .stdout => |bytes| {
                if (p.writer == none) return self.capture(p, &im.stdout, bytes);
                if (!self.write(p, bytes)) {
                    p.pending_bytes.set(bytes[0..@min(bytes.len, im.limits.pipe_bytes)]);
                    p.phase = .writing;
                }
            },
            .stderr => |bytes| self.capture(p, &im.stderr, bytes),
            .pipeline => |stages| self.spawn(slot, stages) catch |err| {
                self.stop(if (err == error.Limit) .limited else .failed);
            },
            .file => |file| self.fileRequest(slot, file),
        }
    }

    fn fileRequest(self: *Job, slot: u32, file: File) void {
        const im = &self.image;
        const p = &im.processes[slot];
        if (p.id != null and file.id <= p.id.?) return self.stop(.failed);
        if (file.path.len > p.path.len or file.data.len > size) return self.stop(.limited);
        p.id = file.id;
        p.kind = file.kind;
        const allowed = switch (file.kind) {
            .read, .list => im.limits.read,
            .write, .append, .rm => im.limits.write,
            .rename => im.limits.read and im.limits.write,
        };
        if (!allowed) {
            p.response = .denied;
            return;
        }
        if (!self.charge(@intCast(file.data.len))) return;
        if (std.mem.startsWith(u8, file.path, "/tmp/")) {
            // Only the volume can rename, remove or list. It checks both rename paths.
            const granted = switch (file.kind) {
                .read => im.limits.scratch_read,
                .write, .append => im.limits.scratch_write,
                else => false,
            };
            if (!granted) {
                p.response = .denied;
                return;
            }
            const name = file.path[5..];
            if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, '/') != null or
                std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            {
                p.response = .denied;
                return;
            }
            const i = for (im.scratch[0..im.files], 0..) |*entry, i| {
                if (std.mem.eql(u8, entry.name[0..entry.len], name)) break i;
            } else im.files;
            if (i == im.files) {
                if (file.kind == .read) {
                    p.response = .missing;
                    return;
                }
                if (im.files == im.scratch.len) return self.stop(.limited);
                im.files += 1;
                @memcpy(im.scratch[i].name[0..name.len], name);
                im.scratch[i].len = @intCast(name.len);
                im.scratch[i].data.len = 0;
            }
            const data = &im.scratch[i].data;
            if (file.kind == .read) {
                if (!self.charge(data.len)) return;
                p.pending_bytes.set(data.view());
            } else {
                if (file.kind == .write) data.len = 0;
                if (file.data.len > size - data.len) return self.stop(.limited);
                @memcpy(data.bytes[data.len..][0..file.data.len], file.data);
                data.len += @intCast(file.data.len);
                p.pending_bytes.len = 0;
            }
            p.response = .ok;
            return;
        }
        @memcpy(p.path[0..file.path.len], file.path);
        p.path_len = @intCast(file.path.len);
        p.pending_bytes.set(file.data);
        p.phase = .file;
    }

    /// The host must check resolved paths and bind completions to this job and generation.
    pub fn pending(self: *Job, slot: u32) ?File {
        if (slot >= none) return null;
        const p = &self.image.processes[slot];
        if (p.phase != .file) return null;
        return .{ .id = p.id.?, .kind = p.kind, .path = p.path[0..p.path_len], .data = p.pending_bytes.view() };
    }

    pub fn complete(self: *Job, slot: u32, id: u32, reply: Reply) bool {
        const file = self.pending(slot) orelse return false;
        if (file.id != id) return false;
        const p = &self.image.processes[slot];
        p.phase = .ready;
        p.response = reply;
        switch (reply) {
            .ok => |bytes| {
                if (bytes.len > size) self.stop(.limited) else if (self.charge(@intCast(bytes.len)))
                    p.pending_bytes.set(bytes);
            },
            .uncertain => self.stop(.uncertain),
            else => {},
        }
        return true;
    }

    pub fn step(self: *Job) bool {
        var ctx = self.next() orelse return false;
        const action = self.programs[self.image.processes[ctx.slot].program].run(&ctx);
        self.submit(action, ctx.used);
        return true;
    }

    /// A synchronous driver has no external file provider. Deny rather than retry.
    pub fn wait(self: *Job) Result {
        while (self.image.status == null) {
            if (self.step()) continue;
            if (self.image.status != null) break;
            for (0..none) |slot| {
                const file = self.pending(@intCast(slot)) orelse continue;
                _ = self.complete(@intCast(slot), file.id, .denied);
                break;
            } else self.stop(.failed);
        }
        const im = &self.image;
        return .{
            .status = im.status.?,
            .code = if (im.status == .exited) im.processes[0].code else null,
            .stdout = im.stdout.view(),
            .stderr = im.stderr.view(),
            .truncated = im.truncated,
            .fuel = im.fuel,
        };
    }

    pub fn cancel(self: *Job) Result {
        self.stop(.cancelled);
        return self.wait();
    }
};
