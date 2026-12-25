//! Python on the runtime's private volume. `Running` builds a fresh machine in a heap the size
//! of the view's memory limit, compiles the source as `__main__`, and runs it in slices of
//! fuel. Every file operation goes through the volume with the view's access, so Python sees
//! the files the host, JavaScript and the shell see, and a denied path fails as the volume
//! denies it. Between slices the caller may stop the run.
const std = @import("std");
const assert = std.debug.assert;
const python = @import("python");
const volume = @import("files");
const unit = @import("unit");

const Allocator = std.mem.Allocator;

/// A core built without Python links `src/python/none.zig`, and installation refuses `py`.
pub const available = !@hasDecl(python, "unavailable");
/// The machine's clocks and entropy, which a build with Python resolves.
pub const Clock = python.Clock;
pub const Host = python.Host;

pub const Error = error{ OutOfMemory, Limit };

/// Whether the core links the C API bridge, whose machines take a C heap (PY-001).
const capi = available and python.capi_enabled;
/// The C heap of a machine in a core with the C API, which bounds what extensions allocate.
const c_heap_bytes: usize = 32 << 20;

/// The most arguments after `-c` a run takes, `max_python_argv` in src/abi/contract.zon.
pub const max_argv = 15;
/// Fuel in one slice of `Running.advance`.
const slice_fuel: u64 = 1 << 20;
/// The collector's mark stack, in offsets.
const mark_slots: usize = 1 << 16;
/// Offsets are 32 bits, so the heap stays below 4 GiB.
const max_heap: u64 = 1 << 31;
/// The prelude and builtins need this much heap before a script runs.
const min_heap: u64 = 4 << 20;

pub const Invocation = struct {
    source: []const u8,
    tree: ?*volume.Volume,
    access: volume.Access,
    fuel: u64,
    memory: u64,
    stdin: []const u8 = "",
    argv: []const []const u8 = &.{},
    /// The `NAME=VALUE` strings `os.environ` holds.
    env: []const []const u8 = &.{},
    tools: if (available) @FieldType(python.Options, "tools") else void = if (available) null else {},
    /// The modification time each write stamps, in nanoseconds since the Unix epoch.
    time: i64 = 0,
    /// The clocks and entropy `time`, `os.urandom` and `random` read, or none for a machine
    /// whose wall clock reads zero.
    host: ?Host = null,
    /// The run's level in the runtime's call tree. Its nested runs count from here toward
    /// the tree's limit of 16 levels.
    depth: u8 = 0,
    /// `sys.argv[0]`: `-c` for a source, `-` for one read from stdin, `-m` for a module the
    /// source runs, or the script's path as the command names it.
    argv0: []const u8 = "-c",
    /// The name tracebacks give the source, and `__main__.__file__` unless it starts with `<`.
    filename: []const u8 = "<string>",
    /// A script on the volume at this absolute path, which the run reads in place of
    /// `source` and names as its file.
    script: ?[]const u8 = null,
    /// The command's name, which starts the error for a script the run cannot read.
    program: []const u8 = "python3",
};

/// A finished run. Both streams borrow from `bytes` until deinit.
pub const Execution = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
    bytes: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Execution) void {
        // A raw free skips the fill of the whole output in safe builds.
        if (self.bytes.len > 0) self.allocator.rawFree(self.bytes, .@"1", @returnAddress());
        self.* = undefined;
    }
};

/// Runs `invocation` to its end in one call.
pub fn run(gpa: Allocator, invocation: Invocation) Error!Execution {
    const running = try Running.create(gpa, invocation);
    defer running.destroy();
    while (!running.advance()) {}
    return running.finish();
}

/// A split core runs Python in its own unit (src/abi/unit.zig), whose `python` module marks it.
const split = @hasDecl(python, "split");

/// The types a split core's units pass each other by pointer.
pub const unit_types = [_]type{ Invocation, Execution, volume.Access, Host, Allocator };

/// A run that the caller steps one slice of fuel at a time.
pub const Running = if (split) Remote else Local;

extern fn zembed_python_create(*const unit.Layout, *const Allocator, *const Invocation, *?*Remote) unit.Status;
extern fn zembed_python_advance(*Remote) bool;
extern fn zembed_python_finish(*Remote, *Execution) unit.Status;
extern fn zembed_python_fuel(*const Remote) u64;
extern fn zembed_python_missing(*Remote, *const Allocator, [*]const u8, u64, *?[]const []const u8) unit.Status;
extern fn zembed_python_destroy(*Remote) void;

