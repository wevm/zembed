//! Stdin selectors for SH-011. Literal patterns replace regex engines. JSON uses a
//! bounded path and an explicit output stack. No expression can invoke another program.
const std = @import("std");
const c = @import("context.zig");
const assert = std.debug.assert;
const Bytes = []const u8;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const space = " \t\r\n";

const awk_names = [_]Bytes{ "awk", "gawk", "mawk", "nawk" };
const grep_names = [_]Bytes{ "grep", "egrep", "fgrep", "rg" };
pub const names = [_]Bytes{ "jq", "sed" } ++ awk_names ++ grep_names;

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn trim(s: Bytes) Bytes {
    return std.mem.trim(u8, s, space);
}

fn decimal(s: Bytes) ?u32 {
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseUnsigned(u32, s, 10) catch null;
}

fn literal(s: Bytes) bool {
    return std.mem.findAny(u8, s, "^$.[](){}*+?|\\\n") == null;
}

const Plan = union(enum) { jq: Filter, grep: Search, sed: Edit, awk: Print };

fn parse(name: Bytes, args: c.Args) ?Plan {
    if (args.len > 32) return null;
    for (args) |arg| if (arg.len > 4096) return null;
    if (eq(name, "jq")) return .{ .jq = Filter.parseArgs(args) orelse return null };
    if (eq(name, "sed")) return .{ .sed = Edit.parseArgs(args) orelse return null };
    for (awk_names) |alias| {
        if (eq(alias, name)) return .{ .awk = Print.parseArgs(args) orelse return null };
    }
    for (grep_names) |alias| {
        if (eq(alias, name)) return .{ .grep = Search.parseArgs(name, args) orelse return null };
    }
    return null;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    return parse(name, args) != null;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    const plan = parse(name, ctx.args) orelse return error.Unsupported;
    if (ctx.stdin.len > 16 << 20) return error.Limit;
    return switch (plan) {
        .jq => |filter| filter.apply(ctx),
        .sed => |edit| edit.apply(ctx),
        .awk => |print| print.apply(ctx),
        .grep => |search| search.apply(ctx),
    };
}

const Lines = struct {
    rest: Bytes,
    nr: u32 = 0,
    terminated: bool = false,

    fn next(self: *Lines) ?Bytes {
        const bytes = self.rest;
        if (bytes.len == 0) return null;
        const n = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
        self.terminated = n < bytes.len;
        self.rest = bytes[n + @as(u32, @intFromBool(self.terminated)) ..];
        self.nr += 1;
        assert(self.rest.len < bytes.len);
        assert(self.nr <= 16 << 20);
        return bytes[0..n];
    }
};

