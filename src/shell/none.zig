//! The shell's place in a core built without it. The SDK refuses the `sh` tool when this module
//! stands in for `root.zig`, so neither `process` nor `Running` runs. JavaScript hosts link
//! it into the core module that runtimes without `sh` load.
const std = @import("std");
const volume = @import("files");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

/// Marks the stand-in. The SDK checks it with `@hasDecl` before it installs `sh`.
pub const unavailable = true;

pub const Error = error{ OutOfMemory, Limit };

/// The finished script that `process` never returns.
pub const Execution = struct {
    stdout: Bytes,
    stderr: Bytes,
    exit_code: u8,
    signal: u8 = 0,
    limited: bool = false,
    fuel_left: u64 = 0,
    storage: struct { allocator: Allocator, bytes: []u8 },

    pub fn deinit(self: *Execution) void {
        self.* = undefined;
    }
};

/// One exported variable, as the real shell takes it.
pub const Entry = struct { name: Bytes, value: Bytes };

/// The fields of the real shell's invocation that the SDK sets.
pub const Invocation = struct {
    argv: []const Bytes,
    env: []const Entry = &.{},
    tree: ?*volume.Volume = null,
    access: volume.Access = .{},
    fuel: u64,
    memory: u64,
    stdin: Bytes = "",
    host: ?Host = null,
    hidden: []const Bytes = &.{},
};

/// A command the real shell would offer its host.
pub const Call = struct {
    argv: []const Bytes,
    cwd: Bytes,
    stdin: Bytes,
    env: []const Entry,
    fuel: *u64,
    gpa: Allocator,
    memory: u32,
    unread: *bool,
    waits: bool,
};

/// The host's side of a run that never starts.
pub const Host = struct {
    context: ?*anyopaque = null,
    command: *const fn (?*anyopaque, Call, *std.Io.Writer, *std.Io.Writer) ?u8,
    stopped: ?*const bool = null,
    waiting: ?*const bool = null,
};

/// Refuses every script. Installation already refused the `sh` tool.
pub fn process(allocator: Allocator, invocation: Invocation) Error!Execution {
    _ = allocator;
    std.debug.assert(invocation.fuel > 0);
    std.debug.assert(invocation.argv.len > 0);
    return error.Limit;
}

/// The stepped run that `create` never starts. Installation already refused the `sh` tool.
pub const Running = struct {
    /// Refuses every script, as `process` does.
    pub fn create(allocator: Allocator, invocation: Invocation) Error!*Running {
        _ = allocator;
        std.debug.assert(invocation.fuel > 0);
        std.debug.assert(invocation.argv.len > 0);
        return error.Limit;
    }

    /// Never runs, since `create` returns no run.
    pub fn advance(self: *Running, steps: ?u64) bool {
        _ = self;
        _ = steps;
        unreachable;
    }

    /// Never runs, since `create` returns no run.
    pub fn finish(self: *Running) Error!Execution {
        _ = self;
        unreachable;
    }

    /// Never runs, since `create` returns no run.
    pub fn fuelLeft(self: *const Running) u64 {
        _ = self;
        unreachable;
    }

    /// Never runs, since `create` returns no run.
    pub fn destroy(self: *Running) void {
        _ = self;
        unreachable;
    }
};

/// The host's answers that the real shell's `inspect` takes.
pub const InspectOptions = struct {
    context: ?*anyopaque = null,
    registered: ?*const fn (?*anyopaque, Bytes) bool = null,
    url: ?*const fn (?*anyopaque, Bytes) bool = null,
    python: bool = false,
};

/// Names no command, since no shell sends one to its host.
pub fn pythonCommand(argv: []const Bytes) bool {
    std.debug.assert(argv.len <= std.math.maxInt(u32));
    return false;
}

const curl = @import("curl.zig");
/// The real shell's reading of a `curl` command, which no shell sends here.
pub const Curl = curl.Curl;
pub const curlCommand = curl.parse;

/// The report that `inspect` never returns.
pub const Report = struct {
    /// Never runs, since `inspect` returns no report.
    pub fn write(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = self;
        _ = w;
        unreachable;
    }
};

/// The inspection that `inspect` never returns.
pub const Inspection = struct {
    report: Report,

    /// Never runs, since `inspect` returns no inspection.
    pub fn deinit(self: *Inspection) void {
        _ = self;
        unreachable;
    }
};

/// Refuses every script, as `process` does. Installation already refused the `sh` tool.
pub fn inspect(
    allocator: Allocator,
    invocation: Invocation,
    source: Bytes,
    options: InspectOptions,
) Error!Inspection {
    _ = allocator;
    _ = options;
    std.debug.assert(invocation.fuel > 0);
    std.debug.assert(source.len <= std.math.maxInt(u32));
    return error.Limit;
}
