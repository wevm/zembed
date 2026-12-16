//! Lexical paths and bounded scalar operators, after GNU coreutils 9.7 and psh-utils
//! at 3bd6e6f (basename, dirname, seq, small and lines). Use fixed decimals instead
//! of floating point, and cap trial division instead of searching without a budget.
//! An exact zero in seq has no minus sign even where GNU rounds a negative residue.
const std = @import("std");
const c = @import("context.zig");
const Bytes = []const u8;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

pub const names = [_][]const u8{ "basename", "dirname", "expr", "factor", "numfmt", "seq" };

fn eq(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn option(s: Bytes) bool {
    assert(s.len <= max_len);
    return s.len > 1 and s[0] == '-';
}

fn value(args: *c.Args, prefix: Bytes) ?Bytes {
    assert(prefix.len <= max_len);
    const arg = args.*[0];
    assert(std.mem.startsWith(u8, arg, prefix));
    args.* = args.*[1..];
    if (arg.len > prefix.len) {
        if (prefix.len == 2) return arg[2..];
        assert(prefix.len != 2);
        if (arg[prefix.len] != '=') return null;
        return arg[prefix.len + 1 ..];
    }
    if (args.len == 0) return null;
    defer args.* = args.*[1..];
    return args.*[0];
}

const Paths = struct {
    args: c.Args,
    base: bool,
    suffix: Bytes = "",
    end: u8 = '\n',

    fn parse(input: c.Args, base: bool) ?Paths {
        assert(input.len <= max_len);
        var p = Paths{ .args = input, .base = base };
        var multi = !base;
        while (p.args.len != 0 and option(p.args[0])) {
            const a = p.args[0];
            if (base and std.mem.startsWith(u8, a, "--suffix")) {
                p.suffix = value(&p.args, "--suffix") orelse return null;
                multi = true;
                continue;
            }
            p.args = p.args[1..];
            if (eq(a, "--")) break;
            if (eq(a, "--zero")) {
                p.end = 0;
            } else if (base and eq(a, "--multiple")) {
                multi = true;
            } else for (a[1..], 2..) |flag, i| switch (flag) {
                'z' => p.end = 0,
                'a' => if (base) {
                    multi = true;
                } else return null,
                's' => {
                    if (!base) return null;
                    multi = true;
                    if (i < a.len) {
                        p.suffix = a[i..];
                    } else {
                        if (p.args.len == 0) return null;
                        assert(p.args.len != 0);
                        assert(p.args.len != 0);
                        p.suffix = p.args[0];
                        p.args = p.args[1..];
                    }
                    break;
                },
                else => return null,
            };
        }
        if (p.args.len == 0) return null;
        if (!multi and p.args.len > 2) return null;
        if (!multi and p.args.len == 2) {
            p.suffix = p.args[1];
            p.args = p.args[0..1];
        }
        const consumed = input.len - p.args.len;
        if (!base and (consumed == 0 or !eq(input[consumed - 1], "--"))) {
            for (p.args) |arg| if (option(arg)) return null;
        }
        return p;
    }

    fn write(p: Paths, out: *std.Io.Writer) c.Error!u8 {
        assert(p.args.len > 0);
        for (p.args) |arg| {
            const path = std.mem.trimEnd(u8, arg, "/");
            assert(path.len <= arg.len);
            const split = if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
            var part = if (p.base) path[split..] else std.mem.trimEnd(u8, path[0..split], "/");
            if (part.len == 0 and arg.len > 0 and arg[0] == '/') part = "/";
            if (part.len == 0 and !p.base) part = ".";
            if (part.len > p.suffix.len and std.mem.endsWith(u8, part, p.suffix)) {
                part = part[0 .. part.len - p.suffix.len];
            }
            try out.writeAll(part);
            try out.writeByte(p.end);
        }
        return 0;
    }
};

const Decimal = struct {
    coefficient: i64,
    places: u8,
    width: u8,

    fn parse(word: Bytes) ?Decimal {
        assert(word.len <= max_len);
        if (word.len == 0 or word.len > 32) return null;
        const sign: u8 = @intFromBool(word[0] == '-' or word[0] == '+');
        var point = false;
        var places: u8 = 0;
        var n: i64 = 0;
        const body = word[sign..];
        assert(body.len <= word.len);
        if (body.len == 0 or eq(body, ".")) return null;
        for (body) |ch| {
            if (ch == '.' and !point) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(ch)) return null;
            if (point) places += 1;
            if (places > 9) return null;
            n = std.math.mul(i64, n, 10) catch return null;
            n = std.math.add(i64, n, ch - '0') catch return null;
        }
        const negative = word[0] == '-';
        const whole = body.len - places - @as(u8, @intFromBool(point));
        return .{
            .coefficient = if (negative) -n else n,
            .places = places,
            .width = @intCast(@max(whole, 1) + @as(u8, @intFromBool(negative))),
        };
    }

    fn scaled(d: Decimal, places: u8) i128 {
        assert(places >= d.places);
        assert(places <= 9);
        return d.coefficient * std.math.pow(i128, 10, places - d.places);
    }
};

