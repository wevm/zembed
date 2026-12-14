//! Optional kernel stages. The host registers only admitted children and lends the clock per job.
const std = @import("std");
const kernel = @import("kernel");
const duration = @import("utils").duration;
const Bytes = []const u8;
const Args = []const Bytes;
const Action = kernel.Action;
const Context = kernel.Context;

const State = extern struct {
    end_ns: u64,
    data: [16384]u8,
    len: u32,
    at: u32,
    waiting: u8,
    failed: u8,
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn timeout(name: Bytes) bool {
    return eq(name, "timeout") or eq(name, "gtimeout");
}

/// Syntax only. The host must also admit the literal child in the same scoped registry.
pub fn admit(name: Bytes, args: Args) bool {
    if (eq(name, "sleep")) return duration.parse(args) != null;
    if (timeout(name)) {
        if (args.len < 2 or duration.parse(args[0..1]) == null) return false;
        if (eq(args[1], "sleep")) return duration.parse(args[2..]) != null;
        return args.len == 2 and (eq(args[1], "true") or eq(args[1], "false"));
    }
    if (eq(name, "yes")) {
        var bytes: u64 = 0;
        for (args) |arg| bytes += arg.len + 1;
        return bytes <= 8192;
    }
    if (eq(name, "xargs")) return parseXargs(args) != null;
    return false;
}

fn spawn(ctx: *Context, name: Bytes, args: Args) Action {
    ctx.child.* = .{ .name = name, .args = args };
    return .{ .pipeline = @as(*[1]kernel.Stage, @ptrCast(ctx.child)) };
}

fn timed(ctx: *Context, state: *State) Action {
    if (eq(ctx.name, "sleep") and duration.parse(ctx.args) == 0) return .{ .exit = 0 };
    const clock = ctx.clock orelse return .fail;
    if (timeout(ctx.name)) {
        // A single-child root has no sibling whose clock could inherit this deadline.
        if (ctx.slot != 0) return .fail;
        if (!ctx.initial) {
            const expired = if (clock.child_end_ns) |end| clock.now_ns >= end else false;
            clock.child_end_ns = null;
            return .{ .exit = if (expired) 124 else ctx.code };
        }
        const limit = duration.parse(ctx.args[0..1]) orelse return .fail;
        if (clock.child_end_ns != null) return .fail;
        if (limit != 0) clock.child_end_ns = std.math.add(u64, clock.now_ns, limit) catch return .fail;
        return spawn(ctx, ctx.args[1], ctx.args[2..]);
    }
    if (ctx.initial) {
        const delay = duration.parse(ctx.args) orelse return .fail;
        const cutoff = clock.child_end_ns orelse std.math.maxInt(u64);
        state.end_ns = clock.deadline(@min(delay, cutoff -| clock.now_ns)) catch return .fail;
    }
    if (clock.ready(state.end_ns) catch return .fail) return .{ .exit = 0 };
    return .yield;
}

fn yes(ctx: *Context, state: *State) Action {
    if (ctx.broken) return .{ .exit = 1 };
    if (ctx.initial) {
        var out = std.Io.Writer.fixed(&state.data);
        const args: Args = if (ctx.args.len == 0) &.{"y"} else ctx.args;
        for (args, 0..) |arg, i| {
            if (i != 0) out.writeByte(' ') catch return .fail;
            out.writeAll(arg) catch return .fail;
        }
        out.writeByte('\n') catch return .fail;
        var n: u32 = @intCast(out.end);
        while (n < 4096) : (n *= 2) @memcpy(state.data[n..][0..n], state.data[0..n]);
        state.len = n;
    } else {
        if (state.len == 0 or state.len > 8192 or state.at >= state.len) return .fail;
        if (ctx.count == 0 or ctx.count > state.len - state.at) return .fail;
        state.at += ctx.count;
        if (state.at == state.len) state.at = 0;
    }
    return .{ .stdout = state.data[state.at..state.len] };
}

const Xargs = struct {
    nul: bool = false,
    skip_empty: bool = false,
    count: u32 = 128,
    child: Bytes = "echo",
    prefix: Args = &.{},
};

fn parseXargs(args: Args) ?Xargs {
    var options = Xargs{};
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-0")) {
            options.nul = true;
        } else if (eq(arg, "-r")) {
            options.skip_empty = true;
        } else if (eq(arg, "-n")) {
            i += 1;
            if (i == args.len or std.mem.findNone(u8, args[i], "0123456789") != null) return null;
            options.count = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (options.count == 0 or options.count > 128) return null;
        } else {
            if (!eq(arg, "echo") and !eq(arg, "true") and !eq(arg, "false")) return null;
            options.child = arg;
            options.prefix = args[i + 1 ..];
            if (options.prefix.len >= 128) return null;
            options.count = @min(options.count, 128 - @as(u32, @intCast(options.prefix.len)));
            break;
        }
    }
    return options;
}