/// A run in Python's unit (src/sdk/python_unit.zig), stepped as `Local` is.
const Remote = opaque {
    comptime {
        _ = unit.host;
    }

    pub fn create(gpa: Allocator, invocation: Invocation) Error!*Remote {
        assert(invocation.fuel > 0);
        assert(invocation.argv.len <= max_argv);
        var out: ?*Remote = null;
        const own = comptime unit.layout(&unit_types);
        try unit.check(zembed_python_create(&own, &gpa, &invocation, &out));
        return out.?;
    }

    pub fn advance(self: *Remote) bool {
        return zembed_python_advance(self);
    }

    pub fn fuelLeft(self: *const Remote) u64 {
        return zembed_python_fuel(self);
    }

    pub fn finish(self: *Remote) Error!Execution {
        var out: Execution = undefined;
        try unit.check(zembed_python_finish(self, &out));
        assert(out.stdout.len + out.stderr.len <= out.bytes.len);
        return out;
    }

    pub fn missing(self: *Remote, arena: Allocator, source: []const u8) Error!?[]const []const u8 {
        assert(source.len <= std.math.maxInt(u32));
        var names: ?[]const []const u8 = null;
        try unit.check(zembed_python_missing(self, &arena, source.ptr, source.len, &names));
        return names;
    }

    pub fn destroy(self: *Remote) void {
        zembed_python_destroy(self);
    }
};