const Sequence = struct {
    first: i128,
    step: i128,
    count: u128,
    places: u8,
    width: u8,
    separator: Bytes,

    fn parse(input: c.Args) ?Sequence {
        assert(input.len <= max_len);
        var args = input;
        var equal = false;
        var sep: Bytes = "\n";
        while (args.len != 0) {
            const a = args[0];
            if (eq(a, "-w") or eq(a, "--equal-width")) {
                equal = true;
                args = args[1..];
            } else if (std.mem.startsWith(u8, a, "-s")) {
                sep = value(&args, "-s") orelse return null;
            } else if (std.mem.startsWith(u8, a, "--separator")) {
                sep = value(&args, "--separator") orelse return null;
            } else {
                if (eq(a, "--")) args = args[1..];
                break;
            }
        }
        if (args.len == 0 or args.len > 3) return null;
        const first = Decimal.parse(if (args.len > 1) args[0] else "1") orelse return null;
        const step = Decimal.parse(if (args.len == 3) args[1] else "1") orelse return null;
        const last = Decimal.parse(args[args.len - 1]) orelse return null;
        if (step.coefficient == 0) return null;
        assert(step.coefficient != 0);
        assert(step.coefficient != 0);
        const places = @max(first.places, step.places);
        const common = @max(places, last.places);
        const distance = last.scaled(common) - first.scaled(common);
        const empty = if (step.coefficient > 0) distance < 0 else distance > 0;
        return .{
            .first = first.scaled(places),
            .step = step.scaled(places),
            .count = if (empty) 0 else @abs(distance) / @abs(step.scaled(common)) + 1,
            .places = places,
            .width = if (equal) @max(first.width, last.width) else 0,
            .separator = sep,
        };
    }

    fn write(s: Sequence, out: *std.Io.Writer) c.Error!u8 {
        assert(s.step != 0);
        assert(s.places <= 9);
        if (s.count > 1_000_000) return error.Limit;
        const scale = std.math.pow(u128, 10, s.places);
        var n = s.first;
        for (0..@as(u32, @intCast(s.count))) |i| {
            if (i > 0) try out.writeAll(s.separator);
            if (n < 0) try out.writeByte('-');
            const sign: u8 = @intFromBool(n < 0);
            try out.print("{d:0>[1]}", .{ @abs(n) / scale, s.width -| sign });
            if (s.places > 0) try out.print(".{d:0>[1]}", .{ @abs(n) % scale, s.places });
            n += s.step;
        }
        if (s.count > 0) try out.writeByte('\n');
        return 0;
    }
};

fn natural(word: Bytes) ?u64 {
    assert(word.len <= max_len);
    if (word.len == 0 or word.len > 21) return null;
    for (word[@intFromBool(word[0] == '+')..]) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u64, word, 10) catch null;
}

