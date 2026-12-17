//! The shell: one process of the interpreter in `interp.zig` on the private volume, as
//! bash 5.3 runs `bash -c`. Commands it does not implement go to the host or fail with 127.
const std = @import("std");
const volume = @import("files");
const utils = @import("utils");
const interp = @import("interp.zig");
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

/// Runs a shell process to its end. Returned slices last until deinit.
pub fn process(allocator: Allocator, invocation: Invocation) Error!Execution {
    assert(invocation.fuel > 0);
    if (invocation.memory == 0) return error.Limit;
    assert(invocation.memory > 0);
    var budget: Budget = .{ .parent = allocator, .left = invocation.memory };
    const gpa = budget.allocator();
    const result = interp.process(gpa, .{
        .argv = invocation.argv,
        .name = invocation.name,
        .stdin = invocation.stdin,
        .env = invocation.env,
        .tree = invocation.tree,
        .access = invocation.access,
        .tmp = invocation.tmp,
        .hidden = invocation.hidden,
        .fuel = invocation.fuel,
        .memory = invocation.memory,
        .host = invocation.host,
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Limit,
    };
    // Output with nothing on stderr becomes the storage as it is, without a copy. The budget
    // only counts, so the caller's allocator frees what it handed out.
    if (result.stderr.len == 0 and result.stdout.len > 0) {
        return .{
            .stdout = result.stdout,
            .stderr = result.stdout[result.stdout.len..],
            .exit_code = result.status,
            .signal = result.signal,
            .elapsed_ns = result.elapsed_ns,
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
        .storage = .{ .allocator = allocator, .bytes = bytes },
    };
}