/// Admission precedes all effects, including input reads by `xargs -r`.
pub fn authorize(
    stage: kernel.Stage,
    registry: []const kernel.Program,
    timer: ?*const kernel.Timer,
    root: bool,
    utility: *const fn (*Context) Action,
) kernel.Error!void {
    const args = stage.args;
    if (eq(stage.name, "yes")) return;
    if (eq(stage.name, "sleep")) {
        const delay = duration.parse(args) orelse return error.Invalid;
        if (delay == 0) return;
        const clock = timer orelse return error.Denied;
        const cutoff = clock.child_end_ns orelse std.math.maxInt(u64);
        _ = try clock.deadline(@min(delay, cutoff -| clock.now_ns));
        return;
    }
    const wrapper = timeout(stage.name);
    if (wrapper and !root) return error.Denied;
    const child = if (wrapper) args[1] else (parseXargs(args) orelse return error.Invalid).child;
    // Match the embedded implementation as well as its name. A callback is not a timer child.
    const expected = if (eq(child, "sleep")) &poll else utility;
    for (registry) |entry| {
        if (!eq(entry.name, child)) continue;
        if (entry.run != expected) return error.Denied;
        if (!wrapper) return;
        const clock = timer orelse return error.Denied;
        const limit = duration.parse(args[0..1]) orelse return error.Invalid;
        if (limit != 0) _ = try clock.deadline(limit);
        if (limit == 0 and eq(child, "sleep")) _ = try clock.deadline(duration.parse(args[2..]).?);
        return;
    }
    return error.Denied;
}

fn xargs(ctx: *Context, state: *State) Action {
    const options = parseXargs(ctx.args) orelse return .fail;
    if (state.len > state.data.len or state.at > state.len) return .fail;
    if (state.waiting == 0) {
        if (!ctx.initial and !ctx.eof) {
            if (ctx.input.len == 0 or ctx.input.len > state.data.len - state.len) return .fail;
            @memcpy(state.data[state.len..][0..ctx.input.len], ctx.input);
            state.len += @intCast(ctx.input.len);
        }
        if (!ctx.eof) return .{ .read = @intCast(@max(1, state.data.len - state.len)) };
        if (!options.nul and std.mem.findAny(u8, state.data[0..state.len], "'\"\\\x00") != null)
            return .{ .exit = 2 };
    } else {
        if (ctx.code == 255) return .{ .exit = 124 };
        if (ctx.code != 0) state.failed = 123;
    }
    const argv = ctx.child_args;
    const base: u32 = @intCast(options.prefix.len);
    @memcpy(argv[0..base], options.prefix);
    var n: u32 = 0;
    while (state.at < state.len and n < options.count) {
        const rest = state.data[state.at..state.len];
        const end = std.mem.findAny(u8, rest, if (options.nul) "\x00" else " \t\n") orelse rest.len;
        state.at += @intCast(end + @intFromBool(end < rest.len));
        if (end == 0 and !options.nul) continue;
        argv[base + n] = rest[0..end];
        n += 1;
    }
    if (n == 0 and (state.waiting != 0 or options.skip_empty)) return .{ .exit = state.failed };
    state.waiting = 1;
    return spawn(ctx, options.child, argv[0 .. base + n]);
}

/// Borrow the job's scratch for a single child submission. No pointer survives in state.
pub fn poll(ctx: *Context) Action {
    if (ctx.state.len < @sizeOf(State)) return .fail;
    if (ctx.initial and !admit(ctx.name, ctx.args)) return .{ .exit = 2 };
    const state: *State = @ptrCast(ctx.state.ptr);
    if (eq(ctx.name, "yes")) return yes(ctx, state);
    if (eq(ctx.name, "xargs")) return xargs(ctx, state);
    return timed(ctx, state);
}
