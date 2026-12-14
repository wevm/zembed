//! Adapter for the cooperative kernel. Jobs inherit no file or environment snapshots.
//! Cat streams chunks. Other filters consume one bounded input before emitting their result.
const std = @import("std");
const kernel = @import("kernel");
const utils = @import("utils");

const State = extern struct {
    output: utils.Stream,
    input: [16384]u8,
    diagnostic: [1024]u8,
    scratch: [31712]u8,
    size: u32,
    errors: u32,
    stage: u8,
    status: u8,
};

comptime {
    std.debug.assert(@sizeOf(State) <= 65536);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn reads(name: []const u8) bool {
    const sources = [_][]const u8{
        "echo", "printf", "true", "false", "env", "printenv", "basename", "dirname", "seq", "expr",
    };
    for (sources) |source| if (eq(name, source)) return false;
    return true;
}

fn compute(ctx: *kernel.Context, state: *State) kernel.Action {
    if (state.size > state.input.len) return .fail;
    ctx.used = 1 + @as(u64, state.size);
    for (ctx.args) |arg| ctx.used += arg.len;
    if (ctx.used > ctx.allowance) return .fail;
    // Scratch can contain local pointers. No pointer may survive a yield.
    defer @memset(&state.scratch, 0);
    const result = utils.run(ctx.name, .{
        .args = ctx.args,
        .stdin = state.input[0..state.size],
        .stdout = &state.output.bytes,
        .stderr = &state.diagnostic,
        .scratch = &state.scratch,
    }) catch return .fail;
    state.output.total = @intCast(result.stdout.len);
    state.errors = @intCast(result.stderr.len);
    state.status = result.status;
    state.stage = 1;
    return emit(state);
}

fn emit(state: *State) kernel.Action {
    const bytes = state.output.pending() catch return .fail;
    if (bytes.len != 0) return .{ .stdout = bytes };
    if (state.errors > state.diagnostic.len) return .fail;
    if (state.errors == 0) return .{ .exit = state.status };
    state.stage = 2;
    return .{ .stderr = state.diagnostic[0..state.errors] };
}

/// Offers borrow the kernel's process image until the next poll of this stage.
pub fn poll(ctx: *kernel.Context) kernel.Action {
    if (ctx.state.len < @sizeOf(State) or ctx.broken) return .fail;
    const state: *State = @ptrCast(ctx.state.ptr);
    const cat = eq(ctx.name, "cat");
    if (ctx.initial) {
        if (!utils.supportsOptions(ctx.name, ctx.args)) return .fail;
        if (cat) for (ctx.args) |arg| {
            if (!eq(arg, "-")) return .fail;
        };
        if (!reads(ctx.name)) return compute(ctx, state);
        return .{ .read = state.input.len };
    }
    switch (state.stage) {
        0 => {
            if (ctx.eof) return if (cat) .{ .exit = 0 } else compute(ctx, state);
            if (ctx.input.len == 0) return .fail;
            if (cat) {
                state.output.append(ctx.input) catch return .fail;
                state.stage = 1;
                return emit(state);
            }
            if (state.size > state.input.len or ctx.input.len > state.input.len - state.size)
                return .fail;
            @memcpy(state.input[state.size..][0..ctx.input.len], ctx.input);
            state.size += @intCast(ctx.input.len);
            return .{ .read = @intCast(@max(1, state.input.len - state.size)) };
        },
        1 => {
            state.output.acknowledge(ctx.count) catch return .fail;
            if (cat and state.output.total == 0) {
                state.stage = 0;
                return .{ .read = state.input.len };
            }
            return emit(state);
        },
        2 => return if (ctx.count == state.errors) .{ .exit = state.status } else .fail,
        else => return .fail,
    }
}
