//! Stdin selectors for SH-011. Search uses bounded byte patterns. JSON uses a
//! bounded path and an explicit output stack. No expression can invoke another program.
const std = @import("std");
const c = @import("context.zig");
const Pattern = @import("pattern.zig").Pattern;
const Match = @import("pattern.zig").Match;
const wordByte = @import("pattern.zig").isWord;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Bytes = []const u8;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const space = " \t\r\n";

const awk_names = [_]Bytes{ "awk", "gawk", "mawk", "nawk" };
const grep_names = [_]Bytes{ "grep", "egrep", "fgrep", "rg" };
pub const names = [_]Bytes{ "jq", "sed" } ++ awk_names ++ grep_names;

fn eq(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn trim(s: Bytes) Bytes {
    assert(s.len <= max_len);
    const result = std.mem.trim(u8, s, space);
    assert(result.len <= s.len);
    return result;
}

fn decimal(s: Bytes) ?u32 {
    assert(s.len <= max_len);
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseUnsigned(u32, s, 10) catch null;
}

fn literal(s: Bytes) bool {
    assert(s.len <= max_len);
    return std.mem.findAny(u8, s, "^$.[](){}*+?|\\\n") == null;
}

// Dispatch before parsing so Wasm compiles only the selected grammar and evaluator.
const Selector = struct {
    check: *const fn (Bytes, c.Args) ?Input,
    run: *const fn (Bytes, c.Context) c.Error!u8,

    const Input = enum { stream, file_allowed };

    fn from(comptime T: type) Selector {
        const Impl = struct {
            fn parse(name: Bytes, args: c.Args) ?T {
                assert(args.len <= max_len);
                assert(name.len <= max_len);
                if (T == Search) return T.parseArgs(name, args);
                return T.parseArgs(args);
            }

            fn check(name: Bytes, args: c.Args) ?Input {
                assert(args.len <= max_len);
                assert(name.len <= max_len);
                const plan = parse(name, args) orelse return null;
                // A lone jq operand is a program, even when its syntax is unsupported.
                if (T == Filter and (!plan.program or plan.null_input)) return .stream;
                if ((T == Filter or T == Edit) and eq(args[args.len - 1], "-")) return .stream;
                return .file_allowed;
            }

            fn execute(name: Bytes, ctx: c.Context) c.Error!u8 {
                assert(ctx.args.len <= max_len);
                assert(name.len <= max_len);
                const plan = parse(name, ctx.args) orelse return error.Unsupported;
                if (ctx.stdin.len > 16 << 20) return error.Limit;
                return plan.apply(ctx);
            }
        };
        return .{ .check = Impl.check, .run = Impl.execute };
    }
};

fn selector(name: Bytes, args: c.Args) ?Selector {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    if (args.len > 32) return null;
    for (args) |arg| if (arg.len > 4096) return null;
    if (eq(name, "jq")) return Selector.from(Filter);
    if (eq(name, "sed")) return Selector.from(Edit);
    for (awk_names) |alias| if (eq(alias, name)) return Selector.from(Print);
    for (grep_names) |alias| if (eq(alias, name)) return Selector.from(Search);
    return null;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    const s = selector(name, args) orelse return false;
    return s.check(name, args) != null;
}

pub fn acceptsFile(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    const s = selector(name, args) orelse return false;
    return s.check(name, args) == .file_allowed;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(name.len <= max_len);
    const s = selector(name, ctx.args) orelse return error.Unsupported;
    return s.run(name, ctx);
}

const Lines = struct {
    rest: Bytes,
    nr: u32 = 0,
    terminated: bool = false,

    fn next(self: *Lines) ?Bytes {
        const bytes = self.rest;
        if (bytes.len == 0) return null;
        assert(bytes.len != 0);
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
    word: bool = false,
    limit: u32 = std.math.maxInt(u32),
    regex: bool = false,
    extended: bool = false,

    fn parseArgs(name: Bytes, args: c.Args) ?Search {
        assert(args.len <= max_len);
        assert(name.len <= max_len);
        var s = Search{ .rg = eq(name, "rg") };
        var fixed = eq(name, "fgrep");
        var extended = eq(name, "egrep");
        var i: u32 = 0;
        while (i < args.len) {
            const arg = args[i];
            if (arg.len < 2 or arg[0] != '-') break;
            i += 1;
            if (eq(arg, "--") or eq(arg, "-e")) break;
            for (arg[1..], 2..) |flag, next| switch (flag) {
                'a' => s.text = true,
                'i' => s.fold = true,
                'v' => s.invert = true,
                'w' => s.word = true,
                'm' => {
                    if (next < arg.len) {
                        s.limit = decimal(arg[next..]) orelse return null;
                    } else {
                        if (i == args.len) return null;
                        assert(i != args.len);
                        s.limit = decimal(args[i]) orelse return null;
                        i += 1;
                    }
                    break;
                },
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
        s.extended = extended or s.rg;
        s.regex = !fixed and !literal(s.pattern);
        if (s.regex) {
            var compiled: Pattern = undefined;
            if (!compiled.compile(s.pattern, s.extended, s.fold)) return null;
        }
        if (s.only and (s.invert or s.count or s.pattern.len == 0)) return null;
        return s;
    }

    fn find(self: Search, line: Bytes, from: u32) ?Match {
        assert(line.len <= max_len);
        if (self.exact and self.pattern.len != line.len) return null;
        var pos = from;
        while (pos <= line.len) {
            const rest = line[pos..];
            assert(rest.len <= line.len);
            const hit = if (self.fold)
                std.ascii.findIgnoreCase(rest, self.pattern)
            else
                std.mem.find(u8, rest, self.pattern);
            const start = pos + @as(u32, @intCast(hit orelse return null));
            const end: u32 = @intCast(start + self.pattern.len);
            if (!self.word or ((start == 0 or !wordByte(line[start - 1])) and
                (end == line.len or !wordByte(line[end])))) return .{ .start = start, .end = end };
            pos = start + 1;
        }
        return null;
    }

    fn apply(self: Search, ctx: c.Context) c.Error!u8 {
        assert(ctx.args.len <= max_len);
        if (self.limit == 0) return 1;
        assert(self.limit != 0);
        if (!self.text and std.mem.findScalar(u8, ctx.stdin, 0) != null) return error.Unsupported;
        var compiled: Pattern = undefined;
        if (self.regex and !compiled.compile(self.pattern, self.extended, self.fold))
            return error.Unsupported;
        var fuel: u32 = 64 << 20;
        var lines = Lines{ .rest = ctx.stdin };
        var count: u32 = 0;
        while (lines.next()) |line| {
            if (count == self.limit) break;
            const hit = if (self.regex)
                compiled.matches(line, self.exact, self.word)
            else
                self.find(line, 0) != null;
            if (hit == self.invert) continue;
            if (self.quiet) return 0;
            count += 1;
            assert(count <= lines.nr);
            if (self.count) continue;
            if (!self.only) {
                if (self.number) try ctx.out.print("{d}:", .{lines.nr});
                try ctx.out.writeAll(line);
                try ctx.out.writeByte('\n');
                continue;
            }
            var from: u32 = 0;
            while (from < line.len) {
                const next = if (self.regex)
                    try compiled.find(line, from, self.exact, self.word, &fuel)
                else
                    self.find(line, from);
                const m = next orelse break;
                from = @max(m.end, m.start + 1);
                if (m.start == m.end) continue;
                if (self.number) try ctx.out.print("{d}:", .{lines.nr});
                try ctx.out.writeAll(line[m.start..m.end]);
                try ctx.out.writeByte('\n');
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
    extended: bool = false,
    print: bool = false,
    fold: bool = false,

    fn parseArgs(args: c.Args) ?Edit {
        assert(args.len <= max_len);
        var rest = args;
        if (rest.len > 1 and eq(rest[rest.len - 1], "-")) rest = rest[0 .. rest.len - 1];
        var edit = Edit{ .action = 0 };
        while (rest.len > 1) {
            const arg = rest[0];
            rest = rest[1..];
            if (eq(arg, "-e") or eq(arg, "--")) break;
            if (arg.len < 2 or arg[0] != '-') return null;
            for (arg[1..]) |ch| switch (ch) {
                'n' => edit.silent = true,
                'E', 'r' => edit.extended = true,
                else => return null,
            };
        }
        if (rest.len != 1) return null;
        assert(rest.len == 1);
        assert(rest.len == 1);
        const script = trim(rest[0]);
        if (script.len == 0) return null;
        edit.action = script[script.len - 1];
        if (script[0] == 's') {
            if (script.len < 5 or std.mem.findScalar(u8, "/#|:@,", script[1]) == null) return null;
            var parts = std.mem.splitScalar(u8, script[2..], script[1]);
            edit.action = 's';
            edit.pattern = parts.first();
            edit.replacement = parts.next() orelse return null;
            const flags = parts.next() orelse return null;
            for (flags) |flag| switch (flag) {
                'g' => if (edit.global) return null else {
                    edit.global = true;
                },
                'p' => if (edit.print) return null else {
                    edit.print = true;
                },
                'i', 'I' => edit.fold = true,
                else => return null,
            };
            if (parts.next() != null or edit.pattern.len == 0) return null;
            if (!edit.valid()) return null;
            if (std.mem.findAny(u8, edit.replacement, "\\\n") != null) return null;
            return edit;
        }
        if (edit.action != 'p' and edit.action != 'd') return null;
        const addr = trim(script[0 .. script.len - 1]);
        if (addr.len == 0) return edit;
        if (eq(addr, "$")) {
            edit.final = true;
        } else if (addr.len >= 3 and addr[0] == '/' and addr[addr.len - 1] == '/') {
            edit.pattern = addr[1 .. addr.len - 1];
            if (!edit.valid()) return null;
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

    fn valid(self: Edit) bool {
        assert(self.pattern.len <= max_len);
        var compiled: Pattern = undefined;
        return literal(self.pattern) or compiled.compile(self.pattern, self.extended, self.fold);
    }

    fn substitute(
        self: Edit,
        line: Bytes,
        regex: ?*const Pattern,
        out: *Writer,
        fuel: *u32,
    ) c.Error!bool {
        var from: u32 = 0;
        var copied: u32 = 0;
        var changed = false;
        while (from <= line.len) {
            const m = if (regex) |pattern|
                try pattern.find(line, from, false, false, fuel) orelse break
            else blk: {
                const offset = if (self.fold)
                    std.ascii.findIgnoreCase(line[from..], self.pattern)
                else
                    std.mem.find(u8, line[from..], self.pattern);
                const start = from + @as(u32, @intCast(offset orelse break));
                break :blk Match{ .start = start, .end = @intCast(start + self.pattern.len) };
            };
            from = @max(m.end, m.start + 1);
            // A zero-width match adjacent to the last replacement does not replace twice.
            if (changed and m.end == copied) continue;
            assert(copied <= m.start);
            assert(m.end <= line.len);
            try out.writeAll(line[copied..m.start]);
            var parts = std.mem.splitScalar(u8, self.replacement, '&');
            try out.writeAll(parts.first());
            while (parts.next()) |part| {
                try out.writeAll(line[m.start..m.end]);
                try out.writeAll(part);
            }
            changed = true;
            copied = m.end;
            if (!self.global) break;
        }
        if (changed or !self.silent) try out.writeAll(line[copied..]);
        return changed;
    }

    fn apply(self: Edit, ctx: c.Context) c.Error!u8 {
        assert(ctx.args.len <= max_len);
        assert(ctx.stdin.len <= max_len);
        var compiled: Pattern = undefined;
        const regex = if (literal(self.pattern)) null else &compiled;
        if (regex) |p| {
            if (!p.compile(self.pattern, self.extended, self.fold)) return error.Unsupported;
        }
        var fuel: u32 = 64 << 20;
        var lines = Lines{ .rest = ctx.stdin };
        while (lines.next()) |line| {
            if (self.action == 's') {
                if (self.silent and !self.print) continue;
                const start = ctx.out.end;
                const changed = try self.substitute(line, regex, ctx.out, &fuel);
                if (!changed and self.silent) continue;
                if (changed and self.print and !self.silent) {
                    const end = ctx.out.end;
                    try ctx.out.writeByte('\n');
                    try ctx.out.writeAll(ctx.out.buffer[start..end]);
                }
                if (lines.terminated) try ctx.out.writeByte('\n');
                continue;
            }
            const hit = lines.nr >= self.first and lines.nr <= self.last and
                (!self.final or lines.rest.len == 0) and
                (if (regex) |p|
                    p.matches(line, false, false)
                else
                    std.mem.find(u8, line, self.pattern) != null);
            if (hit and self.action == 'd') continue;
            if (hit and self.action == 'p') {
                try ctx.out.writeAll(line);
                if (lines.terminated or !self.silent) try ctx.out.writeByte('\n');
            }
            if (self.silent) continue;
            try ctx.out.writeAll(line);
            if (lines.terminated) try ctx.out.writeByte('\n');
        }
        return 0;
    }
};

const Print = struct {
    // Follow nano 3bd6e6f psh-utils/src/awk/{mod,interp,value}.rs for one print rule.
    const Column = union(enum) { nr, nf, last, field: u32 };
    const Comparison = struct {
        left: Column,
        op: Bytes,
        text: Bytes,
        number: ?f64,

        fn parseCondition(condition: Bytes) ?Comparison {
            if (eq(condition, "NF") or eq(condition, "!NF")) return .{
                .left = .nf,
                .op = if (condition[0] == '!') "==" else "!=",
                .text = "0",
                .number = 0,
            };
            const at = std.mem.findAny(u8, condition, "=!<>") orelse return null;
            const left = column(trim(condition[0..at])) orelse return null;
            const tail = condition[at..];
            assert(tail.len <= condition.len);
            const op = if (tail.len >= 2 and tail[1] == '=') tail[0..2] else tail[0..1];
            if (eq(op, "=") or eq(op, "!")) return null;
            var rhs = trim(tail[op.len..]);
            if (rhs.len >= 2 and rhs[0] == '"' and rhs[rhs.len - 1] == '"') {
                const text = rhs[1 .. rhs.len - 1];
                if (std.mem.findAny(u8, text, "\"\\\n") != null) return null;
                return .{ .left = left, .op = op, .text = text, .number = null };
            }
            // Keep the spelling awk uses for a string comparison with a nonnumeric field.
            rhs = std.mem.cutPrefix(u8, rhs, "+") orelse rhs;
            const digits = std.mem.cutPrefix(u8, rhs, "-") orelse rhs;
            var parts = std.mem.splitScalar(u8, digits, '.');
            const whole = parts.first();
            if (whole.len == 0 or decimal(whole) == null) return null;
            if (whole.len > 1 and whole[0] == '0') return null;
            if (parts.next()) |fraction| {
                if (parts.next() != null) return null;
                for (fraction) |ch| if (!std.ascii.isDigit(ch)) return null;
                rhs = std.mem.trimEnd(u8, rhs, "0");
                if (rhs[rhs.len - 1] == '.') {
                    rhs = rhs[0 .. rhs.len - 1];
                } else if (whole.len + fraction.len > 6 or
                    (whole[0] == '0' and std.mem.startsWith(u8, fraction, "0000"))) return null;
            }
            if (eq(rhs, "-0")) rhs = "0";
            const n = std.fmt.parseFloat(f64, rhs) catch return null;
            assert(std.math.isFinite(n));
            assert(rhs.len > 0);
            return .{ .left = left, .op = op, .text = rhs, .number = n };
        }

        fn numeric(field: Bytes) ?f64 {
            assert(field.len <= max_len);
            const s = std.mem.trim(u8, field, space ++ "\x0b\x0c");
            assert(s.len <= field.len);
            if (s.len == 0) return null;
            // Follow psh for signed NaN and infinity where GNU awk 5.2 differs.
            if (s[0] == '+' or s[0] == '-') {
                if (std.ascii.eqlIgnoreCase(s[1..], "nan")) return std.math.nan(f64);
                if (std.ascii.eqlIgnoreCase(s[1..], "inf") or
                    std.ascii.eqlIgnoreCase(s[1..], "infinity"))
                    return if (s[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
            }
            for (s) |ch| switch (ch) {
                '0'...'9', '.', '+', '-', 'e', 'E' => {},
                else => return null,
            };
            return std.fmt.parseFloat(f64, s) catch null;
        }

        fn matches(self: Comparison, field: Bytes, count: ?u32) bool {
            assert(field.len <= max_len);
            if (self.number) |right| {
                const value: ?f64 = if (count) |n| @floatFromInt(n) else numeric(field);
                if (value) |left| {
                    if (std.math.isNan(left)) return self.op[0] == '!';
                    return self.acceptsOrder(std.math.order(left, right));
                }
            }
            var buf: [10]u8 = undefined;
            const text = if (count) |n|
                std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable
            else
                field;
            return self.acceptsOrder(std.mem.order(u8, text, self.text));
        }

        fn acceptsOrder(self: Comparison, order: std.math.Order) bool {
            assert(self.op.len > 0);
            assert(self.op.len <= 2);
            return switch (self.op[0]) {
                '=' => order == .eq,
                '!' => order != .eq,
                '<' => order == .lt or (self.op.len == 2 and order == .eq),
                '>' => order == .gt or (self.op.len == 2 and order == .eq),
                else => unreachable,
            };
        }
    };

    separator: u8 = ' ',
    ofs: Bytes = " ",
    ors: Bytes = "\n",
    columns: [16]Column = undefined,
    len: u8 = 0,
    pattern: Bytes = "",
    comparison: ?Comparison = null,
    end: bool = false,

    fn column(key: Bytes) ?Column {
        assert(key.len <= max_len);
        if (eq(key, "NR")) return .nr;
        if (eq(key, "NF")) return .nf;
        if (eq(key, "$NF")) return .last;
        if (key.len < 2 or key[0] != '$') return null;
        assert(key[0] == '$');
        return .{ .field = decimal(key[1..]) orelse return null };
    }

    fn unescape(value: Bytes) ?Bytes {
        assert(value.len <= max_len);
        if (eq(value, "\\t")) return "\t";
        if (eq(value, "\\n")) return "\n";
        if (eq(value, "\\r")) return "\r";
        if (std.mem.findScalar(u8, value, '\\') != null) return null;
        assert(std.mem.findScalar(u8, value, '\\') == null);
        return value;
    }

    fn program(p: *Print, args: c.Args) ?Bytes {
        assert(args.len <= max_len);
        var i: u32 = 0;
        var fs = false;
        while (i < args.len) {
            const arg = args[i];
            if (arg.len == 0 or arg[0] != '-') break;
            i += 1;
            if (eq(arg, "--")) break;
            const assign = std.mem.startsWith(u8, arg, "-v") or
                eq(arg, "--assign") or std.mem.startsWith(u8, arg, "--assign=");
            const long: Bytes = if (assign) "--assign" else "--field-separator";
            const short: Bytes = if (assign) "-v" else "-F";
            var value = blk: {
                if (eq(arg, short) or eq(arg, long)) {
                    if (i == args.len) return null;
                    assert(i != args.len);
                    assert(i != args.len);
                    i += 1;
                    break :blk args[i - 1];
                }
                if (std.mem.cutPrefix(u8, arg, short)) |rest| break :blk rest;
                const rest = std.mem.cutPrefix(u8, arg, long) orelse return null;
                break :blk std.mem.cutPrefix(u8, rest, "=") orelse return null;
            };
            if (assign) {
                if (std.mem.cutPrefix(u8, value, "OFS=")) |rest| {
                    p.ofs = unescape(rest) orelse return null;
                    continue;
                }
                if (std.mem.cutPrefix(u8, value, "ORS=")) |rest| {
                    p.ors = unescape(rest) orelse return null;
                    continue;
                }
                value = std.mem.cutPrefix(u8, value, "FS=") orelse return null;
            }
            value = unescape(value) orelse return null;
            if (fs or value.len != 1 or value[0] >= 128) return null;
            p.separator = value[0];
            fs = true;
        }
        if (args.len != i + 1 and !(args.len == i + 2 and eq(args[i + 1], "-"))) return null;
        return trim(args[i]);
    }

    fn parseArgs(args: c.Args) ?Print {
        assert(args.len <= max_len);
        var p = Print{};
        const script = program(&p, args) orelse return null;
        if (script.len == 0) return null;
        assert(script.len != 0);
        const start = std.mem.findScalar(u8, script, '{') orelse script.len;
        if (std.mem.findScalar(u8, script[0..start], '\n') != null) return null;
        const condition = trim(script[0..start]);
        if (eq(condition, "END")) {
            p.end = true;
        } else if (condition.len > 0 and condition[0] == '/') {
            if (condition.len < 3 or condition[condition.len - 1] != '/') return null;
            p.pattern = condition[1 .. condition.len - 1];
            if (std.mem.findScalar(u8, p.pattern, '/') != null) return null;
            var compiled: Pattern = undefined;
            if (!literal(p.pattern) and !compiled.compile(p.pattern, true, false)) return null;
        } else if (condition.len > 0) {
            p.comparison = Comparison.parseCondition(condition) orelse return null;
        }
        const body = if (start == script.len) "print" else blk: {
            if (script[script.len - 1] != '}') return null;
            break :blk trim(script[start + 1 .. script.len - 1]);
        };
        if (std.mem.findScalar(u8, body, '\n') != null) return null;
        if (!std.mem.startsWith(u8, body, "print")) return null;
        if (body.len > 5 and std.mem.findScalar(u8, " \t$;", body[5]) == null) return null;
        var list = trim(body[5..]);
        if (list.len > 0 and list[list.len - 1] == ';') list = trim(list[0 .. list.len - 1]);
        if (p.end and !eq(list, "NR")) return null;
        if (list.len == 0) list = "$0";
        var items = std.mem.splitScalar(u8, list, ',');
        while (items.next()) |item| {
            if (p.len == p.columns.len) return null;
            p.columns[p.len] = column(trim(item)) orelse return null;
            p.len += 1;
        }
        return p;
    }

    fn apply(self: Print, ctx: c.Context) c.Error!u8 {
        var lines = Lines{ .rest = ctx.stdin };
        var compiled: Pattern = undefined;
        const regex = !literal(self.pattern);
        if (regex and !compiled.compile(self.pattern, true, false)) return error.Unsupported;
        assert(self.len != 0);
        const cols = self.columns[0..self.len];
        assert(cols.len <= self.columns.len);
        while (lines.next()) |line| {
            if (self.end) continue;
            if (regex) {
                if (!compiled.matches(line, false, false)) continue;
            } else if (std.mem.find(u8, line, self.pattern) == null) continue;
            var fields: [16]Bytes = @splat("");
            var test_field: Bytes = "";
            var last = line;
            var nf: u32 = 0;
            const sep: Bytes = if (self.separator == ' ') " \t" else &.{self.separator};
            var parts = std.mem.splitAny(u8, line, sep);
            while (parts.next()) |field| {
                if (line.len == 0 or (self.separator == ' ' and field.len == 0)) continue;
                nf += 1;
                last = field;
                if (self.comparison) |test_value| {
                    const left = test_value.left;
                    if (left == .field and left.field == nf) test_field = field;
                }
                for (cols, 0..) |col, i| {
                    if (col == .field and col.field == nf) fields[i] = field;
                }
            }
            assert(nf <= line.len + 1);
            if (self.comparison) |comparison| {
                const selected = switch (comparison.left) {
                    .nr => comparison.matches("", lines.nr),
                    .nf => comparison.matches("", nf),
                    .last => comparison.matches(last, null),
                    .field => |n| comparison.matches(if (n == 0) line else test_field, null),
                };
                if (!selected) continue;
            }
            for (cols, 0..) |col, i| {
                if (i != 0) try ctx.out.writeAll(self.ofs);
                switch (col) {
                    .nr => try ctx.out.print("{d}", .{lines.nr}),
                    .nf => try ctx.out.print("{d}", .{nf}),
                    .last => try ctx.out.writeAll(last),
                    .field => |n| try ctx.out.writeAll(if (n == 0) line else fields[i]),
                }
            }
            try ctx.out.writeAll(self.ors);
        }
        if (self.end) try ctx.out.print("{d}{s}", .{ lines.nr, self.ors });
        return 0;
    }
};

const Filter = struct {
    // Nano 3bd6e6f, psh-utils/src/jq/{defs.jq,funs.rs,mod.rs}. One fan-out bounds the walk.
    const Step = union(enum) {
        key: Bytes,
        index: u32,
        each,
        keys: bool,
        length,
        type,
        values,
        where: struct { field: Bytes, scalar: Bytes, string: bool },
    };
    steps: [16]Step = undefined,
    len: u8 = 0,
    compact: bool = false,
    raw: bool = false,
    exit: bool = false,
    join: bool = false,
    null_input: bool = false,
    slurp: bool = false,
    program: bool = false,

    fn parseArgs(args: c.Args) ?Filter {
        assert(args.len <= max_len);
        var f = Filter{};
        var rest: Bytes = ".";
        for (args, 0..) |arg, index| {
            if (f.program and index + 1 == args.len and eq(arg, "-")) break;
            if (arg.len < 2 or arg[0] != '-') {
                if (f.program) return null;
                f.program = true;
                rest = trim(arg);
                continue;
            }
            const flags = if (arg[1] != '-') arg[1..] else blk: {
                const long = [_]Bytes{
                    "raw-output", "compact-output",    "exit-status", "join-output",
                    "null-input", "monochrome-output", "slurp",
                };
                for (long, 0..) |option, i| {
                    if (eq(arg[2..], option)) break :blk "rcejnMs"[i..][0..1];
                }
                return null;
            };
            for (flags) |flag| switch (flag) {
                'r' => f.raw = true,
                'c' => f.compact = true,
                'e' => f.exit = true,
                'j' => f.join = true,
                'n' => f.null_input = true,
                's' => f.slurp = true,
                'M' => {},
                else => return null,
            };
        }
        return f.compile(rest);
    }

    fn compile(f: *Filter, source: Bytes) ?Filter {
        assert(source.len <= max_len);
        var rest = source;
        var each = false;
        while (true) {
            if (rest.len == 0) return null;
            assert(rest.len != 0);
            var first = rest[0] == '.';
            if (first) {
                rest = rest[1..];
            } else {
                if (f.len == f.steps.len) return null;
                f.steps[f.len] = builtin(&rest) orelse return null;
                f.len += 1;
                if (rest.len > 0 and rest[0] == '.') return null;
            }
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
            if (rest.len == 0) return f.*;
            if (rest[0] != '|') return null;
            rest = trim(rest[1..]);
        }
    }

    fn builtin(rest: *Bytes) ?Step {
        const n = std.mem.findAny(u8, rest.*, "( [|\t\r\n") orelse rest.len;
        const name = rest.*[0..n];
        rest.* = rest.*[n..];
        if (eq(name, "length")) return .length;
        if (eq(name, "type")) return .type;
        if (eq(name, "values")) return .values;
        if (eq(name, "keys")) return .{ .keys = true };
        if (eq(name, "keys_unsorted")) return .{ .keys = false };
        if (!eq(name, "select")) return null;
        var s = trim(rest.*);
        if (s.len == 0 or s[0] != '(') return null;
        s = trim(s[1..]);
        const op = std.mem.find(u8, s, "==") orelse return null;
        const lhs = trim(s[0..op]);
        if (lhs.len < 2 or lhs[0] != '.' or !ident(lhs[1])) return null;
        for (lhs[2..]) |ch| if (!ident(ch) and !std.ascii.isDigit(ch)) return null;
        s = trim(s[op + 2 ..]);
        if (s.len == 0 or s[0] == '[' or s[0] == '{') return null;
        // Scan a quoted operand before looking for ')' since strings may contain pipes and ')'.
        var pos: u32 = 0;
        if (s[0] == '"') {
            pos = 1;
            while (pos < s.len and s[pos] != '"') : (pos += 1) {
                if (s[pos] == '\\') pos += 1;
            }
            if (pos >= s.len) return null;
            assert(pos < s.len);
            assert(pos < s.len);
            pos += 1;
        }
        const end = std.mem.findScalarPos(u8, s, pos, ')') orelse return null;
        const scalar = trim(s[0..end]);
        if (scalar.len == 0) return null;
        assert(scalar.len != 0);
        var empty = std.heap.FixedBufferAllocator.init(&.{});
        if (!(std.json.validate(empty.allocator(), scalar) catch false)) return null;
        rest.* = s[end + 1 ..];
        return .{ .where = .{ .field = lhs[1..], .scalar = scalar, .string = scalar[0] == '"' } };
    }

    fn ident(ch: u8) bool {
        return std.ascii.isAlphabetic(ch) or ch == '_';
    }

    // Borrow unescaped scalars. The full decoder handles any other token, including
    // strings with commas, before the filter emits a single value.
    fn simpleScalar(token: Bytes) ?Value {
        assert(token.len <= max_len);
        if (token.len == 0) return null;
        assert(token.len != 0);
        if (eq(token, "true")) return .{ .bool = true };
        if (eq(token, "false")) return .{ .bool = false };
        if (eq(token, "null")) return .null;
        if (token[0] == '"') {
            if (token.len < 2 or token[token.len - 1] != '"') return null;
            const bytes = token[1 .. token.len - 1];
            for (bytes) |ch| if (ch < 32 or ch >= 128 or ch == '"' or ch == '\\') return null;
            return .{ .string = bytes };
        }
        const digits = if (token[0] == '-') token[1..] else token;
        if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
        return .{ .number_string = token };
    }

    fn flatArray(input: Bytes, alloc: std.mem.Allocator) c.Error!?Value {
        assert(input.len <= max_len);
        if (input.len < 2 or input[0] != '[' or input[input.len - 1] != ']') return null;
        var items: [16]Value = undefined;
        const inner = trim(input[1 .. input.len - 1]);
        var tokens = std.mem.splitScalar(u8, inner, ',');
        var count: u32 = 0;
        if (inner.len != 0) while (tokens.next()) |token| {
            if (count == items.len) return null;
            assert(count != items.len);
            items[count] = simpleScalar(trim(token)) orelse return null;
            count += 1;
        };
        const values = try alloc.dupe(Value, items[0..count]);
        return .{ .array = std.json.Array.fromOwnedSlice(alloc, values) };
    }

    fn apply(self: Filter, ctx: c.Context) c.Error!u8 {
        var f = self;
        for (f.steps[0..f.len]) |*step| {
            if (step.* != .where or !step.where.string) continue;
            var scan = std.json.Scanner.initCompleteInput(ctx.allocator, step.where.scalar);
            const token = scan.nextAlloc(ctx.allocator, .alloc_if_needed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unsupported,
            };
            step.where.scalar = switch (token) {
                .string, .allocated_string => |s| s,
                else => unreachable,
            };
        }
        var input = if (self.null_input) "null" else trim(ctx.stdin);
        var status: u8 = 4;
        var arena = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        // Keep large documents on the full decoder so token copies still count
        // against the utility's scratch limit. Only borrow up to one page.
        if (!self.slurp and input.len <= 4096) {
            if (try flatArray(input, alloc)) |root| {
                try f.select(root, ctx, alloc, &status);
                return if (self.exit or status == 5) status else 0;
            }
        }
        var batch = std.json.Array.init(alloc);
        while (input.len != 0) {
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
            if (self.slurp and !self.null_input) {
                try batch.append(root);
                assert(batch.items.len > 0);
                continue;
            }
            try f.select(root, ctx, alloc, &status);
            if (status == 5) return 5;
            _ = arena.reset(.retain_capacity);
        }
        if (self.slurp and !self.null_input) try f.select(.{ .array = batch }, ctx, alloc, &status);
        return if (self.exit or status == 5) status else 0;
    }

    const EvalError = c.Error || error{Incompatible};

    fn select(
        self: *const Filter,
        root: Value,
        ctx: c.Context,
        alloc: std.mem.Allocator,
        status: *u8,
    ) c.Error!void {
        assert(ctx.args.len <= max_len);
        assert(ctx.stdin.len <= max_len);
        self.emit(root, ctx.out, alloc, status) catch |err| switch (err) {
            error.Incompatible => {
                try ctx.err.writeAll("jq: error: incompatible value\n");
                status.* = 5;
            },
            else => |e| return e,
        };
    }

    fn emit(
        self: *const Filter,
        root: Value,
        out: *Writer,
        alloc: std.mem.Allocator,
        status: *u8,
    ) EvalError!void {
        var values: []const Value = &.{root};
        var start: u8 = 0;
        for (self.steps[0..self.len], 0..) |step, i| {
            if (step != .each) continue;
            const container = try lookup(root, self.steps[0..i], alloc) orelse return;
            values = children(container) orelse return error.Incompatible;
            start = @intCast(i + 1);
            break;
        }
        assert(start <= self.len);
        for (values) |item| {
            const v = try lookup(item, self.steps[start..self.len], alloc) orelse continue;
            if ((self.raw or self.join) and v == .string) {
                try out.writeAll(v.string);
            } else try render(out, v, self.compact);
            if (!self.join) try out.writeByte('\n');
            status.* = @intFromBool(v == .null or (v == .bool and !v.bool));
        }
    }

    fn lookup(root: Value, steps: []const Step, alloc: std.mem.Allocator) EvalError!?Value {
        assert(steps.len <= max_len);
        var v = root;
        for (steps) |step| {
            switch (step) {
                .key => |key| {
                    if (v == .null) continue;
                    if (v != .object) return error.Incompatible;
                    v = v.object.get(key) orelse .null;
                },
                .index => |i| {
                    if (v == .null) continue;
                    if (v != .array) return error.Incompatible;
                    const list = v.array.items;
                    v = if (i < list.len) list[i] else .null;
                },
                .values => if (v == .null) return null,
                .where => |p| {
                    if (v != .object and v != .null) return error.Incompatible;
                    const field: Value = if (v == .null)
                        .null
                    else
                        v.object.get(p.field) orelse .null;
                    if (p.string) {
                        if (field != .string or !eq(field.string, p.scalar)) return null;
                        continue;
                    }
                    const matches = switch (field) {
                        .null => eq(p.scalar, "null"),
                        .bool => |b| eq(p.scalar, if (b) "true" else "false"),
                        .number_string => |s| sameNumber(s, p.scalar),
                        else => false,
                    };
                    if (!matches) return null;
                },
                .keys => |sorted| v = try keys(v, sorted, alloc),
                .type => {
                    const kind: Bytes = switch (v) {
                        .null => "null",
                        .bool => "boolean",
                        .number_string, .integer, .float => "number",
                        .string => "string",
                        .array => "array",
                        .object => "object",
                    };
                    v = .{ .string = kind };
                },
                .length => v = switch (v) {
                    .null => .{ .integer = 0 },
                    .string => |s| .{ .integer = @intCast(std.unicode.utf8CountCodepoints(s) catch
                        return error.Incompatible) },
                    .array => |a| .{ .integer = @intCast(a.items.len) },
                    .object => |o| .{ .integer = @intCast(o.count()) },
                    .number_string => |s| .{ .number_string = if (s[0] == '-') s[1..] else s },
                    .integer => v,
                    else => return error.Incompatible,
                },
                .each => unreachable,
            }
        }
        return v;
    }

    fn sameNumber(a: Bytes, b: Bytes) bool {
        assert(a.len <= max_len);
        assert(b.len <= max_len);
        const x = std.fmt.parseFloat(f64, a) catch return false;
        const y = std.fmt.parseFloat(f64, b) catch return false;
        return x == y;
    }

    fn keys(v: Value, sorted: bool, alloc: std.mem.Allocator) EvalError!Value {
        const items = children(v) orelse return error.Incompatible;
        var list = try std.json.Array.initCapacity(alloc, items.len);
        if (v == .object) {
            for (v.object.keys()) |k| list.appendAssumeCapacity(.{ .string = k });
            if (sorted) std.sort.heap(Value, list.items, {}, keyLess);
        } else {
            for (0..items.len) |i| list.appendAssumeCapacity(.{ .integer = @intCast(i) });
        }
        assert(list.items.len == items.len);
        return .{ .array = list };
    }

    fn keyLess(_: void, a: Value, b: Value) bool {
        assert(a == .string);
        assert(b == .string);
        return std.mem.lessThan(u8, a.string, b.string);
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
            .integer => |i| try out.print("{d}", .{i}),
            .float => unreachable,
            .array, .object => {
                if (depth == stack.len) return error.Limit;
                assert(depth != stack.len);
                assert(depth != stack.len);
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
