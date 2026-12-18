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
};

pub const Entry = c.Entry;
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

/// Appends the name of every registered utility.
pub fn names(a: std.mem.Allocator, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    assert(out.items.len <= max_len);
    inline for (groups) |group| try out.appendSlice(a, &group.names);
    assert(out.items.len > 0);
}

fn bounded(args: c.Args) bool {
    assert(args.len <= max_len);
    if (args.len > 4096) return false;
    assert(args.len <= 4096);
    for (args) |arg| if (arg.len > 1 << 20) return false;
    return true;
}

/// Reports whether `name` takes `args`, the check `runStream` makes before it runs.
pub fn accepts(name: []const u8, args: c.Args) bool {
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
    inline for (.{ @import("lines.zig"), @import("binary.zig") }) |group| {
        for (group.names) |key| {
            if (!std.mem.eql(u8, name, key)) continue;
            if (!bounded(prefix) or group.accepts(name, args)) return null;
            if (!group.acceptsFile(name, prefix)) return null;
            return last;
        }
    }
    return null;
}

/// Returns where the file operands start, for filter grammars whose options all come before
/// their files. The first operand that the options before it leave as a file starts them.
pub fn inputFiles(name: []const u8, args: c.Args) ?u32 {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    if (args.len == 0 or args.len > 4096) return null;
    var k: u32 = @intCast(args.len);
    while (k > 0) {
        k -= 1;
        const arg = args[k];
        if (arg.len == 0 or arg.len > 4096 or arg[0] == '-') return null;
        if (std.mem.findScalar(u8, arg, 0) != null) return null;
        if (inputFile(name, args[0 .. k + 1]) == null) continue;
        return if (k + 1 == args.len or many.has(name)) k else null;
    }
    return null;
}

/// The filters that read any number of files, where others take one input and maybe an output.
const many = std.StaticStringMap(void).initComptime(.{
    .{"rev"}, .{"tac"}, .{"fold"}, .{"od"}, .{"expand"}, .{"unexpand"}, .{"fmt"}, .{"strings"},
});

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
