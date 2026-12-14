//! Utility arguments borrow immutable bytes. Both writers and scratch have fixed limits.
const std = @import("std");

pub const Args = []const []const u8;
pub const Error = error{ WriteFailed, OutOfMemory, Unsupported, Denied, Limit };
pub const Entry = struct { name: []const u8, value: []const u8 };
pub const Target = struct { name: []const u8, buffer: []u8, length: *?u32 };
pub const Context = struct {
    args: Args,
    stdin: []const u8,
    input_name: ?[]const u8 = null,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    allocator: std.mem.Allocator,
    files: []const Entry = &.{},
    nodes: []const @import("node.zig").Node = &.{},
    targets: []const Target = &.{},
    env: []const Entry = &.{},
    entropy: []const u8 = "",
    facts: []const Entry = &.{},
    commands: Args = &.{},
};
