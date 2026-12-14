//! Inspect one or two explicit private files. Only the first distinct read crosses a poll.
//! The kernel resolves reads and owns all authority. No directory or stdin operations apply.
const std = @import("std");
const kernel = @import("kernel");
const utils = @import("utils");
const Bytes = []const u8;

pub const names = utils.view_names;

fn operands(name: Bytes, args: []const Bytes) ?[]const Bytes {
    for (names) |key| {
        if (std.mem.eql(u8, key, name)) break;
    } else return null;
    const paths = utils.viewOperands(name, args) orelse return null;
    if (paths.len == 0 or paths.len > 2) return null;
    if (paths.len == 1 and std.mem.eql(u8, name, "cmp")) return null;
    for (paths) |path| if (std.mem.eql(u8, path, "-")) return null;
    if (paths.len == 2 and std.mem.eql(u8, paths[0], paths[1])) return paths[0..1];
    return paths;
}

pub fn admit(name: Bytes, args: []const Bytes) bool {
    return operands(name, args) != null;
}

const State = extern struct {
    first: [16384]u8,
    size: u32,
    output: utils.Stream,
    diagnostic: utils.Stream,
    stage: u8,
    status: u8,

    const left = 1;
    const right = 2;
    const stdout = 3;
    const stderr = 4;

    fn emit(self: *State) kernel.Action {
        const out = self.output.pending() catch return .fail;
        if (out.len != 0) {
            self.stage = stdout;
            return .{ .stdout = out };
        }
        const err = self.diagnostic.pending() catch return .fail;
        if (err.len != 0) {
            self.stage = stderr;
            return .{ .stderr = err };
        }
        return .{ .exit = self.status };
    }
};

comptime {
    std.debug.assert(@sizeOf(State) <= 65536);
    std.debug.assert(@alignOf(State) <= 8);
}

/// Output borrows the slot until the next poll. Equal operands share one read.
pub fn poll(ctx: *kernel.Context) kernel.Action {
    if (ctx.broken or ctx.state.len < @sizeOf(State)) return .fail;
    const state: *State = @ptrCast(ctx.state.ptr);
    if (!ctx.initial) switch (state.stage) {
        State.stdout, State.stderr => {
            const stream = if (state.stage == State.stdout) &state.output else &state.diagnostic;
            stream.acknowledge(ctx.count) catch return .fail;
            return state.emit();
        },
        State.left, State.right => {},
        else => return .fail,
    };
    const paths = operands(ctx.name, ctx.args) orelse return .{ .exit = 2 };
    if (ctx.initial) {
        for (ctx.args) |arg| ctx.used += arg.len;
        if (ctx.used > ctx.allowance) return .fail;
        state.stage = State.left;
        return .{ .file = .{ .kind = .read, .id = 1, .path = paths[0] } };
    }
    const bytes = switch (ctx.reply orelse return .fail) {
        .ok => |data| data,
        .missing => return .{ .exit = 1 },
        .denied, .uncertain => return .fail,
    };
    if (bytes.len > state.first.len) return .{ .exit = 125 };
    ctx.used += bytes.len;
    if (ctx.used > ctx.allowance) return .fail;
    if (paths.len == 2 and state.stage == State.left) {
        @memcpy(state.first[0..bytes.len], bytes);
        state.size = @intCast(bytes.len);
        state.stage = State.right;
        return .{ .file = .{ .kind = .read, .id = 2, .path = paths[1] } };
    }
    var files: [2]utils.Entry = undefined;
    if (paths.len == 2) {
        if (state.size > state.first.len) return .fail;
        files[0] = .{ .name = paths[0], .value = state.first[0..state.size] };
    } else if (state.stage != State.left) return .fail;
    const last = paths.len - 1;
    files[last] = .{ .name = paths[last], .value = bytes };
    return compute(ctx, state, files[0..paths.len]);
}

fn compute(ctx: *kernel.Context, state: *State, files: []const utils.Entry) kernel.Action {
    std.debug.assert(files.len > 0);
    std.debug.assert(files.len <= 2);
    const result = utils.run(ctx.name, .{
        .args = ctx.args,
        .files = files,
        .stdout = &state.output.bytes,
        .stderr = &state.diagnostic.bytes,
        .scratch = &.{},
    }) catch |failure| return switch (failure) {
        error.Unsupported => .{ .exit = 2 },
        error.Missing => .{ .exit = 127 },
        error.Denied => .fail,
        error.Limit => .{ .exit = 125 },
    };
    state.output.total = @intCast(result.stdout.len);
    state.diagnostic.total = @intCast(result.stderr.len);
    state.status = result.status;
    return state.emit();
}