const Factor = struct {
    args: c.Args,
    powers: bool = false,
    budget: u32 = 1_000_000,

    fn parse(args: c.Args) ?Factor {
        assert(args.len <= max_len);
        var f = Factor{ .args = args };
        for (args) |a| {
            if (eq(a, "--")) {
                f.args = f.args[1..];
                break;
            }
            if (!eq(a, "-h") and !eq(a, "--exponents")) break;
            f.powers = true;
            f.args = f.args[1..];
        }
        for (f.args) |a| _ = natural(a) orelse return null;
        return f;
    }

    fn number(f: *Factor, word: Bytes, out: *std.Io.Writer) c.Error!void {
        var n = natural(word) orelse return error.Unsupported;
        try out.print("{d}:", .{n});
        var d: u64 = 2;
        while (d <= n / d) : (d += if (d == 2) @as(u64, 1) else 2) {
            if (f.budget == 0) return error.Limit;
            assert(f.budget != 0);
            f.budget -= 1;
            if (n % d != 0) continue;
            var power: u8 = 0;
            while (n % d == 0) : (n /= d) {
                if (!f.powers or power == 0) try out.print(" {d}", .{d});
                power += 1;
            }
            assert(power <= 63);
            assert(n > 0);
            if (f.powers and power > 1) try out.print("^{d}", .{power});
        }
        if (n > 1) try out.print(" {d}", .{n});
        try out.writeByte('\n');
    }

    fn write(options: Factor, ctx: c.Context) c.Error!u8 {
        assert(ctx.args.len <= max_len);
        assert(ctx.stdin.len <= max_len);
        var f = options;
        if (f.args.len == 0) {
            var words = std.mem.tokenizeAny(u8, ctx.stdin, " \t\n\r\x0b\x0c");
            while (words.next()) |word| try f.number(word, ctx.out);
        } else for (f.args) |a| try f.number(a, ctx.out);
        return 0;
    }
};

