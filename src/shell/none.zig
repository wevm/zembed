//! The shell's place in a core built without it. The SDK refuses the `sh` tool when this module
//! stands in for `root.zig`, so neither `process` nor `Running` runs. JavaScript hosts link
//! it into the core module that sandboxes without `sh` load.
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
    storage: struct { bytes: []u8 },

    pub fn deinit(self: *Execution) void {
        self.* = undefined;
    }
};

/// The fields of the real shell's invocation that the SDK sets.
pub const Invocation = struct {
    argv: []const Bytes,
    tree: ?*volume.Volume = null,
    access: volume.Access = .{},
    fuel: u64,
    memory: u64,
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
    pub fn destroy(self: *Running) void {
        _ = self;
        unreachable;
    }
};