/// A run on this unit's machine. The machine points into the value, so it lives on the heap.
const Local = struct {
    gpa: Allocator,
    memory: []align(8) u8,
    marks: []u32,
    bridge: Bridge,
    argv: [max_argv + 1][]const u8,
    /// Copies of the source, input and arguments, which the machine reads after `create`.
    copies: std.heap.ArenaAllocator,
    machine: python.Machine,
    result: ?python.Result = null,
    /// The machine's C heap in a core with the C API, reserved without a fill.
    c_heap: if (capi) []align(16) u8 else void = if (capi) &.{} else {},

    /// Builds the machine and compiles the source, with no slice run. The run keeps no slice
    /// of `invocation` except its tree, access, tools and host, which must outlive it.
    pub fn create(gpa: Allocator, invocation: Invocation) Error!*Running {
        comptime assert(available);
        assert(invocation.fuel > 0);
        assert(invocation.argv.len <= max_argv);
        if (invocation.memory < min_heap) return error.Limit;
        const heap_len: usize = @intCast(@min(invocation.memory, max_heap));
        const self = try gpa.create(Running);
        errdefer gpa.destroy(self);
        // A raw allocation reserves the heap without the safe modes' fill, so a run touches
        // only the pages it uses.
        const memory_ptr = gpa.rawAlloc(heap_len, .@"8", @returnAddress()) orelse
            return error.OutOfMemory;
        const memory: []align(8) u8 = @alignCast(memory_ptr[0..heap_len]);
        errdefer gpa.rawFree(memory, .@"8", @returnAddress());
        // The mark stack too, which only a deep collection reaches into.
        const marks_ptr = gpa.rawAlloc(mark_slots * 4, .of(u32), @returnAddress()) orelse
            return error.OutOfMemory;
        const marks: []u32 = @ptrCast(@alignCast(marks_ptr[0 .. mark_slots * 4]));
        errdefer gpa.rawFree(std.mem.sliceAsBytes(marks), .of(u32), @returnAddress());
        self.* = .{
            .gpa = gpa,
            .memory = memory,
            .marks = marks,
            .bridge = .{ .tree = invocation.tree, .access = invocation.access, .time = invocation.time },
            .argv = undefined,
            .copies = .init(gpa),
            .machine = undefined,
        };
        errdefer self.copies.deinit();
        const arena = self.copies.allocator();
        self.argv[0] = try arena.dupe(u8, invocation.argv0);
        const extra = invocation.argv.len;
        for (self.argv[1 .. 1 + extra], invocation.argv) |*copy, arg| {
            copy.* = try arena.dupe(u8, arg);
        }
        const env = try arena.alloc([]const u8, invocation.env.len);
        for (env, invocation.env) |*copy, entry| copy.* = try arena.dupe(u8, entry);
        if (capi) {
            const raw = gpa.rawAlloc(c_heap_bytes, .@"16", @returnAddress()) orelse
                return error.OutOfMemory;
            self.c_heap = @alignCast(raw[0..c_heap_bytes]);
        }
        errdefer if (capi) gpa.rawFree(self.c_heap, .@"16", @returnAddress());
        self.machine.init(.{
            .memory = memory,
            .marks = marks,
            .gpa = gpa,
            .fuel = invocation.fuel,
            .files = if (invocation.tree != null) self.bridge.files() else null,
            .tools = invocation.tools,
            .stdin = try arena.dupe(u8, invocation.stdin),
            .cwd = invocation.access.cwd,
            .argv = self.argv[0 .. 1 + extra],
            .env = env,
            .host = invocation.host,
            .c_heap = if (capi) self.c_heap else {},
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.PreludeFailed => error.Limit,
        };
        errdefer self.machine.deinit();
        self.machine.vm.level = invocation.depth;
        if (invocation.script) |path| {
            const source = try self.readScript(arena, invocation, path) orelse return self;
            try self.machine.start(source, try arena.dupe(u8, path));
            return self;
        }
        const filename = try arena.dupe(u8, invocation.filename);
        try self.machine.start(try arena.dupe(u8, invocation.source), filename);
        return self;
    }

    /// The script at `path` in `arena`, or null after the run ends with CPython's error for
    /// a file it cannot open: status 2, or 1 for a directory without `__main__.py`.
    fn readScript(self: *Running, arena: Allocator, invocation: Invocation, path: []const u8) Error!?[]const u8 {
        assert(path.len > 0);
        assert(self.result == null);
        var out: std.ArrayList(u8) = .empty;
        const failure: python.FileError = if (invocation.tree == null) error.NotFound else blk: {
            const files = self.bridge.files();
            files.read(files.context, path, &out, arena) catch |err| break :blk err;
            return out.items;
        };
        const err = &self.machine.vm.stderr;
        const gpa = self.gpa;
        switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.IsDirectory => try err.print(gpa, "{s}: can't find '__main__' module in '{s}'\n", .{ invocation.program, path }),
            error.Denied, error.NotPermitted => try err.print(gpa, "{s}: can't open file '{s}': [Errno 13] Permission denied\n", .{ invocation.program, path }),
            else => try err.print(gpa, "{s}: can't open file '{s}': [Errno 2] No such file or directory\n", .{ invocation.program, path }),
        }
        self.result = .{ .status = if (failure == error.IsDirectory) 1 else 2 };
        return null;
    }

    /// Runs one slice of fuel. Returns true at the end of the run.
    pub fn advance(self: *Running) bool {
        if (self.result != null) return true;
        switch (self.machine.run(slice_fuel)) {
            .done => |r| self.result = r,
            .paused => return false,
        }
        assert(self.result != null);
        return true;
    }

    /// The fuel the run has left, ended or not.
    pub fn fuelLeft(self: *const Running) u64 {
        return self.machine.vm.fuel;
    }

    /// The execution of an ended run, which the caller owns.
    pub fn finish(self: *Running) Error!Execution {
        const result = self.result.?;
        if (result.limited) |_| return error.Limit;
        const gpa = self.gpa;
        const out = self.machine.stdout();
        const err = self.machine.stderr();
        const bytes = try gpa.alloc(u8, @max(out.len + err.len, 1));
        @memcpy(bytes[0..out.len], out);
        @memcpy(bytes[out.len .. out.len + err.len], err);
        assert(out.len + err.len <= bytes.len);
        return .{
            .exit_code = result.status,
            .stdout = bytes[0..out.len],
            .stderr = bytes[out.len .. out.len + err.len],
            .bytes = bytes,
            .allocator = gpa,
        };
    }

    /// The top-level modules that the imports of `source` name and the machine cannot import,
    /// in `arena`, before any slice runs. Null when a lookup waits on an unloaded file of a
    /// lazy mount, since the scan cannot then decide.
    pub fn missing(self: *Running, arena: Allocator, source: []const u8) Error!?[]const []const u8 {
        assert(self.result == null);
        self.bridge.pended = false;
        const names = try self.machine.missingModules(arena, source);
        assert(self.result == null);
        if (self.bridge.pended) return null;
        return names;
    }

    /// Frees the run, ended or not.
    pub fn destroy(self: *Running) void {
        const gpa = self.gpa;
        self.machine.deinit();
        self.copies.deinit();
        if (capi) gpa.rawFree(self.c_heap, .@"16", @returnAddress());
        gpa.rawFree(std.mem.sliceAsBytes(self.marks), .of(u32), @returnAddress());
        gpa.rawFree(self.memory, .@"8", @returnAddress());
        gpa.destroy(self);
    }
};