const Search = struct {
    pattern: Bytes = "",
    rg: bool,
    fold: bool = false,
    invert: bool = false,
    exact: bool = false,
    number: bool = false,
    quiet: bool = false,
    count: bool = false,
    only: bool = false,
    text: bool = false,

    fn parseArgs(name: Bytes, args: c.Args) ?Search {
        var s = Search{ .rg = eq(name, "rg") };
        var fixed = eq(name, "fgrep");
        var extended = eq(name, "egrep");
        var i: u32 = 0;
        while (i < args.len) {
            const arg = args[i];
            if (arg.len < 2 or arg[0] != '-') break;
            i += 1;
            if (eq(arg, "--") or eq(arg, "-e")) break;
            for (arg[1..]) |flag| switch (flag) {
                'a' => s.text = true,
                'i' => s.fold = true,
                'v' => s.invert = true,
                'x' => s.exact = true,
                'n' => s.number = true,
                'q' => s.quiet = true,
                'c' => s.count = true,
                'o' => s.only = true,
                'F' => fixed = true,
                'E' => extended = true,
                else => return null,
            };
        }
        if (extended and (s.rg or fixed)) return null;
        if (args.len != i + 1) return null;
        s.pattern = args[i];
        if (s.pattern.len > 256 or std.mem.findScalar(u8, s.pattern, '\n') != null) return null;
        if (!fixed and !literal(s.pattern)) return null;
        if (s.only and (s.invert or s.count or s.pattern.len == 0)) return null;
        return s;
    }

    fn find(self: Search, line: Bytes) ?u32 {
        if (self.exact and self.pattern.len != line.len) return null;
        const at = if (self.fold)
            std.ascii.findIgnoreCase(line, self.pattern)
        else
            std.mem.find(u8, line, self.pattern);
        return @intCast(at orelse return null);
    }

    fn apply(self: Search, ctx: c.Context) c.Error!u8 {
        if (!self.text and std.mem.findScalar(u8, ctx.stdin, 0) != null) return error.Unsupported;
        var lines = Lines{ .rest = ctx.stdin };
        var count: u32 = 0;
        while (lines.next()) |line| {
            var at = self.find(line);
            if ((at != null) == self.invert) continue;
            if (self.quiet) return 0;
            count += 1;
            assert(count <= lines.nr);
            if (self.count) continue;
            var rest = line;
            while (true) {
                if (self.number) try ctx.out.print("{d}:", .{lines.nr});
                if (!self.only) {
                    try ctx.out.writeAll(line);
                    try ctx.out.writeByte('\n');
                    break;
                }
                assert(self.pattern.len > 0);
                const end = at.? + self.pattern.len;
                try ctx.out.writeAll(rest[at.?..end]);
                try ctx.out.writeByte('\n');
                rest = rest[end..];
                at = self.find(rest);
                if (at == null) break;
            }
        }
        if (self.count and (!self.rg or count > 0)) try ctx.out.print("{d}\n", .{count});
        return @intFromBool(count == 0);
    }
};

const Edit = struct {
    silent: bool = false,
    first: u32 = 1,
    last: u32 = std.math.maxInt(u32),
    final: bool = false,
    pattern: Bytes = "",
    action: u8,
    replacement: Bytes = "",
    global: bool = false,

    fn parseArgs(args: c.Args) ?Edit {
        var rest = args;
        const silent = rest.len > 0 and eq(rest[0], "-n");
        if (silent) rest = rest[1..];
        if (rest.len == 2 and eq(rest[0], "-e")) rest = rest[1..];
        if (rest.len != 1) return null;
        const script = trim(rest[0]);
        if (script.len == 0) return null;
        var edit = Edit{ .silent = silent, .action = script[script.len - 1] };
        if (script[0] == 's') {
            if (script.len < 5 or std.mem.findScalar(u8, "/#|:@,", script[1]) == null) return null;
            var parts = std.mem.splitScalar(u8, script[2..], script[1]);
            edit.action = 's';
            edit.pattern = parts.first();
            edit.replacement = parts.next() orelse return null;
            const flags = parts.next() orelse return null;
            edit.global = eq(flags, "g");
            if (!edit.global and flags.len != 0) return null;
            if (parts.next() != null or edit.pattern.len == 0) return null;
            if (!literal(edit.pattern)) return null;
            if (std.mem.findAny(u8, edit.replacement, "&\\\n") != null) return null;
            return edit;
        }
        if (edit.action != 'p' and edit.action != 'd') return null;
        const addr = trim(script[0 .. script.len - 1]);
        if (addr.len == 0) return edit;
        if (eq(addr, "$")) {
            edit.final = true;
        } else if (addr.len >= 3 and addr[0] == '/' and addr[addr.len - 1] == '/') {
            edit.pattern = addr[1 .. addr.len - 1];
            if (!literal(edit.pattern)) return null;
            if (std.mem.findScalar(u8, edit.pattern, '/') != null) return null;
        } else {
            var range = std.mem.splitScalar(u8, addr, ',');
            edit.first = decimal(range.first()) orelse return null;
            if (edit.first == 0) return null;
            if (range.next()) |end| {
                if (!eq(end, "$")) edit.last = @max(edit.first, decimal(end) orelse return null);
                if (range.next() != null) return null;
            } else edit.last = edit.first;
        }
        return edit;
    }

    fn apply(self: Edit, ctx: c.Context) c.Error!u8 {
        var lines = Lines{ .rest = ctx.stdin };
        while (lines.next()) |line| {
            const hit = lines.nr >= self.first and lines.nr <= self.last and
                (!self.final or lines.rest.len == 0) and
                (self.action == 's' or std.mem.find(u8, line, self.pattern) != null);
            if (hit and self.action == 'd') continue;
            if (hit and self.action == 'p') {
                try ctx.out.writeAll(line);
                if (lines.terminated or !self.silent) try ctx.out.writeByte('\n');
            }
            if (self.silent) continue;
            var rest = line;
            if (hit and self.action == 's') {
                assert(self.pattern.len != 0);
                while (std.mem.find(u8, rest, self.pattern)) |i| {
                    try ctx.out.writeAll(rest[0..i]);
                    try ctx.out.writeAll(self.replacement);
                    rest = rest[i + self.pattern.len ..];
                    if (!self.global) break;
                }
            }
            assert(rest.len <= line.len);
            try ctx.out.writeAll(rest);
            if (lines.terminated) try ctx.out.writeByte('\n');
        }
        return 0;
    }
};

