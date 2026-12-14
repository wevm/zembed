//! Literal arguments and snapshots. Formats support strings and escapes, not numeric coercion.
const std = @import("std");
const c = @import("context.zig");
const Bytes = []const u8;
pub const names = [_]Bytes{ "cat", "echo", "env", "false", "printenv", "printf", "true" };

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    if (eq(name, "env")) return args.len == 0;
    if (eq(name, "printf")) {
        if (args.len == 0) return false;
        const fmt = args[0];
        var i: u32 = 0;
        while (i < fmt.len) : (i += 1) {
            const ch = fmt[i];
            if (ch != '%' and ch != '\\') continue;
            i += 1;
            if (i == fmt.len) return false;
            const valid: Bytes = if (ch == '%') "%s" else "nrt0\\";
            if (std.mem.findScalar(u8, valid, fmt[i]) == null) return false;
        }
    }
    if (eq(name, "cat") or eq(name, "printenv")) {
        for (args) |arg| if (arg.len > 1 and arg[0] == '-') return false;
    }
    if (eq(name, "echo") and args.len != 0 and eq(args[0], "-e")) return false;
    return true;
}

fn print(ctx: c.Context) c.Error!void {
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

fn lookup(entries: []const c.Entry, key: Bytes) c.Error!Bytes {
    for (entries) |entry| if (eq(entry.name, key)) return entry.value;
    return error.Denied;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    if (eq(name, "false")) return 1;
    if (eq(name, "true")) return 0;
    if (eq(name, "printf")) {
        try print(ctx);
    } else if (eq(name, "echo")) {
        const omit = ctx.args.len != 0 and eq(ctx.args[0], "-n");
        for (ctx.args[@intFromBool(omit)..], 0..) |arg, i| {
            if (i != 0) try ctx.out.writeByte(' ');
            try ctx.out.writeAll(arg);
        }
        if (!omit) try ctx.out.writeByte('\n');
    } else if (eq(name, "cat")) {
        var remaining = ctx.stdin;
        if (ctx.args.len == 0) try ctx.out.writeAll(remaining);
        for (ctx.args) |arg| {
            if (eq(arg, "-")) {
                try ctx.out.writeAll(remaining);
                remaining = "";
            } else try ctx.out.writeAll(try lookup(ctx.files, arg));
        }
    } else if (ctx.args.len == 0) {
        for (ctx.env) |entry| try ctx.out.print("{s}={s}\n", .{ entry.name, entry.value });
    } else {
        for (ctx.args) |arg| try ctx.out.print("{s}\n", .{try lookup(ctx.env, arg)});
    }
    return 0;
}