/// The machine's `Files` over the volume, with one view's access.
const Bridge = struct {
    tree: ?*volume.Volume,
    access: volume.Access,
    time: i64,
    /// Set when an operation waits on an unloaded file of a lazy mount.
    pended: bool = false,

    fn files(self: *Bridge) python.Files {
        assert(self.tree != null);
        return .{
            .context = self,
            .read = read,
            .write = write,
            .stat = stat,
            .list = list,
            .remove = remove,
            .mkdir = mkdir,
            .rename = rename,
            .utime = utime,
            .lstat = lstat,
            .chmod = chmod,
            .chown = chown,
            .symlink = symlink,
            .readlink = readlink,
            .link = link,
            .read_range = readRange,
        };
    }

    fn of(context: *anyopaque) *Bridge {
        const self: *Bridge = @ptrCast(@alignCast(context));
        assert(self.tree != null);
        return self;
    }

    fn apply(self: *Bridge, request: volume.Request) python.FileError!volume.Reply {
        var stamped = request;
        stamped.time = self.time;
        return self.tree.?.apply(self.access, stamped) catch |err| {
            if (err == error.Pending) self.pended = true;
            return mapError(err);
        };
    }

    fn read(context: *anyopaque, path: []const u8, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const self = of(context);
        const reply = try self.apply(.{ .op = .read, .path = path, .end = volume.max_file });
        try out.appendSlice(gpa, reply.data);
    }

    fn readRange(context: *anyopaque, path: []const u8, start: u64, len: u64, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const self = of(context);
        // A volume file holds at most `max_file` bytes, so a start past it reads nothing.
        const from: u32 = @intCast(@min(start, volume.max_file));
        const count: u32 = @intCast(@min(len, volume.max_file));
        const reply = try self.apply(.{ .op = .read, .path = path, .start = from, .end = count });
        assert(reply.data.len <= count);
        try out.appendSlice(gpa, reply.data);
    }

    fn write(context: *anyopaque, path: []const u8, data: []const u8, append: bool) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = if (append) .append else .upsert, .path = path, .a = data });
    }

    fn stat(context: *anyopaque, path: []const u8) python.FileError!python.Stat {
        return describe(of(context), .stat, path);
    }

    fn lstat(context: *anyopaque, path: []const u8) python.FileError!python.Stat {
        return describe(of(context), .lstat, path);
    }

    fn describe(self: *Bridge, op: volume.Operation, path: []const u8) python.FileError!python.Stat {
        assert(op == .stat or op == .lstat);
        const reply = try self.apply(.{ .op = op, .path = path });
        const is_link = reply.meta.isLink();
        assert(!(is_link and reply.whole));
        return .{
            .directory = reply.whole,
            .link = is_link,
            .size = reply.count,
            .mtime_ns = reply.meta.mtime,
            .atime_ns = reply.meta.atime,
            .ctime_ns = reply.meta.ctime,
            .mode = reply.meta.mode & 0o7777,
            .nlink = reply.meta.nlink,
            .uid = reply.meta.uid,
            .gid = reply.meta.gid,
        };
    }

    fn chmod(context: *anyopaque, path: []const u8, mode: u32) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .chmod, .path = path, .start = mode & 0o7777 });
    }

    fn chown(context: *anyopaque, path: []const u8, uid: u32, gid: u32) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .chown, .path = path, .start = uid, .end = gid });
    }

    fn symlink(context: *anyopaque, target: []const u8, path: []const u8) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .symlink, .path = path, .a = target });
    }

    fn readlink(context: *anyopaque, path: []const u8, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const self = of(context);
        const reply = try self.apply(.{ .op = .readlink, .path = path, .end = volume.max_file });
        try out.appendSlice(gpa, reply.data);
    }

    fn link(context: *anyopaque, from: []const u8, to: []const u8) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .link, .path = from, .a = to });
    }

    fn list(context: *anyopaque, path: []const u8, out: *std.ArrayList([]const u8), gpa: Allocator) python.FileError!void {
        const self = of(context);
        const reply = try self.apply(.{ .op = .list, .path = path });
        if (reply.count == 0) return;
        var it = std.mem.splitScalar(u8, reply.data, 0);
        while (it.next()) |name| {
            if (name.len == 0) continue;
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try out.append(gpa, owned);
        }
    }

    fn remove(context: *anyopaque, path: []const u8, directory: bool) python.FileError!void {
        const self = of(context);
        // Bit 4 removes only an empty directory and bit 2 only a file, as rmdir and unlink do.
        _ = try self.apply(.{ .op = .remove, .path = path, .start = if (directory) 4 else 2 });
    }

    fn mkdir(context: *anyopaque, path: []const u8) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .mkdir, .path = path, .whole = false });
    }

    fn rename(context: *anyopaque, from: []const u8, to: []const u8) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .rename, .path = from, .a = to });
    }

    fn utime(context: *anyopaque, path: []const u8, atime_ns: i64, mtime_ns: i64) python.FileError!void {
        const self = of(context);
        _ = try self.apply(.{ .op = .utimes, .path = path, .atime = atime_ns, .mtime = mtime_ns });
    }

    fn mapError(err: volume.Error) python.FileError {
        return switch (err) {
            error.NotFound => error.NotFound,
            error.Exists => error.Exists,
            error.Denied => error.Denied,
            error.IsDirectory => error.IsDirectory,
            error.NotDirectory => error.NotDirectory,
            error.NotEmpty => error.NotEmpty,
            error.OutOfMemory => error.OutOfMemory,
            error.Limit => error.NoSpace,
            error.Unsupported => error.NotPermitted,
            error.Loop => error.Loop,
            error.CrossDevice => error.CrossDevice,
            else => error.Invalid,
        };
    }
};
