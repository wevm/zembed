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
    return pollUtility(ctx, false);
}

/// The stored registry links only the argument-free tag 1 cat continuation.
pub fn pollCat(ctx: *kernel.Context) kernel.Action {
    if (!eq(ctx.name, "cat") or ctx.args.len != 0 or ctx.host != null) return .fail;
    return pollUtility(ctx, true);
}

fn pollUtility(ctx: *kernel.Context, comptime cat_only: bool) kernel.Action {
    if (ctx.state.len < @sizeOf(State) or ctx.broken) return .fail;
    const state: *State = @ptrCast(ctx.state.ptr);
    const cat = cat_only or eq(ctx.name, "cat");
    if (ctx.initial) {
        if (cat_only) return .{ .read = state.input.len };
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

/// A finite cat offers its entire last read to a sink that accepts the full chunk.
/// No other utility, partial acknowledgment or diagnostic has this continuation.
pub fn catStage(bytes: []align(8) const u8, input: []const u8) ?u8 {
    const state: *const State = @ptrCast(bytes.ptr);
    if (state.size != 0 or state.errors != 0 or state.status != 0 or state.output.sent != 0)
        return null;
    if (state.stage == 0 and state.output.total == 0) return 0;
    if (state.stage != 1 or state.output.total != input.len or input.len == 0) return null;
    if (!std.mem.eql(u8, state.output.bytes[0..input.len], input)) return null;
    return 1;
}

/// Rebuild the live tag 1 cat fields. Never persist scratch or unused buffer tails.
pub fn resumeCat(bytes: []align(8) u8, stage: u8, input: []const u8) void {
    const state: *State = @ptrCast(bytes.ptr);
    std.debug.assert(stage <= 1);
    std.debug.assert(input.len <= state.output.bytes.len);
    state.stage = stage;
    state.size = 0;
    state.status = 0;
    state.errors = 0;
    state.output.sent = 0;
    state.output.total = if (stage == 1) @intCast(input.len) else 0;
    if (stage == 1) @memcpy(state.output.bytes[0..input.len], input);
}
