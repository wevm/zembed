//! Exact buffer edits, unlike the filesystem operations in nano 3bd6e6f9,
//! crates/patches/psh/crates/psh-utils/src/{cp,mv,rm,touch,tee,small,lines}.rs.
//! No clock or path resolution. Validate every destination before the first write.
const std = @import("std");
const c = @import("context.zig");
const assert = std.debug.assert;
const Bytes = []const u8;
pub const names = [_]Bytes{ "cp", "mv", "rm", "split", "sponge", "tee", "touch", "truncate" };

const Options = struct {
    paths: c.Args,
    count: u32 = 1000,
    bytes: bool = false,
    append: bool = false,
    force: bool = false,
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn parse(name: Bytes, args: c.Args) ?Options {
    var options: Options = .{ .paths = args };
    const first = if (args.len == 0) "" else args[0];
    if (eq(name, "truncate") or (eq(name, "split") and (eq(first, "-l") or eq(first, "-b")))) {
        if (args.len < 2 or args[1].len == 0) return null;
        if (eq(name, "truncate") and !eq(first, "-s")) return null;
        for (args[1]) |digit| if (!std.ascii.isDigit(digit)) return null;
        options.count = std.fmt.parseInt(u32, args[1], 10) catch return null;
        if (eq(name, "split") and options.count == 0) return null;
        options.bytes = eq(first, "-b");
        options.paths = args[2..];
    } else if (eq(name, "rm") and eq(first, "-f")) {
        options.force = true;
        options.paths = args[1..];
    } else if ((eq(name, "tee") or eq(name, "sponge")) and eq(first, "-a")) {
        options.append = true;
        options.paths = args[1..];
    }

    const paths = options.paths;
    for (paths, 0..) |path, i| {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return null;
        if (path[0] == '-' and !(eq(name, "split") and i == 0 and eq(path, "-"))) return null;
        if (!eq(name, "split")) {
            for (paths[0..i]) |prior| if (eq(path, prior)) return null;
        }
    }
    if (eq(name, "cp") or eq(name, "mv")) {
        if (paths.len != 2) return null;
    } else if (eq(name, "split")) {
        if (paths.len > 2) return null;
    } else if (eq(name, "sponge")) {
        if (paths.len > 1) return null;
    } else if (eq(name, "touch") or eq(name, "truncate") or eq(name, "rm")) {
        if (paths.len == 0 and !options.force) return null;
    } else if (!eq(name, "tee")) return null;
    return options;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    return parse(name, args) != null;
}

fn read(ctx: c.Context, path: Bytes) c.Error!Bytes {
    for (ctx.files) |file| if (eq(file.name, path)) return file.value;
    return error.Denied;
}

fn grant(ctx: c.Context, path: Bytes, suffix: Bytes) c.Error!c.Target {
    for (ctx.targets) |target| {
        if (!std.mem.startsWith(u8, target.name, path)) continue;
        if (!eq(target.name[path.len..], suffix)) continue;
        if ((target.length.* orelse 0) > target.buffer.len) return error.Limit;
        return target;
    }
    return error.Denied;
}

fn store(target: c.Target, data: Bytes, append: bool, commit: bool) c.Error!void {
    const start = if (append) target.length.* orelse 0 else 0;
    assert(start <= target.buffer.len);
    if (data.len > target.buffer.len - start) return error.Limit;
    if (data.len > std.math.maxInt(u32) - start) return error.Limit;
    if (!commit) return;
    const end: u32 = @intCast(start + data.len);
    assert(end >= start);
    @memcpy(target.buffer[start..end], data);
    target.length.* = end;
}

fn copy(ctx: c.Context, move: bool) c.Error!u8 {
    assert(ctx.args.len == 2);
    assert(!eq(ctx.args[0], ctx.args[1]));
    const data = try read(ctx, ctx.args[0]);
    const dest = try grant(ctx, ctx.args[1], "");
    const source = if (move) try grant(ctx, ctx.args[0], "") else null;
    if (source) |src| if (src.length.* == null) return 1;
    try store(dest, data, false, true);
    if (source) |src| src.length.* = null;
    return 0;
}

fn piece(data: Bytes, options: Options) Bytes {
    assert(data.len != 0);
    assert(options.count > 0);
    if (options.bytes) return data[0..@min(data.len, options.count)];
    var lines: u32 = 0;
    for (data, 0..) |byte, i| {
        if (byte != '\n') continue;
        lines += 1;
        if (lines == options.count) return data[0 .. i + 1];
    }
    return data;
}

fn split(ctx: c.Context, options: Options) c.Error!void {
    const paths = options.paths;
    const prefix = if (paths.len == 2) paths[1] else "x";
    const stdin = paths.len == 0 or eq(paths[0], "-");
    const input = if (stdin) ctx.stdin else try read(ctx, paths[0]);
    for ([_]bool{ false, true }) |commit| {
        var rest = input;
        var index: u32 = 0;
        while (rest.len != 0) : (index += 1) {
            if (index == 26 * 26) return error.Limit;
            const suffix = [_]u8{ @intCast('a' + index / 26), @intCast('a' + index % 26) };
            const target = try grant(ctx, prefix, &suffix);
            const chunk = piece(rest, options);
            assert(chunk.len > 0);
            assert(chunk.len <= rest.len);
            try store(target, chunk, false, commit);
            rest = rest[chunk.len..];
        }
    }
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    const options = parse(name, ctx.args) orelse return error.Unsupported;
    if (eq(name, "cp") or eq(name, "mv")) return copy(ctx, eq(name, "mv"));
    if (eq(name, "split")) {
        try split(ctx, options);
        return 0;
    }

    // Unique names and disjoint buffers keep the second pass infallible.
    const echo = eq(name, "tee") or (eq(name, "sponge") and options.paths.len == 0);
    for ([_]bool{ false, true }) |commit| {
        if (commit and echo) {
            if (ctx.stdin.len > ctx.out.buffer.len - ctx.out.end) return error.Limit;
            try ctx.out.writeAll(ctx.stdin);
            assert(ctx.out.end <= ctx.out.buffer.len);
        }
        for (options.paths) |path| {
            const target = try grant(ctx, path, "");
            const old = target.length.*;
            if (eq(name, "rm")) {
                if (old == null and !options.force) return 1;
                if (commit) target.length.* = null;
            } else if (eq(name, "touch")) {
                if (commit and old == null) target.length.* = 0;
            } else if (eq(name, "truncate")) {
                const size = options.count;
                if (size > target.buffer.len) return error.Limit;
                if (!commit) continue;
                const start = old orelse 0;
                if (start < size) @memset(target.buffer[start..size], 0);
                target.length.* = size;
            } else {
                if (!eq(name, "tee")) assert(eq(name, "sponge"));
                try store(target, ctx.stdin, options.append, commit);
            }
        }
    }
    return 0;
}