const Print = struct {
    const Column = union(enum) { nr, nf, last, field: u32 };
    separator: u8 = ' ',
    columns: [16]Column = undefined,
    len: u8 = 0,
    pattern: Bytes = "",
    end: bool = false,

    fn parseArgs(args: c.Args) ?Print {
        if (args.len == 0) return null;
        var p = Print{};
        if (args.len == 2 and args[0].len == 3 and std.mem.startsWith(u8, args[0], "-F")) {
            p.separator = args[0][2];
        } else if (args.len == 3 and eq(args[0], "-F") and args[1].len == 1) {
            p.separator = args[1][0];
        } else if (args.len != 1) return null;
        if (p.separator >= 128 or p.separator == '\\') return null;
        const script = trim(args[args.len - 1]);
        const start = std.mem.findScalar(u8, script, '{') orelse return null;
        if (script[script.len - 1] != '}') return null;
        const condition = trim(script[0..start]);
        if (eq(condition, "END")) {
            p.end = true;
        } else if (condition.len > 0) {
            if (condition.len < 3 or condition[0] != '/') return null;
            if (condition[condition.len - 1] != '/') return null;
            p.pattern = condition[1 .. condition.len - 1];
            if (!literal(p.pattern) or std.mem.findScalar(u8, p.pattern, '/') != null) return null;
        }
        const body = trim(script[start + 1 .. script.len - 1]);
        if (!std.mem.startsWith(u8, body, "print")) return null;
        if (body.len > 5 and std.mem.findScalar(u8, " \t$;", body[5]) == null) return null;
        var list = trim(body[5..]);
        if (list.len > 0 and list[list.len - 1] == ';') list = trim(list[0 .. list.len - 1]);
        if (p.end and !eq(list, "NR")) return null;
        if (list.len == 0) list = "$0";
        var items = std.mem.splitScalar(u8, list, ',');
        while (items.next()) |item| {
            if (p.len == p.columns.len) return null;
            const key = trim(item);
            if (eq(key, "NR")) {
                p.columns[p.len] = .nr;
            } else if (eq(key, "NF")) {
                p.columns[p.len] = .nf;
            } else if (eq(key, "$NF")) {
                p.columns[p.len] = .last;
            } else if (key.len > 1 and key[0] == '$') {
                p.columns[p.len] = .{ .field = decimal(key[1..]) orelse return null };
            } else return null;
            p.len += 1;
        }
        return p;
    }

    fn apply(self: Print, ctx: c.Context) c.Error!u8 {
        var lines = Lines{ .rest = ctx.stdin };
        assert(self.len != 0);
        const cols = self.columns[0..self.len];
        while (lines.next()) |line| {
            if (self.end or std.mem.find(u8, line, self.pattern) == null) continue;
            var fields: [16]Bytes = @splat("");
            var last = line;
            var nf: u32 = 0;
            const sep: Bytes = if (self.separator == ' ') " \t" else &.{self.separator};
            var parts = std.mem.splitAny(u8, line, sep);
            while (parts.next()) |field| {
                if (line.len == 0 or (self.separator == ' ' and field.len == 0)) continue;
                nf += 1;
                last = field;
                for (cols, 0..) |col, i| {
                    if (col == .field and col.field == nf) fields[i] = field;
                }
            }
            assert(nf <= line.len + 1);
            for (cols, 0..) |col, i| {
                if (i != 0) try ctx.out.writeByte(' ');
                switch (col) {
                    .nr => try ctx.out.print("{d}", .{lines.nr}),
                    .nf => try ctx.out.print("{d}", .{nf}),
                    .last => try ctx.out.writeAll(last),
                    .field => |n| try ctx.out.writeAll(if (n == 0) line else fields[i]),
                }
            }
            try ctx.out.writeByte('\n');
        }
        if (self.end) try ctx.out.print("{d}\n", .{lines.nr});
        return 0;
    }
};

