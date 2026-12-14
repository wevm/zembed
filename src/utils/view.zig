//! SH-016. Exact host files and comparison stdin, unlike psh-utils at nano 3bd6e6f.
//! GNU cmp compares stdin with itself without consuming it twice, unlike psh.
//! GNU coreutils 9.7, findutils 4.10 and diffutils 3.10 in the C locale define output.
const std = @import("std");
const c = @import("context.zig");
const Bytes = []const u8;
const mem = std.mem;
const max_bytes = 16 << 20;
const max_args = 128;

pub const names = [_]Bytes{ "cmp", "comm", "diff", "du", "find", "join", "ls", "stat" };

fn eq(a: Bytes, b: Bytes) bool {
    return mem.eql(u8, a, b);
}

fn validPath(path: Bytes) bool {
    if (path.len == 0 or path[0] == '-' or mem.findScalar(u8, path, 0) != null) return false;
    const private = mem.startsWith(u8, path, "/work/") or mem.startsWith(u8, path, "/tmp/");
    var parts = mem.splitScalar(u8, if (private) path[1..] else path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..")) return false;
    }
    return true;
}

fn validFormat(fmt: Bytes) bool {
    var escape = false;
    for (fmt) |ch| {
        if (ch == 0) return false;
        if (escape and ch != '%' and ch != 'n' and ch != 's') return false;
        escape = !escape and ch == '%';
    }
    return !escape;
}

/// Return the exact file keys borrowed from the argument list, without resolving authority.
pub fn operands(name: Bytes, args: c.Args) ?c.Args {
    if (args.len == 0 or args.len > max_args) return null;
    for (args) |arg| if (arg.len > 4096) return null;
    const opt = args[0];
    var paths = args;
    if (eq(name, "ls")) {
        if (eq(opt, "-1") or eq(opt, "-r")) paths = args[1..];
    } else if (eq(name, "find")) {
        const last = args[args.len - 1];
        if (eq(last, "-print") or eq(last, "-print0")) paths = args[0 .. args.len - 1];
        for (paths) |path| if (eq(path, "!") or eq(path, "(") or eq(path, ")")) return null;
    } else if (eq(name, "stat")) {
        if (!eq(opt, "-c") or args.len < 3 or !validFormat(args[1])) return null;
        paths = args[2..];
    } else if (eq(name, "du")) {
        if (!eq(opt, "-b") and !eq(opt, "--bytes")) return null;
        paths = args[1..];
    } else {
        if (eq(name, "diff")) {
            if (eq(opt, "-q") or eq(opt, "--brief")) {
                paths = args[1..];
            } else if (args.len != 2 or !eq(args[0], args[1])) {
                // Only identical operands guarantee that normal diff needs no edit script.
                return null;
            }
        } else if (eq(name, "cmp")) {
            if (eq(opt, "-s") or eq(opt, "--silent")) paths = args[1..];
        } else if (eq(name, "comm")) {
            if (opt.len > 1 and opt[0] == '-') {
                if (opt.len > 4 or mem.findNone(u8, opt[1..], "123") != null) return null;
                paths = args[1..];
            }
        } else if (!eq(name, "join")) return null;
        if (paths.len != 2 and !(eq(name, "cmp") and paths.len == 1)) return null;
    }
    if (paths.len == 0) return null;
    for (paths) |path| {
        if (eq(path, "-") and (eq(name, "cmp") or eq(name, "diff"))) continue;
        if (!validPath(path)) return null;
    }
    return paths;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    return operands(name, args) != null;
}

fn less(_: void, a: Bytes, b: Bytes) bool {
    return mem.order(u8, a, b) == .lt;
}

fn stat(out: *std.Io.Writer, fmt: Bytes, entry: c.Entry) c.Error!void {
    var escape = false;
    for (fmt) |ch| {
        if (escape) {
            switch (ch) {
                'n' => try out.writeAll(entry.name),
                's' => try out.print("{d}", .{entry.value.len}),
                '%' => try out.writeByte('%'),
                else => unreachable,
            }
            escape = false;
        } else if (ch == '%') {
            escape = true;
        } else try out.writeByte(ch);
    }
    std.debug.assert(!escape);
    try out.writeByte('\n');
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    const explicit = operands(name, ctx.args) orelse return error.Unsupported;
    const implicit = [2]Bytes{ explicit[0], "-" };
    const paths = if (eq(name, "cmp") and explicit.len == 1) &implicit else explicit;
    if (ctx.files.len > 4096) return error.Limit;
    var keys: [max_args]Bytes = undefined;
    var values: [max_args]Bytes = undefined;
    const files = keys[0..paths.len];
    @memcpy(files, paths);
    if (eq(name, "ls")) {
        mem.sort(Bytes, files, {}, less);
        if (eq(ctx.args[0], "-r")) mem.reverse(Bytes, files);
    }
    // Resolve all operands before the first write. Duplicate keys follow cat's first match.
    var budget: u32 = max_bytes;
    for (files, 0..) |path, i| {
        if (eq(path, "-")) {
            values[i] = ctx.stdin;
            continue;
        }
        for (ctx.files) |entry| {
            if (entry.name.len != path.len) continue;
            if (path.len > budget) return error.Limit;
            budget -= @intCast(path.len);
            if (eq(path, entry.name)) {
                values[i] = entry.value;
                break;
            }
        } else return error.Denied;
    }
    const last = ctx.args[ctx.args.len - 1];
    emit: for (files, 0..) |path, i| {
        const bytes = values[i];
        if (eq(name, "stat")) {
            try stat(ctx.out, ctx.args[1], .{ .name = path, .value = bytes });
        } else if (eq(name, "du")) {
            // Only exact repeated keys establish identity without inode metadata.
            for (files[0..i]) |prior| if (eq(prior, path)) continue :emit;
            try ctx.out.print("{d}\t{s}\n", .{ bytes.len, path });
        } else if (eq(name, "ls") or eq(name, "find")) {
            try ctx.out.writeAll(path);
            try ctx.out.writeByte(if (eq(last, "-print0")) 0 else '\n');
        } else {
            std.debug.assert(files.len == 2);
            std.debug.assert(i == 0);
            const pair = [2]Bytes{ bytes, values[1] };
            for (pair) |input| if (input.len > max_bytes) return error.Limit;
            if (eq(name, "comm") or eq(name, "join")) return merge(ctx, pair, eq(name, "join"));
            const brief = eq(name, "diff");
            if (!brief and ctx.args.len > explicit.len) return @intFromBool(!eq(bytes, values[1]));
            return compare(ctx, pair, files, brief);
        }
    }
    return 0;
}

