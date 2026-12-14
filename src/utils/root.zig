//! Literal utility dispatch. Registration supplies code only, never host resources.
const std = @import("std");
const c = @import("context.zig");
// The shell supplies streams and cat operands, not metadata, targets or host facts.
const stream_groups = .{
    @import("basic.zig"),
    @import("binary.zig"),
    @import("lines.zig"),
    @import("scalars.zig"),
    @import("select.zig"),
};
const groups = stream_groups ++ .{
    @import("archive.zig"),
    @import("change.zig"),
    @import("facts.zig"),
    @import("metadata.zig"),
    @import("misc.zig"),
    @import("patch.zig"),
    @import("view.zig"),
};

pub const Entry = c.Entry;
pub const archiveInput = @import("archive.zig").jobInput;
pub const archive_names = @import("archive.zig").names;
pub const viewOperands = @import("view.zig").operands;
pub const view_names = @import("view.zig").names;
pub const binary_names = @import("binary.zig").names;
pub const duration = @import("duration.zig");
pub const Node = @import("node.zig").Node;
pub const Target = c.Target;
pub const Stream = @import("stream.zig").Stream;
pub const Error = error{ Missing, Unsupported, Denied, Limit };
pub const Options = struct {
    args: c.Args = &.{},
    stdin: []const u8 = "",
    /// Display label for an operand the host already resolved. Never grants a read.
    input_name: ?[]const u8 = null,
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

pub fn stream(name: []const u8) bool {
    inline for (stream_groups) |group| {
        for (group.names) |key| if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn bounded(args: c.Args) bool {
    if (args.len > 4096) return false;
    for (args) |arg| if (arg.len > 1 << 20) return false;
    return true;
}

fn accepts(comptime registry: anytype, name: []const u8, args: c.Args) bool {
    if (!bounded(args)) return false;
    inline for (registry) |group| {
        for (group.names) |key| {
            if (std.mem.eql(u8, key, name)) return group.accepts(name, args);
        }
    }
    return false;
}

/// Return a single input operand only for unambiguous filter grammars.
pub fn inputFile(name: []const u8, args: c.Args) ?[]const u8 {
    if (args.len == 0 or args.len > 4096) return null;
    const last = args[args.len - 1];
    if (last.len == 0 or last.len > 4096 or last[0] == '-') return null;
    if (std.mem.findScalar(u8, last, 0) != null) return null;
    const prefix = args[0 .. args.len - 1];
    inline for (.{ @import("lines.zig"), @import("select.zig"), @import("binary.zig") }) |group| {
        for (group.names) |key| {
            if (!std.mem.eql(u8, name, key)) continue;
            if (!bounded(prefix) or group.accepts(name, args)) return null;
            if (!group.acceptsFile(name, prefix)) return null;
            return last;
        }
    }
    return null;
}

pub fn supportsOptions(name: []const u8, args: c.Args) bool {
    return accepts(groups, name, args) or inputFile(name, args) != null;
}

/// Match runStream's registry, including operands the shell resolves before execution.
pub fn supportsStream(name: []const u8, args: c.Args) bool {
    return accepts(stream_groups, name, args) or inputFile(name, args) != null;
}

/// Output borrows the two caller buffers. Inputs, scratch and outputs must not overlap.
pub fn run(name: []const u8, options: Options) Error!Result {
    if (options.stdin.len > 16 << 20) return error.Limit;
    var args = options.args;
    var stdin = options.stdin;
    var resolved = options;
    if (inputFile(name, args)) |path| {
        stdin = for (options.files) |file| {
            if (std.mem.eql(u8, path, file.name)) break file.value;
        } else return error.Denied;
        resolved.input_name = path;
        args = args[0 .. args.len - 1];
    }
    resolved.args = args;
    resolved.stdin = stdin;
    return dispatch(groups, name, resolved);
}

/// Run an admitted stream command. The caller resolves its redirections before dispatch.
pub fn runStream(name: []const u8, options: Options) Error!Result {
    return dispatch(stream_groups, name, options);
}

// Indirect calls keep Wasm optimizers from merging every utility into the dispatcher.
const Group = struct {
    names: []const []const u8,
    accepts: *const fn ([]const u8, c.Args) bool,
    run: *const fn ([]const u8, c.Context) c.Error!u8,
};

fn dispatch(comptime registry: anytype, name: []const u8, options: Options) Error!Result {
    if (options.stdin.len > 16 << 20) return error.Limit;
    var scratch = std.heap.FixedBufferAllocator.init(options.scratch);
    var out = std.Io.Writer.fixed(options.stdout);
    var err = std.Io.Writer.fixed(options.stderr);
    const table = comptime blk: {
        var entries: [registry.len]Group = undefined;
        for (registry, 0..) |g, i| {
            entries[i] = .{ .names = &g.names, .accepts = g.accepts, .run = g.run };
        }
        break :blk entries;
    };
    for (&table) |group| {
        for (group.names) |key| {
            if (!std.mem.eql(u8, key, name)) continue;
            if (!bounded(options.args) or !group.accepts(name, options.args)) return error.Unsupported;
            const status = group.run(name, .{
                .args = options.args,
                .stdin = options.stdin,
                .input_name = options.input_name,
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
