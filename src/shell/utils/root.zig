//! Literal utility dispatch. Registration supplies code only, never host resources.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const c = @import("context.zig");
// The shell supplies streams and resolved operands, never metadata, targets or host facts.
const groups = .{
    @import("basic.zig"),
    @import("binary.zig"),
    @import("lines.zig"),
    @import("scalars.zig"),
    @import("select.zig"),
};

pub const Entry = c.Entry;
pub const duration = @import("duration.zig");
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
    env: []const Entry = &.{},
};
pub const Result = struct { stdout: []const u8, stderr: []const u8, status: u8 };

/// Reports whether `name` is a registered utility.
pub fn stream(name: []const u8) bool {
    assert(name.len <= max_len);
    inline for (groups) |group| {
        for (group.names) |key| if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn bounded(args: c.Args) bool {
    assert(args.len <= max_len);
    if (args.len > 4096) return false;
    assert(args.len <= 4096);
    for (args) |arg| if (arg.len > 1 << 20) return false;
    return true;
}

fn accepts(name: []const u8, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    if (!bounded(args)) return false;
    inline for (groups) |group| {
        for (group.names) |key| {
            if (std.mem.eql(u8, key, name)) return group.accepts(name, args);
        }
    }
    return false;
}

/// Returns a single input operand only for unambiguous filter grammars.
pub fn inputFile(name: []const u8, args: c.Args) ?[]const u8 {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    if (args.len == 0 or args.len > 4096) return null;
    const last = args[args.len - 1];
    if (last.len == 0 or last.len > 4096 or last[0] == '-') return null;
    if (std.mem.findScalar(u8, last, 0) != null) return null;
    const prefix = args[0 .. args.len - 1];
    assert(prefix.len <= args.len);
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

/// Matches the registry of `runStream`, with operands the shell resolves before execution.
pub fn supportsStream(name: []const u8, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    return accepts(name, args) or inputFile(name, args) != null;
}

/// Runs an admitted utility. The caller resolves its redirections before dispatch.
/// Output borrows the two caller buffers. Inputs, scratch and outputs must not overlap.
pub fn runStream(name: []const u8, options: Options) Error!Result {
    assert(name.len <= max_len);
    return dispatch(groups, name, options);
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
            const accepted = bounded(options.args) and group.accepts(name, options.args);
            if (!accepted) return error.Unsupported;
            const status = group.run(name, .{
                .args = options.args,
                .stdin = options.stdin,
                .input_name = options.input_name,
                .allocator = scratch.allocator(),
                .out = &out,
                .err = &err,
                .files = options.files,
                .env = options.env,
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