fn compare(ctx: c.Context, pair: [2]Bytes, paths: c.Args, brief: bool) c.Error!u8 {
    const a, const b = pair;
    std.debug.assert(paths.len == 2);
    const offset = mem.findDiff(u8, a, b) orelse return 0;
    if (brief) {
        try ctx.out.print("Files {s} and {s} differ\n", .{ paths[0], paths[1] });
    } else {
        const lines = mem.countScalar(u8, a[0..offset], '\n');
        if (offset < @min(a.len, b.len)) {
            try ctx.out.print("{s} {s} differ: char {d}, line {d}\n", .{
                paths[0], paths[1], offset + 1, lines + 1,
            });
        } else {
            const short = paths[@intFromBool(b.len < a.len)];
            try ctx.err.print("cmp: EOF on {s}", .{short});
            if (offset == 0) {
                try ctx.err.writeAll(" which is empty\n");
            } else if (a[offset - 1] == '\n') {
                try ctx.err.print(" after byte {d}, line {d}\n", .{ offset, lines });
            } else try ctx.err.print(" after byte {d}, in line {d}\n", .{ offset, lines + 1 });
        }
    }
    return 1;
}

const Rows = struct {
    rest: Bytes,
    line: Bytes = "",
    key: Bytes = "",
    join: bool,

    fn next(self: *Rows) bool {
        const input = self.rest;
        if (input.len == 0) return false;
        const end = mem.findScalar(u8, input, '\n') orelse input.len;
        self.line = input[0..end];
        self.rest = input[@min(input.len, end + 1)..];
        var fields = mem.tokenizeAny(u8, self.line, " \t");
        self.key = if (self.join) fields.next() orelse "" else self.line;
        std.debug.assert(self.rest.len < input.len);
        std.debug.assert(self.key.len <= self.line.len);
        return true;
    }

    fn sorted(self: Rows) bool {
        var cursor = self;
        var previous: Bytes = "";
        while (cursor.next()) {
            if (less({}, cursor.key, previous)) return false;
            previous = cursor.key;
        }
        return true;
    }
};

fn merge(ctx: c.Context, pair: [2]Bytes, join: bool) c.Error!u8 {
    var left = Rows{ .rest = pair[0], .join = join };
    var right = Rows{ .rest = pair[1], .join = join };
    if (!left.sorted() or !right.sorted()) return error.Unsupported;
    const hide = if (ctx.args.len == 3) ctx.args[0] else "";
    var a = left.next();
    var b = right.next();
    var budget: u32 = 64 << 20;
    while (a or b) {
        const order = if (!a) .gt else if (!b) .lt else mem.order(u8, left.key, right.key);
        if (join and order == .eq) {
            // Replay only the equal right group for each additional equal left key.
            const start = right;
            while (true) {
                const cost = left.line.len + right.line.len + 1;
                if (cost > budget) return error.Limit;
                budget -= @intCast(cost);
                try ctx.out.writeAll(left.key);
                for ([_]Bytes{ left.line, right.line }) |line| {
                    var fields = mem.tokenizeAny(u8, line, " \t");
                    _ = fields.next();
                    while (fields.next()) |field| {
                        try ctx.out.writeByte(' ');
                        try ctx.out.writeAll(field);
                    }
                }
                try ctx.out.writeByte('\n');
                b = right.next();
                if (!b) break;
                if (!eq(left.key, right.key)) {
                    // Repeated left keys also repeat this lookahead, even for a large row.
                    if (right.line.len > budget) return error.Limit;
                    budget -= @intCast(right.line.len);
                    break;
                }
            }
            a = left.next();
            if (a and eq(left.key, start.key)) {
                right = start;
                b = true;
            }
            continue;
        }
        if (!join) {
            const column: u8 = switch (order) {
                .lt => '1',
                .gt => '2',
                .eq => '3',
            };
            if (mem.findScalar(u8, hide, column) == null) {
                for ("12") |prior| {
                    if (prior < column and mem.findScalar(u8, hide, prior) == null)
                        try ctx.out.writeByte('\t');
                }
                try ctx.out.writeAll(if (order == .gt) right.line else left.line);
                try ctx.out.writeByte('\n');
            }
        }
        if (order != .gt) a = left.next();
        if (order != .lt) b = right.next();
    }
    return 0;
}