fn integer(s: Bytes) ?i64 {
    assert(s.len <= max_len);
    if (s.len == 0 or s.len > 20) return null;
    for (s[@intFromBool(s[0] == '-')..]) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

const Operand = union(enum) {
    text: Bytes,
    number: i64,
    failure: Bytes,

    fn string(v: Operand, buf: *[21]u8) Bytes {
        assert(v != .failure);
        if (v == .text) return v.text;
        return std.fmt.bufPrint(buf, "{d}", .{v.number}) catch unreachable;
    }

    fn truth(v: Operand) bool {
        assert(v != .failure);
        if (v == .number) return v.number != 0;
        return v.text.len > 0 and (integer(v.text) orelse 1) != 0;
    }

    fn write(v: Operand, ctx: c.Context) c.Error!u8 {
        assert(ctx.args.len <= max_len);
        assert(ctx.stdin.len <= max_len);
        if (v == .failure) {
            try ctx.err.print("expr: {s}\n", .{v.failure});
            return 2;
        }
        var buf: [21]u8 = undefined;
        try ctx.out.print("{s}\n", .{v.string(&buf)});
        return @intFromBool(!v.truth());
    }
};

fn precedence(op: Bytes) u8 {
    assert(op.len <= max_len);
    if (eq(op, "|")) return 1;
    if (eq(op, "&")) return 2;
    for ([_]Bytes{ "<", "<=", "=", "==", "!=", ">=", ">" }) |cmp| if (eq(op, cmp)) return 3;
    if (eq(op, "+") or eq(op, "-")) return 4;
    if (eq(op, "*") or eq(op, "/") or eq(op, "%")) return 5;
    return 0;
}

fn combine(lhs: Operand, op: Bytes, rhs: Operand) ?Operand {
    assert(op.len <= max_len);
    assert(precedence(op) != 0);
    if (lhs == .failure) return lhs;
    const zero = Operand{ .number = 0 };
    if (eq(op, "|") and lhs.truth()) return lhs;
    if (eq(op, "&") and !lhs.truth()) return zero;
    if (rhs == .failure) return rhs;
    if (eq(op, "|")) return if (rhs.truth()) rhs else zero;
    if (eq(op, "&")) return if (rhs.truth()) lhs else zero;
    var lb: [21]u8 = undefined;
    var rb: [21]u8 = undefined;
    const a = lhs.string(&lb);
    const b = rhs.string(&rb);
    const x = integer(a);
    const y = integer(b);
    if (precedence(op) == 3) {
        const order = if (x != null and y != null)
            std.math.order(x.?, y.?)
        else
            std.mem.order(u8, a, b);
        const yes = switch (op[0]) {
            '=' => order == .eq,
            '!' => order != .eq,
            '<' => order == .lt or (op.len == 2 and order == .eq),
            '>' => order == .gt or (op.len == 2 and order == .eq),
            else => unreachable,
        };
        return .{ .number = @intFromBool(yes) };
    }
    if (x == null or y == null) return .{ .failure = "non-integer argument" };
    const l = x.?;
    const r = y.?;
    if (op[0] == '/' or op[0] == '%') {
        if (r == 0) return .{ .failure = "division by zero" };
        if (l == std.math.minInt(i64) and r == -1) return null;
    }
    return .{ .number = switch (op[0]) {
        '+' => std.math.add(i64, l, r) catch return null,
        '-' => std.math.sub(i64, l, r) catch return null,
        '*' => std.math.mul(i64, l, r) catch return null,
        '/' => @divTrunc(l, r),
        '%' => @rem(l, r),
        else => unreachable,
    } };
}

fn primary(args: *c.Args) ?Operand {
    assert(args.len <= max_len);
    assert(args.len != 0);
    const head = args.*[0];
    args.* = args.*[1..];
    if (eq(head, "match") or eq(head, ")")) return null;
    if (eq(head, "+")) {
        if (args.len == 0) return null;
        defer args.* = args.*[1..];
        return .{ .text = args.*[0] };
    }
    const arity: u8 = for ([_]Bytes{ "length", "index", "substr" }, 1..) |key, i| {
        if (eq(head, key)) break @intCast(i);
    } else return .{ .text = head };
    if (args.len < arity) return null;
    const words = args.*[0..arity];
    args.* = args.*[arity..];
    for (words) |word| {
        for ([_]Bytes{ "(", ")", "+", "length", "index", "substr", "match" }) |special| {
            if (eq(word, special)) return null;
        }
    }
    const s = words[0];
    if (arity == 1) return .{ .number = @intCast(s.len) };
    if (arity == 2) {
        var chars: [128]bool = @splat(false);
        for (words[1]) |ch| chars[ch] = true;
        for (s, 1..) |ch, i| if (chars[ch]) return .{ .number = @intCast(i) };
        return .{ .number = 0 };
    }
    const start = integer(words[1]) orelse return null;
    const len = integer(words[2]) orelse return null;
    if (start <= 0 or start > s.len or len <= 0) return .{ .text = "" };
    const tail = s[@as(u32, @intCast(start - 1))..];
    return .{ .text = tail[0..@intCast(@min(tail.len, @abs(len)))] };
}

// The operator and operand stacks each hold at most one slot per input word.
fn expression(input: c.Args) ?Operand {
    assert(input.len <= max_len);
    const max = 128;
    if (input.len == 0 or input.len > max) return null;
    if (eq(input[0], "--help") or eq(input[0], "--version")) return null;
    var args = if (eq(input[0], "--")) input[1..] else input;
    for (args) |arg| {
        if (arg.len > std.math.maxInt(u32)) return null;
        for (arg) |ch| if (!std.ascii.isAscii(ch)) return null;
        if (arg.len > 0 and integer(arg) == null) {
            const digits = arg[@intFromBool(arg[0] == '-')..];
            for (digits) |ch| {
                if (!std.ascii.isDigit(ch)) break;
            } else if (digits.len > 0) return null;
        }
    }
    var ops: [max]Bytes = undefined;
    var values: [max]Operand = undefined;
    var depth: u8 = 0;
    var used: u8 = 0;
    var need = true;
    // Each iteration consumes at least one word or finishes the expression.
    for (0..args.len + 1) |_| {
        const end = args.len == 0;
        const next: Bytes = if (end) "" else args[0];
        if (need) {
            if (end) return null;
            if (!eq(next, "(")) {
                values[used] = primary(&args) orelse return null;
                used += 1;
                need = false;
                continue;
            }
        } else {
            const close = eq(next, ")");
            const rank = precedence(next);
            if (!end and !close and rank == 0) return null;
            while (depth != 0) {
                const op = ops[depth - 1];
                if (eq(op, "(") or precedence(op) < rank) break;
                if (used < 2) return null;
                assert(used >= 2);
                depth -= 1;
                used -= 1;
                values[used - 1] = combine(values[used - 1], op, values[used]) orelse return null;
            }
            if (end) return if (depth == 0 and used == 1) values[0] else null;
            if (close) {
                if (depth == 0) return null;
                depth -= 1;
                args = args[1..];
                continue;
            }
        }
        assert(depth < max);
        ops[depth] = next;
        depth += 1;
        need = true;
        args = args[1..];
    }
    unreachable;
}

const Format = struct {
    args: c.Args,
    from: Bytes = "none",
    to: Bytes = "none",
    suffix: Bytes = "",
    padding: i64 = 0,

    const units = "KMGTPE";

    fn parse(input: c.Args) ?Format {
        assert(input.len <= max_len);
        var f = Format{ .args = input };
        while (f.args.len != 0 and option(f.args[0])) {
            const a = f.args[0];
            if (eq(a, "--")) {
                f.args = f.args[1..];
                break;
            }
            if (std.mem.startsWith(u8, a, "--from")) {
                f.from = value(&f.args, "--from") orelse return null;
            } else if (std.mem.startsWith(u8, a, "--to")) {
                f.to = value(&f.args, "--to") orelse return null;
            } else if (std.mem.startsWith(u8, a, "--suffix")) {
                f.suffix = value(&f.args, "--suffix") orelse return null;
            } else if (std.mem.startsWith(u8, a, "--padding")) {
                const text = value(&f.args, "--padding") orelse return null;
                f.padding = integer(text) orelse return null;
                if (@abs(f.padding) > 4096 or f.padding == 0) return null;
            } else return null;
        }
        if (eq(f.to, "auto")) return null;
        for ([_]Bytes{ f.from, f.to }) |mode| {
            for ([_]Bytes{ "none", "auto", "si", "iec", "iec-i" }) |key| {
                if (eq(mode, key)) break;
            } else return null;
        }
        for (f.args) |a| _ = f.amount(a) orelse return null;
        return f;
    }

    fn amount(f: Format, arg: Bytes) ?i128 {
        assert(arg.len <= max_len);
        var word = arg;
        if (std.mem.endsWith(u8, word, f.suffix)) word = word[0 .. word.len - f.suffix.len];
        if (word.len == 0 or word[0] == '+') return null;
        const binary = word[word.len - 1] == 'i';
        if (binary) word = word[0 .. word.len - 1];
        if (word.len == 0) return null;
        assert(word.len != 0);
        const letter = word[word.len - 1];
        const index = std.mem.findScalar(u8, units, if (letter == 'k') 'K' else letter);
        if (index == null) return if (binary) null else integer(word) orelse return null;
        if (eq(f.from, "none")) return null;
        if (!eq(f.from, "auto") and eq(f.from, "iec-i") != binary) return null;
        const base: i128 = if (binary or eq(f.from, "iec")) 1024 else 1000;
        const d = Decimal.parse(word[0 .. word.len - 1]) orelse return null;
        const n = d.coefficient * std.math.pow(i128, base, @intCast(index.? + 1));
        const divisor = std.math.pow(i128, 10, d.places);
        if (!eq(f.to, "none") and @rem(n, divisor) != 0) return null;
        const magnitude = (@abs(n) + @abs(divisor) - 1) / @abs(divisor);
        if (magnitude > std.math.maxInt(u64)) return null;
        return if (n < 0) -@as(i128, @intCast(magnitude)) else @intCast(magnitude);
    }

    fn render(f: Format, n: i128, out: *std.Io.Writer) c.Error!void {
        if (n < 0) try out.writeByte('-');
        const magnitude = @abs(n);
        assert(magnitude <= std.math.maxInt(u64));
        const base: u128 = if (eq(f.to, "si")) 1000 else 1024;
        if (eq(f.to, "none") or magnitude < base) return out.print("{d}", .{magnitude});
        var divisor = base;
        for (units, 0..) |letter, i| {
            const whole = (magnitude + divisor - 1) / divisor;
            if (whole >= base) {
                divisor *= base;
                continue;
            }
            const tenths = (magnitude * 10 + divisor - 1) / divisor;
            assert(tenths >= 10);
            if (tenths < 100) {
                try out.print("{d}.{d}", .{ tenths / 10, tenths % 10 });
            } else try out.print("{d}", .{whole});
            try out.writeByte(if (i == 0 and base == 1000) 'k' else letter);
            if (eq(f.to, "iec-i")) try out.writeByte('i');
            return;
        }
        return error.Limit;
    }

    fn field(f: Format, word: Bytes, out: *std.Io.Writer) c.Error!void {
        assert(word.len <= max_len);
        var buf: [32]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try f.render(f.amount(word) orelse return error.Unsupported, &w);
        const pad = @as(u32, @intCast(@abs(f.padding))) -| w.end -| f.suffix.len;
        if (f.padding > 0) try out.splatByteAll(' ', pad);
        try out.writeAll(w.buffered());
        try out.writeAll(f.suffix);
        if (f.padding < 0) try out.splatByteAll(' ', pad);
    }

    fn write(f: Format, ctx: c.Context) c.Error!u8 {
        assert(ctx.args.len <= max_len);
        assert(ctx.stdin.len <= max_len);
        for (f.args) |arg| {
            try f.field(arg, ctx.out);
            try ctx.out.writeByte('\n');
        }
        if (f.args.len > 0) return 0;
        assert(f.args.len <= 0);
        var rest = ctx.stdin;
        while (rest.len > 0) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const line = rest[0..end];
            const split = std.mem.findAny(u8, line, " \t") orelse line.len;
            try f.field(line[0..split], ctx.out);
            try ctx.out.writeAll(line[split..]);
            if (end == rest.len) break;
            try ctx.out.writeByte('\n');
            rest = rest[end + 1 ..];
        }
        return 0;
    }
};

const Command = union(enum) {
    expr: Operand,
    factor: Factor,
    numfmt: Format,
    paths: Paths,
    seq: Sequence,

    fn parse(name: Bytes, args: c.Args) ?Command {
        assert(args.len <= max_len);
        assert(name.len <= max_len);
        const base = eq(name, "basename");
        if (base or eq(name, "dirname")) {
            return .{ .paths = Paths.parse(args, base) orelse return null };
        }
        if (eq(name, "expr")) return .{ .expr = expression(args) orelse return null };
        if (eq(name, "factor")) return .{ .factor = Factor.parse(args) orelse return null };
        if (eq(name, "numfmt")) return .{ .numfmt = Format.parse(args) orelse return null };
        if (eq(name, "seq")) return .{ .seq = Sequence.parse(args) orelse return null };
        return null;
    }
};

pub fn accepts(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    return Command.parse(name, args) != null;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(name.len <= max_len);
    switch (Command.parse(name, ctx.args) orelse return error.Unsupported) {
        .expr => |v| return v.write(ctx),
        .factor => |f| return f.write(ctx),
        .numfmt => |f| return f.write(ctx),
        .paths => |p| return p.write(ctx.out),
        .seq => |s| return s.write(ctx.out),
    }
}
