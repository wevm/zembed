//! The shell: one process of the interpreter in `interp.zig` on the private volume, as
//! bash 5.3 runs `bash -c`. Commands it does not implement go to the host or fail with 127.
const std = @import("std");
const volume = @import("files");
const utils = @import("utils");
const interp = @import("interp.zig");
const inspector = @import("inspect.zig");
const curl = @import("curl.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Error = error{ OutOfMemory, Limit };

const Storage = struct {
    allocator: Allocator,
    bytes: []u8,

    fn release(self: Storage) void {
        assert(self.bytes.len > 0);
        assert(self.bytes.len <= std.math.maxInt(u32));
        // The safe-mode fill of `free` would write every byte once more.
        self.allocator.rawFree(self.bytes, .@"1", @returnAddress());
    }
};

/// A finished script: its exit status and both streams, which borrow `storage`.
pub const Execution = struct {
    stdout: Bytes,
    stderr: Bytes,
    exit_code: u8,
    /// The signal that ended the shell, or 0 when it exited.
    signal: u8 = 0,
    /// The virtual nanoseconds until the last process holding either stream ended.
    elapsed_ns: u64 = 0,
    /// A bound ended the script: its fuel, its memory, a pipe that outgrew its share of the
    /// memory, or a fixed cap. The shell reported it on stderr with status 2.
    limited: bool = false,
    /// The fuel the main process had left at its end.
    fuel_left: u64 = 0,
    storage: Storage,

    pub fn deinit(self: *Execution) void {
        assert(self.stdout.len <= self.storage.bytes.len);
        assert(self.stderr.len <= self.storage.bytes.len);
        self.storage.release();
        self.* = undefined;
    }
};

/// One environment variable or other name and value pair.
pub const Entry = utils.Entry;

/// A command the shell does not implement, offered to the host with its exported variables.
pub const Call = interp.HostCall;

/// Answers commands the shell does not know. `command` returns null to report it missing.
pub const Host = interp.Host;

/// One shell process: the arguments after its name, as `sh ARGS` takes them, and its
/// environment, standard input and private files.
pub const Invocation = struct {
    argv: []const Bytes = &.{},
    /// The shell's own name, `$0` of a script read from standard input.
    name: Bytes = "sh",
    stdin: Bytes = "",
    env: []const Entry = &.{},
    tree: ?*volume.Volume = null,
    access: volume.Access = .{},
    /// A volume directory that stands for `/tmp`, or empty when `/tmp` is a plain path.
    tmp: Bytes = "",
    /// Utilities the shell provides that PATH searches skip, as a host without them would.
    hidden: []const Bytes = &.{},
    fuel: u64,
    /// The most bytes the process holds at once, its scratch included.
    memory: u32,
    host: ?Host = null,
};

/// The types a split core's units pass each other by pointer (src/abi/unit.zig).
pub const unit_types = [_]type{ Invocation, Execution, Inspection, InspectOptions, Report, Call, Host, volume.Access, Allocator };

/// Refuses an allocation that would hold more than `left` bytes at once.
const Budget = struct {
    parent: Allocator,
    left: u64,

    fn allocator(self: *Budget) Allocator {
        assert(self.left <= std.math.maxInt(u32));
        assert(@intFromPtr(self) != 0);
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        assert(self.left <= std.math.maxInt(u32));
        if (len > self.left) return null;
        assert(len <= self.left);
        const ptr = self.parent.rawAlloc(len, alignment, ra) orelse return null;
        self.left -= len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        assert(self.left <= std.math.maxInt(u32));
        if (len > buf.len and len - buf.len > self.left) return false;
        if (!self.parent.rawResize(buf, a, len, ra)) return false;
        self.left = self.left + buf.len - len;
        assert(self.left <= std.math.maxInt(u32));
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        assert(self.left <= std.math.maxInt(u32));
        if (len > buf.len and len - buf.len > self.left) return null;
        const ptr = self.parent.rawRemap(buf, a, len, ra) orelse return null;
        self.left = self.left + buf.len - len;
        assert(self.left <= std.math.maxInt(u32));
        return ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        assert(self.left <= std.math.maxInt(u32));
        self.parent.rawFree(buf, alignment, ra);
        self.left += buf.len;
        assert(self.left <= std.math.maxInt(u32));
    }
};

/// The branch a command took, which a simulation root's `shell_dispatch.reached` receives.
pub const Reached = interp.Shell.Reached;

/// What `inspect` reports of a script, and the host answers it takes.
pub const Report = inspector.Report;
pub const InspectOptions = inspector.Options;
pub const Kind = inspector.Kind;
pub const pythonCommand = inspector.pythonCommand;
/// What `curl` asks of a host with a network tool.
pub const Curl = curl.Curl;
pub const curlCommand = curl.parse;

/// A report and the memory that holds it, which also holds a copy of the source.
pub const Inspection = struct {
    report: Report,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Inspection) void {
        assert(self.report.commands.len <= inspector.max_commands);
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Reports each command `source` can run, as `process` would run it with `invocation`,
/// without running any. It reads the invocation's volume and changes nothing on it.
pub fn inspect(
    allocator: Allocator,
    invocation: Invocation,
    source: Bytes,
    options: InspectOptions,
) Error!Inspection {
    assert(invocation.fuel > 0);
    var shell = invocation;
    shell.argv = &.{ "-c", "" };
    const running = try Running.create(allocator, shell);
    defer running.destroy();
    const sh = &running.proc.sh;
    // On the heap and traced by method, since a split core's shell reaches volumes only by
    // pointer (src/files/split.zig).
    const probe = try volume.Volume.create(allocator);
    defer probe.destroy();
    var trace: volume.Volume.Trace = .{ .context = sh, .before = refuse, .after = settle };
    probe.setTrace(&trace);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const copy = try arena.allocator().dupe(u8, source);
    const report = inspector.run(sh, probe, arena.allocator(), copy, options) catch |e|
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Limit,
        };
    assert(report.commands.len <= inspector.max_commands);
    return .{ .report = report, .arena = arena };
}

/// The probe volume's trace: the first request ends a probed utility's argument parsing.
fn refuse(ctx: *anyopaque, access: volume.Access, r: volume.Request) volume.Error!?volume.Reply {
    const sh: *interp.Shell = @ptrCast(@alignCast(ctx));
    assert(sh.probe);
    assert(!sh.probed or access.cwd.len > 0);
    _ = r;
    sh.probed = true;
    return error.Busy;
}

fn settle(ctx: *anyopaque, result: volume.Error!volume.Reply) volume.Error!void {
    _ = ctx;
    _ = result catch {};
}

/// Runs a shell process to its end. Returned slices last until deinit.
pub fn process(allocator: Allocator, invocation: Invocation) Error!Execution {
    const running = try Running.create(allocator, invocation);
    defer running.destroy();
    const ended = running.advance(null);
    assert(ended);
    return running.finish();
}

/// A shell process that runs in slices of steps, so the caller keeps control between them,
/// and ends as `process` ends.
pub const Running = struct {
    allocator: Allocator,
    /// The allocator the process holds points here, so the value lives on the heap.
    budget: Budget,
    /// Copies of the invocation's arguments, input and environment, which the process reads
    /// after `create` returns.
    copies: std.heap.ArenaAllocator,
    proc: *interp.Process,

    /// Starts the process with no step run. The run keeps no slice of `invocation` except
    /// its tree, access and host, which must outlive it.
    pub fn create(allocator: Allocator, invocation: Invocation) Error!*Running {
        assert(invocation.fuel > 0);
        if (invocation.memory == 0) return error.Limit;
        assert(invocation.memory > 0);
        const self = try allocator.create(Running);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .budget = .{ .parent = allocator, .left = invocation.memory },
            .copies = .init(allocator),
            .proc = undefined,
        };
        errdefer self.copies.deinit();
        const arena = self.copies.allocator();
        const argv = try arena.alloc(Bytes, invocation.argv.len);
        for (argv, invocation.argv) |*copy, arg| copy.* = try arena.dupe(u8, arg);
        const env = try arena.alloc(Entry, invocation.env.len);
        for (env, invocation.env) |*copy, entry| copy.* = .{
            .name = try arena.dupe(u8, entry.name),
            .value = try arena.dupe(u8, entry.value),
        };
        const hidden = try arena.alloc(Bytes, invocation.hidden.len);
        for (hidden, invocation.hidden) |*copy, name| copy.* = try arena.dupe(u8, name);
        self.proc = interp.Process.create(self.budget.allocator(), .{
            .argv = argv,
            .name = try arena.dupe(u8, invocation.name),
            .stdin = try arena.dupe(u8, invocation.stdin),
            .env = env,
            .tree = invocation.tree,
            .access = invocation.access,
            .tmp = try arena.dupe(u8, invocation.tmp),
            .hidden = hidden,
            .fuel = invocation.fuel,
            .memory = invocation.memory,
            .host = invocation.host,
        }) catch |e| return mapError(e);
        return self;
    }

    /// Runs at most `steps` steps, or every one when null. Returns true at the end.
    pub fn advance(self: *Running, steps: ?u64) bool {
        assert(steps == null or steps.? > 0);
        return self.proc.advance(steps);
    }

    /// The execution of an ended process. Its slices last until its deinit.
    pub fn finish(self: *Running) Error!Execution {
        const gpa = self.budget.allocator();
        const allocator = self.allocator;
        const result = self.proc.result() catch |e| return mapError(e);
        // Output with nothing on stderr becomes the storage as it is, without a copy. The
        // budget only counts, so the caller's allocator frees what it handed out.
        if (result.stderr.len == 0 and result.stdout.len > 0) {
            return .{
                .stdout = result.stdout,
                .stderr = result.stdout[result.stdout.len..],
                .exit_code = result.status,
                .signal = result.signal,
                .elapsed_ns = result.elapsed_ns,
                .limited = result.limited,
                .fuel_left = result.fuel_left,
                .storage = .{ .allocator = allocator, .bytes = result.stdout },
            };
        }
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const total = result.stdout.len + result.stderr.len;
        // Raw memory: both copies below fill it, so the safe-mode fill of `alloc` is waste.
        const raw = allocator.rawAlloc(@max(total, 1), .@"1", @returnAddress()) orelse
            return error.OutOfMemory;
        const bytes = raw[0..@max(total, 1)];
        @memcpy(bytes[0..result.stdout.len], result.stdout);
        @memcpy(bytes[result.stdout.len..total], result.stderr);
        assert(total <= bytes.len);
        return .{
            .stdout = bytes[0..result.stdout.len],
            .stderr = bytes[result.stdout.len..total],
            .exit_code = result.status,
            .signal = result.signal,
            .elapsed_ns = result.elapsed_ns,
            .limited = result.limited,
            .fuel_left = result.fuel_left,
            .storage = .{ .allocator = allocator, .bytes = bytes },
        };
    }

    /// The fuel the main process has left, ended or not.
    pub fn fuelLeft(self: *const Running) u64 {
        return self.proc.sh.fuel.*;
    }

    /// Frees the process, ended or not.
    pub fn destroy(self: *Running) void {
        const allocator = self.allocator;
        self.proc.destroy();
        self.copies.deinit();
        allocator.destroy(self);
    }

    fn mapError(err: interp.Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Limit,
        };
    }
};
