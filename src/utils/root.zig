//! Literal utility dispatch. Registration supplies code only, never host resources.
const std = @import("std");
const c = @import("context.zig");
const groups = .{
    @import("archive.zig"),
    @import("basic.zig"),
    @import("binary.zig"),
    @import("change.zig"),
    @import("facts.zig"),
    @import("lines.zig"),
    @import("metadata.zig"),
    @import("misc.zig"),
    @import("patch.zig"),
    @import("scalars.zig"),
    @import("select.zig"),
    @import("view.zig"),
};

pub const Entry = c.Entry;
pub const duration = @import("duration.zig");
pub const Node = @import("node.zig").Node;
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
    nodes: []const Node = &.{},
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

fn accepts(name: []const u8, args: c.Args) bool {
    if (args.len > 4096) return false;
    for (args) |arg| if (arg.len > 1 << 20) return false;
    inline for (groups) |group| {
        for (group.names) |key| {
            if (std.mem.eql(u8, key, name)) return group.accepts(name, args);
        }
    }
    return false;
}

/// Return a single input operand only for unambiguous filter grammars.
pub fn inputFile(name: []const u8, args: c.Args) ?[]const u8 {
    if (args.len == 0) return null;
    const last = args[args.len - 1];
    if (last.len == 0 or last.len > 4096 or last[0] == '-') return null;
    const filters = [_][]const u8{
        "sort", "head",  "tail",  "cut", "rev", "tac", "nl",   "fold", "expand", "unexpand",
        "grep", "fgrep", "egrep", "rg",  "sed", "awk", "mawk", "gawk", "nawk",
    };
    for (filters) |key| {
        if (!std.mem.eql(u8, name, key)) continue;
        if (accepts(name, args) or !accepts(name, args[0 .. args.len - 1])) return null;
        return last;
    }
    return null;
}

pub fn supportsOptions(name: []const u8, args: c.Args) bool {
    return accepts(name, args) or inputFile(name, args) != null;
}

/// Output borrows the two caller buffers. Inputs, scratch and outputs must not overlap.
pub fn run(name: []const u8, options: Options) Error!Result {
    if (options.stdin.len > 16 << 20) return error.Limit;
    var args = options.args;
    var stdin = options.stdin;
    if (inputFile(name, args)) |path| {
        stdin = for (options.files) |file| {
            if (std.mem.eql(u8, path, file.name)) break file.value;
        } else return error.Denied;
        args = args[0 .. args.len - 1];
    }
    if (stdin.len > 16 << 20) return error.Limit;
    var scratch = std.heap.FixedBufferAllocator.init(options.scratch);
    var out = std.Io.Writer.fixed(options.stdout);
    var err = std.Io.Writer.fixed(options.stderr);
    inline for (groups) |group| {
        for (group.names) |key| {
            if (!std.mem.eql(u8, key, name)) continue;
            if (!accepts(name, args)) return error.Unsupported;
            const status = group.run(name, .{
                .args = args,
                .stdin = stdin,
                .allocator = scratch.allocator(),
                .out = &out,
                .err = &err,
                .files = options.files,
                .nodes = options.nodes,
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