const Filter = struct {
    const Step = union(enum) { key: Bytes, index: u32, each };
    steps: [16]Step = undefined,
    len: u8 = 0,
    compact: bool = false,
    raw: bool = false,
    exit: bool = false,
    length: bool = false,

    fn parseArgs(args: c.Args) ?Filter {
        var f = Filter{};
        var rest: Bytes = ".";
        for (args, 0..) |arg, i| {
            if (arg.len < 2 or arg[0] != '-') {
                if (i + 1 != args.len) return null;
                rest = trim(arg);
                break;
            }
            for (arg[1..]) |flag| switch (flag) {
                'r' => f.raw = true,
                'c' => f.compact = true,
                'e' => f.exit = true,
                else => return null,
            };
        }
        var each = false;
        while (true) {
            if (eq(rest, "length")) {
                f.length = true;
                return f;
            }
            if (rest.len == 0 or rest[0] != '.') return null;
            var first = true;
            rest = rest[1..];
            while (rest.len > 0 and !std.ascii.isWhitespace(rest[0]) and rest[0] != '|') {
                if (f.len == f.steps.len) return null;
                if (rest[0] == '[') {
                    const end = std.mem.findScalar(u8, rest, ']') orelse return null;
                    if (end == 1) {
                        if (each) return null;
                        each = true;
                        f.steps[f.len] = .each;
                    } else {
                        f.steps[f.len] = .{ .index = decimal(rest[1..end]) orelse return null };
                    }
                    rest = rest[end + 1 ..];
                } else {
                    if (!first) {
                        if (rest[0] != '.') return null;
                        rest = rest[1..];
                    }
                    if (rest.len == 0 or !ident(rest[0])) return null;
                    var n: u32 = 1;
                    while (n < rest.len and (ident(rest[n]) or std.ascii.isDigit(rest[n]))) n += 1;
                    f.steps[f.len] = .{ .key = rest[0..n] };
                    rest = rest[n..];
                }
                f.len += 1;
                first = false;
            }
            rest = trim(rest);
            if (rest.len == 0) return f;
            if (rest[0] != '|') return null;
            rest = trim(rest[1..]);
        }
    }

    fn ident(ch: u8) bool {
        return std.ascii.isAlphabetic(ch) or ch == '_';
    }

    fn apply(self: Filter, ctx: c.Context) c.Error!u8 {
        var input = trim(ctx.stdin);
        var status: u8 = 4;
        var arena = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena.deinit();
        while (input.len != 0) {
            const alloc = arena.allocator();
            var scanner = std.json.Scanner.initCompleteInput(alloc, input);
            const root = Value.jsonParse(alloc, &scanner, .{
                .max_value_len = input.len,
                .duplicate_field_behavior = .use_last,
                .parse_numbers = false,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try ctx.err.writeAll("jq: parse error: invalid JSON\n");
                    return 5;
                },
            };
            assert(scanner.cursor > 0);
            assert(scanner.cursor <= input.len);
            input = std.mem.trimStart(u8, input[scanner.cursor..], space);
            if (!try self.select(root, ctx.out, &status)) {
                try ctx.err.writeAll("jq: error: incompatible value\n");
                return 5;
            }
            _ = arena.reset(.retain_capacity);
        }
        return if (self.exit) status else 0;
    }

    fn select(self: Filter, root: Value, out: *Writer, status: *u8) c.Error!bool {
        var values: []const Value = &.{root};
        var start: u8 = 0;
        for (self.steps[0..self.len], 0..) |step, i| {
            if (step != .each) continue;
            const container = lookup(root, self.steps[0..i]) orelse return false;
            values = children(container) orelse return false;
            start = @intCast(i + 1);
            break;
        }
        assert(start <= self.len);
        for (values) |item| {
            const v = lookup(item, self.steps[start..self.len]) orelse return false;
            if (self.length) {
                const n = switch (v) {
                    .null => 0,
                    .string => |s| std.unicode.utf8CountCodepoints(s) catch return false,
                    .array, .object => children(v).?.len,
                    .number_string => |s| {
                        try out.print("{s}\n", .{if (s[0] == '-') s[1..] else s});
                        status.* = 0;
                        continue;
                    },
                    else => return false,
                };
                try out.print("{d}", .{n});
            } else if (self.raw and v == .string) {
                try out.writeAll(v.string);
            } else try render(out, v, self.compact);
            try out.writeByte('\n');
            status.* = @intFromBool(!self.length and (v == .null or (v == .bool and !v.bool)));
        }
        return true;
    }

    fn lookup(root: Value, steps: []const Step) ?Value {
        var v = root;
        for (steps) |step| {
            if (v == .null) break;
            switch (step) {
                .key => |key| {
                    if (v != .object) return null;
                    v = v.object.get(key) orelse .null;
                },
                .index => |i| {
                    if (v != .array) return null;
                    const list = v.array.items;
                    v = if (i < list.len) list[i] else .null;
                },
                .each => unreachable,
            }
        }
        return v;
    }
};

