//! Literal utility dispatch. Registration supplies code only, never host resources.
const std = @import("std");
const c = @import("context.zig");
const groups = .{
    @import("archive.zig"),
    @import("basic.zig"),
    @import("binary.zig"),
    @import("change.zig"),
    @import("lines.zig"),
    @import("scalars.zig"),
    @import("select.zig"),
    @import("view.zig"),
};

pub const Entry = c.Entry;
pub const Target = c.Target;
pub const Stream = @import("stream.zig").Stream;
pub const Error = error{ Missing, Unsupported, Denied, Limit };
pub const Options = struct {
    args: c.Args = &.{},
    stdin: []const u8 = "",
    stdout: []u8,
    stderr: []u8,
    scratch: []u8,
    files: []const Entry = &.{},
    targets: []const Target = &.{},
    env: []const Entry = &.{},
    entropy: []const u8 = "",
    facts: []const Entry = &.{},
    commands: c.Args = &.{},
};
pub const Result = struct { stdout: []const u8, stderr: []const u8, status: u8 };

pub const names = blk: {
    var list: []const []const u8 = &.{};
    for (groups) |group| list = list ++ group.names;
    break :blk list;
};

pub fn supports(name: []const u8) bool {
    for (names) |key| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

pub fn supportsOptions(name: []const u8, args: c.Args) bool {
    inline for (groups) |group| {
        for (group.names) |key| {
            if (std.mem.eql(u8, key, name)) return group.accepts(name, args);
        }
    }
    return false;
}

/// Output borrows the two caller buffers. Inputs, scratch and outputs must not overlap.
pub fn run(name: []const u8, options: Options) Error!Result {
    var scratch = std.heap.FixedBufferAllocator.init(options.scratch);
    var out = std.Io.Writer.fixed(options.stdout);
    var err = std.Io.Writer.fixed(options.stderr);
    inline for (groups) |group| {
        for (group.names) |key| {
            if (!std.mem.eql(u8, key, name)) continue;
            if (!group.accepts(name, options.args)) return error.Unsupported;
            const status = group.run(name, .{
                .args = options.args,
                .stdin = options.stdin,
                .allocator = scratch.allocator(),
                .out = &out,
                .err = &err,
                .files = options.files,
                .targets = options.targets,
                .env = options.env,
                .entropy = options.entropy,
                .facts = options.facts,
                .commands = options.commands,
            }) catch |failure| switch (failure) {
                error.WriteFailed, error.OutOfMemory, error.Limit => return error.Limit,
                error.Denied => return error.Denied,
                error.Unsupported => return error.Unsupported,
            };
            std.debug.assert(out.end <= options.stdout.len);
            std.debug.assert(err.end <= options.stderr.len);
            return .{ .stdout = out.buffered(), .stderr = err.buffered(), .status = status };
        }
    }
    return error.Missing;
}
