//! Literal arguments and snapshots. Formats support strings and escapes, not numeric coercion.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const c = @import("context.zig");
const Bytes = []const u8;
pub const names = [_]Bytes{ "cat", "echo", "env", "false", "printenv", "printf", "sleep", "true" };

fn eq(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn echoFlags(args: c.Args) ?u32 {
    assert(args.len <= max_len);
    var count: u32 = 0;
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '-' or std.mem.findNone(u8, arg[1..], "neE") != null)
            break;
        if (std.mem.findNone(u8, arg[1..], "n") != null) return null;
        count += 1;
    }
    return count;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    // Only a zero duration needs no clock. The kernel owns positive waits.
    if (eq(name, "sleep")) return @import("duration.zig").parse(args) == 0;
    if (eq(name, "env")) return args.len == 0;
    if (eq(name, "printf")) {
        if (args.len == 0) return false;
        assert(args.len != 0);
        const fmt = args[0];
        var i: u32 = 0;
        while (i < fmt.len) : (i += 1) {
            const ch = fmt[i];
            if (ch != '%' and ch != '\\') continue;
            i += 1;
            if (i == fmt.len) return false;
            if (fmt[i] == '0' and i + 1 < fmt.len and std.ascii.isDigit(fmt[i + 1])) return false;
            const valid: Bytes = if (ch == '%') "%s" else "nrt0\\";
            if (std.mem.findScalar(u8, valid, fmt[i]) == null) return false;
        }
    }
    if (eq(name, "printenv")) return printenvOptions(args) != null;
    if (eq(name, "cat")) {
        for (args) |arg| if (arg.len > 1 and arg[0] == '-') return false;
    }
    if (eq(name, "echo")) return echoFlags(args) != null;
    return true;
}

fn print(ctx: c.Context) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    const fmt = ctx.args[0];
    var next: u32 = 1;
    while (true) {
        const start = next;
        var i: u32 = 0;
        while (i < fmt.len) : (i += 1) {
            if (fmt[i] == '%') {
                i += 1;
                if (fmt[i] == '%') {
                    try ctx.out.writeByte('%');
                } else if (next < ctx.args.len) {
                    try ctx.out.writeAll(ctx.args[next]);
                    next += 1;
                }
            } else if (fmt[i] == '\\') {
                i += 1;
                try ctx.out.writeByte(switch (fmt[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '0' => 0,
                    else => '\\',
                });
            } else try ctx.out.writeByte(fmt[i]);
        }
        if (next == start or next == ctx.args.len) break;
    }
}

/// Counts printenv's leading `-0` and `--null` options, which end each value with NUL.
fn printenvOptions(args: c.Args) ?u32 {
    assert(args.len <= max_len);
    var count: u32 = 0;
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '-') break;
        if (!eq(arg, "-0") and !eq(arg, "--null")) return null;
        count += 1;
    }
    assert(count <= args.len);
    return count;
}

/// Prints the exported variables, or the values of the names given. A missing name prints
/// nothing and makes the status 1, as GNU coreutils 9.7's printenv does.
fn printenv(ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(ctx.env.len <= max_len);
    const skip = printenvOptions(ctx.args) orelse return error.Unsupported;
    const end: u8 = if (skip > 0) 0 else '\n';
    const names_ = ctx.args[skip..];
    if (names_.len == 0) {
        for (ctx.env) |entry| try ctx.out.print("{s}={s}{c}", .{ entry.name, entry.value, end });
        return 0;
    }
    var status: u8 = 0;
    for (names_) |arg| {
        const value = lookup(ctx.env, arg) catch {
            status = 1;
            continue;
        };
        try ctx.out.print("{s}{c}", .{ value, end });
    }
    return status;
}

fn lookup(entries: []const c.Entry, key: Bytes) c.Error!Bytes {
    assert(entries.len <= max_len);
    assert(key.len <= max_len);
    for (entries) |entry| if (eq(entry.name, key)) return entry.value;
    return error.Denied;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(name.len <= max_len);
    if (eq(name, "false")) return 1;
    if (eq(name, "true") or eq(name, "sleep")) return 0;
    if (eq(name, "printf")) {
        try print(ctx);
    } else if (eq(name, "echo")) {
        const flags = echoFlags(ctx.args) orelse return error.Unsupported;
        for (ctx.args[flags..], 0..) |arg, i| {
            if (i != 0) try ctx.out.writeByte(' ');
            try ctx.out.writeAll(arg);
        }
        if (flags == 0) try ctx.out.writeByte('\n');
    } else if (eq(name, "cat")) {
        var remaining = ctx.stdin;
        if (ctx.args.len == 0) try ctx.out.writeAll(remaining);
        for (ctx.args) |arg| {
            if (eq(arg, "-")) {
                try ctx.out.writeAll(remaining);
                remaining = "";
            } else try ctx.out.writeAll(try lookup(ctx.files, arg));
        }
    } else return printenv(ctx);
    return 0;
}