fn children(v: Value) ?[]const Value {
    return switch (v) {
        .array => v.array.items,
        .object => v.object.values(),
        else => null,
    };
}

fn render(out: *Writer, root: Value, compact: bool) c.Error!void {
    const Frame = struct { container: Value, next: u32 = 0 };
    var stack: [64]Frame = undefined;
    var depth: u8 = 0;
    var v = root;
    while (true) {
        switch (v) {
            .null => try out.writeAll("null"),
            .bool => |b| try out.writeAll(if (b) "true" else "false"),
            .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, out),
            .number_string => |s| try out.writeAll(s),
            .integer, .float => unreachable,
            .array, .object => {
                if (depth == stack.len) return error.Limit;
                stack[depth] = .{ .container = v };
                depth += 1;
                try out.writeByte(if (v == .object) '{' else '[');
            },
        }
        while (depth > 0) {
            const frame = &stack[depth - 1];
            const items = children(frame.container).?;
            const i = frame.next;
            assert(i <= items.len);
            const done = i == items.len;
            if (done) depth -= 1;
            if (!done and i != 0) try out.writeByte(',');
            if (!compact and items.len != 0) {
                try out.writeByte('\n');
                try out.splatByteAll(' ', depth * 2);
            }
            if (done) {
                try out.writeByte(if (frame.container == .object) '}' else ']');
                continue;
            }
            if (frame.container == .object) {
                const key = frame.container.object.keys()[i];
                try std.json.Stringify.encodeJsonString(key, .{}, out);
                try out.writeAll(if (compact) ":" else ": ");
            }
            v = items[i];
            frame.next += 1;
            break;
        } else return;
    }
}
