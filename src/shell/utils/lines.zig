//! SH-012. Finite stdin filters, after GNU coreutils 9.7 and util-linux 2.41.5.
//! No locale or terminal state. Table layout and paragraph wrapping use byte widths.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const c = @import("context.zig");
const mem = std.mem;
const Str = []const u8;
const blank = " \t";
const max_input = 16 << 20;

pub const names = [_]Str{
    "sort", "uniq", "wc",    "head",   "tail",     "cut",  "tr",     "rev",
    "tac",  "nl",   "paste", "expand", "unexpand", "fold", "column", "fmt",
};

fn eq(a: Str, b: Str) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return mem.eql(u8, a, b);
}

fn has(bytes: Str, byte: u8) bool {
    assert(bytes.len <= max_len);
    return mem.findScalar(u8, bytes, byte) != null;
}

fn number(s: Str) ?u32 {
    assert(s.len <= max_len);
    if (s.len == 0) return null;
    assert(s.len != 0);
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const Options = struct {
    flags: [128]bool = @splat(false),
    values: [26]Str = @splat(""),
    operands: [2]Str = @splat(""),
    count: u32 = 0,
    end: u8 = '\n',
    width: u32 = 0,
    key: Key = .{},

    fn value(o: *const Options, ch: u8, fallback: Str) Str {
        assert(o.key.start >= 1);
        assert(fallback.len <= max_len);
        return if (o.flags[ch]) o.values[ch - 'a'] else fallback;
    }
};

// Share the option scanner, but compile only the selected validator and filter on first use.
const Command = struct {
    flags: [2]Str,
    check: *const fn (*Options) bool,
    apply: *const fn (c.Context, *const Options) c.Error!u8,

    fn from(comptime name: Str) Command {
        const Impl = struct {
            fn check(o: *Options) bool {
                assert(o.key.start >= 1);
                return validate(name, o);
            }

            fn apply(ctx: c.Context, o: *const Options) c.Error!u8 {
                assert(ctx.args.len <= max_len);
                assert(ctx.stdin.len <= max_len);
                return execute(name, ctx, o);
            }
        };
        return .{ .flags = grammar(name), .check = Impl.check, .apply = Impl.apply };
    }
};

const commands = blk: {
    @setEvalBranchQuota(10000);
    var entries: [names.len]Command = undefined;
    for (names, 0..) |name, i| entries[i] = Command.from(name);
    break :blk entries;
};

// The first string lists switches and the second lists flags that consume a value.
fn grammar(comptime name: Str) [2]Str {
    if (eq(name, "sort")) return .{ "bfnrsuzC", "kt" };
    if (eq(name, "uniq")) return .{ "cdiuz", "fsw" };
    if (eq(name, "wc")) return .{ "clmwL", "" };
    if (eq(name, "head") or eq(name, "tail")) return .{ "qz", "nc" };
    if (eq(name, "cut")) return .{ "sz", "bcdf" };
    if (eq(name, "tr")) return .{ "cCdst", "" };
    if (eq(name, "nl")) return .{ "", "bnisvw" };
    if (eq(name, "paste")) return .{ "sz", "d" };
    if (eq(name, "expand")) return .{ "i", "t" };
    if (eq(name, "unexpand")) return .{ "a", "t" };
    if (eq(name, "fold")) return .{ "bs", "w" };
    if (eq(name, "fmt")) return .{ "su", "w" };
    if (eq(name, "column")) return .{ "t", "s" };
    if (eq(name, "rev") or eq(name, "tac")) return .{ "", "" };
    @compileError("missing option grammar for " ++ name);
}

fn parse(name: Str, args: c.Args, o: *Options) ?*const Command {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    for (names, &commands) |key, *cmd| {
        if (!eq(name, key)) continue;
        if (!scan(name, cmd.flags, args, o) or !cmd.check(o)) return null;
        return cmd;
    }
    return null;
}

fn scan(name: Str, flags: [2]Str, args: c.Args, o: *Options) bool {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    const switches, const values = flags;
    const ends = eq(name, "head") or eq(name, "tail");
    var options = true;
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and eq(arg, "--")) {
            options = false;
            continue;
        }
        if (!options or arg.len < 2 or arg[0] != '-') {
            if (eq(name, "tr")) {
                if (o.count == 2) return false;
                assert(o.count != 2);
                o.operands[o.count] = arg;
            } else if (!eq(arg, "-") or (o.count != 0 and !eq(name, "paste"))) return false;
            o.count += 1;
            continue;
        }
        if (i == 0 and (ends or eq(name, "fold") or eq(name, "fmt")) and number(arg[1..]) != null) {
            const ch: u8 = if (ends) 'n' else 'w';
            o.flags[ch] = true;
            o.values[ch - 'a'] = arg[1..];
            continue;
        }
        if (ends and arg[1] == '-') {
            if (!longEnd(args, &i, o)) return false;
            continue;
        }
        for (arg[1..], 2..) |ch, next| {
            if (has(switches, ch)) {
                o.flags[ch] = true;
                continue;
            }
            if (!has(values, ch) or o.flags[ch]) return false;
            o.flags[ch] = true;
            const v = if (next < arg.len) arg[next..] else blk: {
                i += 1;
                if (i == args.len) return false;
                break :blk args[i];
            };
            o.values[ch - 'a'] = v;
            break;
        }
    }
    if (o.flags['z']) o.end = 0;
    if (ends) {
        if (o.flags['n'] and o.flags['c']) return false;
        const n = o.value('n', o.value('c', "10"));
        if (n.len == 0) return false;
        o.width = number(if (has("+-", n[0])) n[1..] else n) orelse return false;
    }
    return true;
}

/// Reads one of head's and tail's long options, `--bytes`, `--lines`, `--quiet`,
/// `--silent` and `--zero-terminated`, with its value after `=` or in the next argument.
fn longEnd(args: c.Args, i: *u32, o: *Options) bool {
    assert(i.* < args.len);
    assert(args[i.*].len > 2);
    const arg = args[i.*];
    const eq_at = std.mem.findScalar(u8, arg, '=');
    const flag = arg[0 .. eq_at orelse arg.len];
    if (eq(flag, "--quiet") or eq(flag, "--silent") or eq(flag, "--zero-terminated")) {
        if (eq_at != null) return false;
        o.flags[if (flag[2] == 'z') 'z' else 'q'] = true;
        return true;
    }
    const ch: u8 = if (eq(flag, "--bytes")) 'c' else if (eq(flag, "--lines")) 'n' else return false;
    if (o.flags[ch]) return false;
    o.flags[ch] = true;
    o.values[ch - 'a'] = if (eq_at) |k| arg[k + 1 ..] else blk: {
        i.* += 1;
        if (i.* == args.len) return false;
        break :blk args[i.*];
    };
    return true;
}

fn validate(comptime name: Str, o: *Options) bool {
    assert(o.key.start >= 1);
    if (comptime eq(name, "sort")) {
        if (o.value('t', " ").len != 1) return false;
        if (o.flags['k']) o.key = Key.parseKey(o.value('k', "")) orelse return false;
        if (o.key.numeric or o.key.reverse) {
            // Explicit key modifiers replace global ordering except for the tie break.
            o.flags['n'] = false;
            o.flags['b'] = false;
            o.flags['f'] = false;
        }
        return true;
    } else if (comptime eq(name, "uniq")) {
        for ("fsw") |ch| if (number(o.value(ch, "0")) == null) return false;
        return true;
    } else if (comptime eq(name, "cut")) {
        var ranges: Ranges = .{};
        return ranges.parseList(o);
    } else if (comptime eq(name, "tr")) {
        var map: Translation = .{};
        return map.prepare(o);
    } else if (comptime eq(name, "paste")) {
        var list: Set = .{};
        return list.expand(o.value('d', "\t"), true);
    } else if (comptime eq(name, "column")) {
        return o.flags['t'] and o.value('s', " ").len > 0;
    } else if (comptime eq(name, "nl")) {
        const style = o.value('b', "t");
        if (style.len != 1 or !has("atn", style[0])) return false;
        const format = o.value('n', "rn");
        if (!eq(format, "rn") and !eq(format, "ln") and !eq(format, "rz")) return false;
        for ("iv") |ch| if (number(o.value(ch, "1")) == null) return false;
        o.width = number(o.value('w', "6")) orelse return false;
    } else if (comptime eq(name, "expand") or eq(name, "unexpand")) {
        o.width = number(o.value('t', "8")) orelse return false;
    } else if (comptime eq(name, "fold") or eq(name, "fmt")) {
        const width = if (comptime eq(name, "fold")) "80" else "75";
        o.width = number(o.value('w', width)) orelse return false;
    } else return true;
    return o.width > 0 and o.width <= 4096;
}

pub fn accepts(name: Str, args: c.Args) bool {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    var o: Options = .{};
    return parse(name, args, &o) != null;
}

/// A dash as an option value does not occupy the single input slot.
pub fn acceptsFile(name: Str, args: c.Args) bool {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    var o: Options = .{};
    return parse(name, args, &o) != null and o.count == 0;
}

pub fn run(name: Str, ctx: c.Context) c.Error!u8 {
    assert(name.len <= max_len);
    assert(ctx.args.len <= max_len);
    var options: Options = .{};
    const cmd = parse(name, ctx.args, &options) orelse return error.Unsupported;
    if (ctx.stdin.len > max_input) return error.Limit;
    return cmd.apply(ctx, &options);
}

fn execute(comptime name: Str, ctx: c.Context, o: *const Options) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    if (comptime eq(name, "sort")) return sort(ctx, o);
    if (comptime eq(name, "uniq")) {
        try unique(ctx, o);
    } else if (comptime eq(name, "wc")) {
        try counts(ctx, o);
    } else if (comptime eq(name, "head") or eq(name, "tail")) {
        try sliceEnds(ctx, o, comptime eq(name, "tail"));
    } else if (comptime eq(name, "cut")) {
        try cut(ctx, o);
    } else if (comptime eq(name, "tr")) {
        try translate(ctx, o);
    } else if (comptime eq(name, "rev")) {
        try reverse(ctx);
    } else if (comptime eq(name, "tac")) {
        try tac(ctx);
    } else if (comptime eq(name, "nl")) {
        try numbered(ctx, o);
    } else if (comptime eq(name, "paste")) {
        try paste(ctx, o);
    } else if (comptime eq(name, "expand") or eq(name, "unexpand")) {
        try tabs(ctx, o, comptime eq(name, "expand"));
    } else if (comptime eq(name, "fold")) {
        try fold(ctx, o);
    } else if (comptime eq(name, "column")) {
        try table(ctx, o);
    } else {
        comptime std.debug.assert(eq(name, "fmt"));
        try formatText(ctx, o);
    }
    return 0;
}

const Lines = struct {
    rest: Str,
    end: u8 = '\n',

    fn next(it: *Lines) ?Str {
        assert(it.rest.len <= max_len);
        if (it.rest.len == 0) return null;
        assert(it.rest.len != 0);
        const line, it.rest = mem.cutScalar(u8, it.rest, it.end) orelse .{ it.rest, "" };
        return line;
    }
};

fn records(input: Str, end: u8) u32 {
    assert(input.len <= max_len);
    if (input.len == 0) return 0;
    assert(input.len != 0);
    return @intCast(mem.countScalar(u8, input, end) + @intFromBool(input[input.len - 1] != end));
}

fn sliceEnds(ctx: c.Context, o: *const Options, tail: bool) c.Error!void {
    assert(ctx.args.len <= max_len);
    const n = o.value('n', o.value('c', "10"));
    const backwards = if (tail) n[0] != '+' else n[0] == '-';
    const count = if (tail and !backwards) o.width -| 1 else o.width;
    const input = ctx.stdin;
    var at: u32 = if (backwards) @intCast(input.len) else 0;
    if (o.flags['c']) {
        at = if (backwards) at -| count else @intCast(@min(input.len, count));
    } else if (backwards) {
        // The last byte belongs to the last record, even if it is a delimiter.
        for (0..count) |_| {
            if (at == 0) break;
            assert(at != 0);
            const prev = mem.findScalarLast(u8, input[0 .. at - 1], o.end) orelse {
                at = 0;
                break;
            };
            at = @intCast(prev + 1);
        }
    } else {
        var it = Lines{ .rest = input, .end = o.end };
        for (0..count) |_| _ = it.next() orelse break;
        at = @intCast(input.len - it.rest.len);
    }
    std.debug.assert(at <= input.len);
    try ctx.out.writeAll(if (tail) input[at..] else input[0..at]);
}

const Key = struct {
    start: u32 = 1,
    stop: u32 = 0,
    numeric: bool = false,
    reverse: bool = false,

    fn parseKey(s: Str) ?Key {
        assert(s.len <= max_len);
        const fields = mem.trimEnd(u8, s, "nr");
        assert(fields.len <= s.len);
        const modifiers = s[fields.len..];
        const a, const b = mem.cutScalar(u8, fields, ',') orelse .{ fields, "0" };
        const start = number(a) orelse return null;
        const stop = number(b) orelse return null;
        if (start == 0 or (has(fields, ',') and stop < start)) return null;
        return .{
            .start = start,
            .stop = stop,
            .numeric = has(modifiers, 'n'),
            .reverse = has(modifiers, 'r'),
        };
    }

    fn select(o: *const Options, line: Str) Str {
        assert(o.key.start >= 1);
        var prefix: u32 = @intCast(line.len);
        var pos: u32 = 0;
        var index: u32 = 1;
        while (pos < line.len) : (index += 1) {
            if (index == o.key.start) prefix = pos;
            if (index == o.key.start and o.key.stop == 0) break;
            if (o.flags['t']) {
                const delim = o.value('t', "")[0];
                pos = @intCast(mem.findScalarPos(u8, line, pos, delim) orelse line.len);
            } else {
                while (pos < line.len and has(blank, line[pos])) pos += 1;
                assert(pos <= line.len);
                while (pos < line.len and !has(blank, line[pos])) pos += 1;
            }
            if (index == o.key.stop or pos == line.len) break;
            if (o.flags['t']) pos += 1;
        }
        std.debug.assert(prefix <= pos);
        const key = line[prefix..if (o.key.stop == 0) line.len else pos];
        return if (o.flags['b']) mem.trimStart(u8, key, blank) else key;
    }
};

// Numeric sort compares decimal prefixes exactly, even beyond machine precision.
const Decimal = struct {
    negative: bool,
    whole: Str,
    fraction: Str,

    fn read(s: Str) Decimal {
        assert(s.len <= max_len);
        const trimmed = mem.trimStart(u8, s, blank);
        assert(trimmed.len <= s.len);
        const digits = mem.cutPrefix(u8, trimmed, "-") orelse trimmed;
        var i: u32 = 0;
        while (i < digits.len and std.ascii.isDigit(digits[i])) i += 1;
        const whole = mem.trimStart(u8, digits[0..i], "0");
        var fraction: Str = "";
        if (i < digits.len and digits[i] == '.') {
            const start = i + 1;
            i = start;
            while (i < digits.len and std.ascii.isDigit(digits[i])) i += 1;
            fraction = mem.trimEnd(u8, digits[start..i], "0");
        }
        return .{
            .negative = digits.len != trimmed.len and whole.len + fraction.len != 0,
            .whole = whole,
            .fraction = fraction,
        };
    }

    fn order(a: Decimal, b: Decimal) std.math.Order {
        assert(a.whole.len <= max_len);
        assert(a.fraction.len <= max_len);
        if (a.negative != b.negative) return if (a.negative) .lt else .gt;
        var cmp = std.math.order(a.whole.len, b.whole.len);
        if (cmp == .eq) cmp = mem.order(u8, a.whole, b.whole);
        if (cmp == .eq) cmp = mem.order(u8, a.fraction, b.fraction);
        return if (a.negative) cmp.invert() else cmp;
    }
};

fn compare(o: *const Options, a: Str, b: Str) std.math.Order {
    assert(o.key.start >= 1);
    assert(a.len <= max_len);
    const x = Key.select(o, a);
    const y = Key.select(o, b);
    var cmp: std.math.Order = .eq;
    if (o.flags['n'] or o.key.numeric) {
        cmp = Decimal.read(x).order(Decimal.read(y));
    } else if (o.flags['f']) {
        for (0..@min(x.len, y.len)) |i| {
            cmp = std.math.order(std.ascii.toUpper(x[i]), std.ascii.toUpper(y[i]));
            if (cmp != .eq) break;
        }
        if (cmp == .eq) cmp = std.math.order(x.len, y.len);
    } else cmp = mem.order(u8, x, y);
    if (cmp == .eq and !o.flags['u'] and !o.flags['s']) {
        cmp = mem.order(u8, a, b);
    } else if (o.key.reverse or o.key.numeric) return if (o.key.reverse) cmp.invert() else cmp;
    return if (o.flags['r']) cmp.invert() else cmp;
}

fn less(o: *const Options, a: Str, b: Str) bool {
    assert(o.key.start >= 1);
    assert(a.len <= max_len);
    // Each row borrows a distinct start in stdin. Break ties in input order, even for -r.
    // Keep this out of compare so -u and -C still recognize equal keys.
    const order = compare(o, a, b);
    if (order == .eq) return @intFromPtr(a.ptr) < @intFromPtr(b.ptr);
    return order == .lt;
}

// A column needs 256 buckets. Use radix passes only with at least as many rows.
fn fixedSort(ctx: c.Context, end: u8, rows: []Str) c.Error!bool {
    assert(rows.len <= max_len);
    const input = ctx.stdin;
    if (rows.len < 256 or input.len % rows.len != 0) return false;
    const width: u32 = @intCast(input.len / rows.len);
    // Cap passes at two per heap level. Long records favor early comparison exits.
    if (width > 2 * @as(u32, std.math.log2_int(u32, @intCast(rows.len)))) return false;
    // The exact record count rules out any other separators between these ends.
    var pos = width - 1;
    while (pos < input.len) : (pos += width) if (input[pos] != end) return false;

    // Two arrays of byte offsets fit in the slice table even on wasm32.
    const offsets: []u32 = mem.bytesAsSlice(u32, mem.sliceAsBytes(rows));
    var from = offsets[0..rows.len];
    var to = offsets[rows.len..][0..rows.len];
    for (from, 0..) |*offset, i| offset.* = @intCast(i * width);
    var col = width - 1;
    while (col != 0) {
        col -= 1;
        pos = col + width;
        while (pos < input.len and input[pos] == input[col]) : (pos += width) {}
        if (pos >= input.len) continue;
        assert(pos < input.len);
        var next: [256]u32 = @splat(0);
        pos = col;
        while (pos < input.len) : (pos += width) next[input[pos]] += 1;
        var total: u32 = 0;
        for (&next) |*count| {
            const n = count.*;
            count.* = total;
            total += n;
        }
        std.debug.assert(total == rows.len);
        for (from) |offset| {
            const index = &next[input[offset + col]];
            to[index.*] = offset;
            index.* += 1;
        }
        mem.swap([]u32, &from, &to);
    }
    for (from) |offset| try ctx.out.writeAll(input[offset..][0..width]);
    return true;
}

fn sort(ctx: c.Context, o: *const Options) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    var it = Lines{ .rest = ctx.stdin, .end = o.end };
    if (o.flags['C']) {
        var prev = it.next() orelse return 0;
        while (it.next()) |line| {
            const cmp = compare(o, prev, line);
            if (cmp == .gt or (cmp == .eq and o.flags['u'])) return 1;
            prev = line;
        }
        return 0;
    }
    const rows = try ctx.allocator.alloc(Str, records(ctx.stdin, o.end));
    defer ctx.allocator.free(rows);
    const custom = o.flags['k'] or o.flags['b'] or o.flags['n'] or o.flags['f'] or o.flags['r'];
    if (!custom and !o.flags['u'] and try fixedSort(ctx, o.end, rows)) return 0;
    for (rows) |*row| row.* = it.next().?;
    std.debug.assert(it.rest.len == 0);
    std.sort.heap(Str, rows, o, less);
    for (rows, 0..) |row, i| {
        if (o.flags['u'] and i != 0 and compare(o, rows[i - 1], row) == .eq) continue;
        try ctx.out.writeAll(row);
        try ctx.out.writeByte(o.end);
    }
    return 0;
}

fn unique(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    const skip = number(o.value('s', "0")).?;
    const width = number(o.value('w', "4294967295")).?;
    const fields = number(o.value('f', "0")).?;
    var it = Lines{ .rest = ctx.stdin, .end = o.end };
    var first: Str = "";
    var prev: Str = "";
    var count: u32 = 0;
    while (true) {
        const line = it.next();
        var key = line orelse "";
        for (0..fields) |_| {
            key = mem.trimStart(u8, key, blank);
            key = key[mem.findAny(u8, key, blank) orelse key.len ..];
            if (key.len == 0) break;
            assert(key.len != 0);
        }
        key = key[@min(key.len, skip)..];
        key = key[0..@min(width, key.len)];
        const same = if (o.flags['i']) std.ascii.eqlIgnoreCase(prev, key) else eq(prev, key);
        if (count != 0 and (line == null or !same)) {
            if (!(if (count == 1) o.flags['d'] else o.flags['u'])) {
                if (o.flags['c']) try ctx.out.print("{d:>7} ", .{count});
                try ctx.out.writeAll(first);
                try ctx.out.writeByte(o.end);
            }
            count = 0;
        }
        if (line == null) break;
        if (count == 0) first = line.?;
        prev = key;
        count += 1;
    }
}

fn counts(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var n: u32 = 0;
    for ("lwmcL") |ch| {
        if (o.flags[ch]) n += 1;
    }
    var column: u32 = 0;
    var longest: u32 = 0;
    var words: u32 = 0;
    var inside = false;
    if (n == 0 or o.flags['w']) for (ctx.stdin) |ch| {
        const word = !std.ascii.isWhitespace(ch);
        if (word and !inside) words += 1;
        inside = word;
    };
    if (o.flags['L']) for (ctx.stdin) |ch| {
        switch (ch) {
            '\r', '\n', 12 => column = 0,
            '\t' => column += 8 - column % 8,
            else => if (std.ascii.isPrint(ch)) {
                column += 1;
            },
        }
        longest = @max(longest, column);
    };
    const chars = if (o.flags['m'])
        std.unicode.utf8CountCodepoints(ctx.stdin) catch ctx.stdin.len
    else
        0;
    const lines = if (n == 0 or o.flags['l']) mem.countScalar(u8, ctx.stdin, '\n') else 0;
    const values = [_]u64{ lines, words, chars, ctx.stdin.len, longest };
    const width = if (n == 1) 1 else if (ctx.input_name != null)
        std.fmt.count("{d}", .{ctx.stdin.len})
    else
        7;
    var first = true;
    for ("lwmcL", values) |ch, v| {
        if (!(if (n == 0) has("lwc", ch) else o.flags[ch])) continue;
        if (!first) try ctx.out.writeByte(' ');
        try ctx.out.print("{d:>[1]}", .{ v, width });
        first = false;
    }
    if (ctx.input_name) |path| try ctx.out.print(" {s}", .{path});
    if (o.count != 0) try ctx.out.writeAll(" -");
    try ctx.out.writeByte('\n');
}

const Ranges = struct {
    spans: [64][2]u32 = undefined,
    len: u32 = 0,

    fn parseList(r: *Ranges, o: *const Options) bool {
        assert(r.len <= r.spans.len);
        assert(o.key.start >= 1);
        if (o.flags['f']) {
            if (o.flags['b'] or o.flags['c'] or o.value('d', "\t").len != 1) return false;
        } else if (o.flags['b'] == o.flags['c'] or o.flags['s'] or o.flags['d']) return false;
        const list = o.value('f', o.value('c', o.value('b', "")));
        var it = mem.splitScalar(u8, list, ',');
        while (it.next()) |span| {
            if (r.len == r.spans.len or eq(span, "-")) return false;
            const left, const right = mem.cutScalar(u8, span, '-') orelse .{ span, span };
            if (span.len == 0) return false;
            assert(span.len != 0);
            const lo = if (left.len == 0) 1 else number(left) orelse return false;
            const hi = if (right.len == 0) 0xffffffff else number(right) orelse return false;
            if (lo == 0 or lo > hi) return false;
            r.spans[r.len] = .{ lo, hi };
            r.len += 1;
        }
        return true;
    }

    fn selected(r: *const Ranges, index: u32) bool {
        assert(r.len <= r.spans.len);
        for (r.spans[0..r.len]) |span| if (span[0] <= index and index <= span[1]) return true;
        return false;
    }
};

fn cut(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var ranges: Ranges = .{};
    if (!ranges.parseList(o)) return error.Unsupported;
    const delimiter = o.value('d', "\t")[0];
    var it = Lines{ .rest = ctx.stdin, .end = o.end };
    while (it.next()) |line| {
        if (!o.flags['f']) {
            for (line, 1..) |ch, i| if (ranges.selected(@intCast(i))) try ctx.out.writeByte(ch);
        } else if (!has(line, delimiter)) {
            if (o.flags['s']) continue;
            try ctx.out.writeAll(line);
        } else {
            var fields = mem.splitScalar(u8, line, delimiter);
            var index: u32 = 0;
            var first = true;
            while (fields.next()) |field| {
                index += 1;
                if (!ranges.selected(index)) continue;
                if (!first) try ctx.out.writeByte(delimiter);
                first = false;
                try ctx.out.writeAll(field);
            }
        }
        try ctx.out.writeByte(o.end);
    }
}

const Set = struct {
    data: [512]u8 = undefined,
    len: u32 = 0,

    fn append(s: *Set, ch: u8) bool {
        assert(s.len <= s.data.len);
        if (s.len == s.data.len) return false;
        assert(s.len != s.data.len);
        s.data[s.len] = ch;
        s.len += 1;
        return true;
    }

    fn expand(s: *Set, input: Str, delimiters: bool) bool {
        assert(s.len <= s.data.len);
        assert(input.len <= max_len);
        var rest = input;
        while (rest.len > 0) {
            if (!delimiters and mem.startsWith(u8, rest, "[:")) {
                const class, rest = mem.cut(u8, rest[2..], ":]") orelse return false;
                const before = s.len;
                for (0..128) |i| {
                    const ch: u8 = @intCast(i);
                    if (matches(class, ch) and !s.append(ch)) return false;
                }
                if (s.len == before) return false;
                assert(s.len != before);
                continue;
            }
            if (!delimiters and rest[0] == '[' and (has(rest, '*') or has(rest, '='))) return false;
            const lo = decode(&rest) orelse return false;
            if (!delimiters and rest.len > 1 and rest[0] == '-') {
                rest = rest[1..];
                const hi = decode(&rest) orelse return false;
                if (hi < lo) return false;
                for (lo..@as(u32, hi) + 1) |i| if (!s.append(@intCast(i))) return false;
            } else if (!s.append(lo)) return false;
        }
        return true;
    }

    fn decode(rest: *Str) ?u8 {
        assert(rest.len <= max_len);
        const ch = rest.*[0];
        rest.* = rest.*[1..];
        if (ch != '\\') return ch;
        if (rest.len == 0) return null;
        assert(rest.len != 0);
        var n: u16 = 0;
        var i: u32 = 0;
        while (i < 3 and i < rest.len and has("01234567", rest.*[i])) : (i += 1) {
            n = n * 8 + (rest.*[i] - '0');
        }
        if (i > 0) {
            rest.* = rest.*[i..];
            return std.math.cast(u8, n);
        }
        const esc = rest.*[0];
        rest.* = rest.*[1..];
        const idx = mem.findScalar(u8, "abfnrtv", esc) orelse return esc;
        return "\x07\x08\x0c\n\r\t\x0b"[idx];
    }

    fn matches(class: Str, ch: u8) bool {
        assert(class.len <= max_len);
        if (eq(class, "lower")) return std.ascii.isLower(ch);
        if (eq(class, "upper")) return std.ascii.isUpper(ch);
        if (eq(class, "alpha")) return std.ascii.isAlphabetic(ch);
        if (eq(class, "alnum")) return std.ascii.isAlphanumeric(ch);
        if (eq(class, "digit")) return std.ascii.isDigit(ch);
        if (eq(class, "xdigit")) return std.ascii.isHex(ch);
        if (eq(class, "space")) return std.ascii.isWhitespace(ch);
        if (eq(class, "blank")) return has(blank, ch);
        if (eq(class, "cntrl")) return !std.ascii.isPrint(ch);
        if (eq(class, "print")) return std.ascii.isPrint(ch);
        if (eq(class, "graph")) return std.ascii.isPrint(ch) and ch != ' ';
        if (eq(class, "punct")) {
            return std.ascii.isPrint(ch) and ch != ' ' and !std.ascii.isAlphanumeric(ch);
        }
        return false;
    }
};

const Translation = struct {
    map: [256]?u8 = undefined,
    squeeze: [256]bool = @splat(false),

    fn prepare(t: *Translation, o: *const Options) bool {
        assert(o.key.start >= 1);
        const del = o.flags['d'];
        const sq = o.flags['s'];
        if (o.count == 0 or (del and sq != (o.count == 2))) return false;
        if (!del and !sq and o.count != 2) return false;
        if (!del and mem.find(u8, o.operands[1], "[:") != null) {
            const up = eq(o.operands[0], "[:lower:]") and eq(o.operands[1], "[:upper:]");
            const down = eq(o.operands[0], "[:upper:]") and eq(o.operands[1], "[:lower:]");
            if (!up and !down) return false;
        }
        var a: Set = .{};
        var b: Set = .{};
        if (!a.expand(o.operands[0], false) or !b.expand(o.operands[1], false)) return false;
        if (o.flags['c'] or o.flags['C']) {
            var inv: Set = .{};
            for (0..256) |i| {
                const ch: u8 = @intCast(i);
                if (!has(a.data[0..a.len], ch)) _ = inv.append(ch);
            }
            a = inv;
        }
        for (&t.map, 0..) |*item, i| item.* = @intCast(i);
        if (sq) {
            const set = if (o.count == 1) &a else &b;
            for (set.data[0..set.len]) |ch| t.squeeze[ch] = true;
        }
        for (a.data[0..a.len], 0..) |ch, i| {
            if (del) t.map[ch] = null else if (o.count == 2) {
                if (o.flags['t'] and i >= b.len) break;
                if (b.len == 0) return false;
                assert(b.len != 0);
                assert(b.len != 0);
                t.map[ch] = b.data[@min(i, b.len - 1)];
            }
        }
        return true;
    }
};

fn translate(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var t: Translation = .{};
    if (!t.prepare(o)) return error.Unsupported;
    var prev: ?u8 = null;
    for (ctx.stdin) |byte| {
        const ch = t.map[byte] orelse continue;
        if (prev == ch and t.squeeze[ch]) continue;
        try ctx.out.writeByte(ch);
        prev = ch;
    }
}

fn reverse(ctx: c.Context) c.Error!void {
    assert(ctx.args.len <= max_len);
    // Reversal preserves byte length, including a missing final newline.
    if (ctx.stdin.len > ctx.out.unusedCapacityLen()) return error.Limit;
    const output = try ctx.out.writableSlice(ctx.stdin.len);
    var it = Lines{ .rest = ctx.stdin };
    var offset: u32 = 0;
    while (it.next()) |line| {
        const dest = output[offset..][0..line.len];
        var end: u32 = @intCast(line.len);
        while (end != 0) {
            var start = end - 1;
            if (line[start] < 128) {
                dest[line.len - end] = line[start];
                end = start;
                continue;
            }
            while (start != 0 and end - start < 4 and line[start] & 0xc0 == 0x80) start -= 1;
            if (end - start > 1 and !std.unicode.utf8ValidateSlice(line[start..end])) {
                start = end - 1;
            }
            @memcpy(dest[line.len - end ..][0 .. end - start], line[start..end]);
            end = start;
        }
        offset += @intCast(line.len);
        if (offset < output.len) {
            output[offset] = '\n';
            offset += 1;
        }
    }
    std.debug.assert(offset == output.len);
}

fn tac(ctx: c.Context) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var rest = ctx.stdin;
    while (rest.len > 0) {
        const index = mem.findScalarLast(u8, rest[0 .. rest.len - 1], '\n');
        const start = if (index) |i| i + 1 else 0;
        try ctx.out.writeAll(rest[start..]);
        rest = rest[0..start];
    }
}

fn numbered(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    const style = o.value('b', "t")[0];
    const sep = o.value('s', "\t");
    const format = o.value('n', "rn");
    const step = number(o.value('i', "1")).?;
    const start = number(o.value('v', "1")).?;
    var current: u64 = start;
    var body = true;
    var it = Lines{ .rest = ctx.stdin };
    while (it.next()) |line| {
        if (eq(line, "\\:") or eq(line, "\\:\\:") or eq(line, "\\:\\:\\:")) {
            body = line.len == 4;
            if (line.len == 6) current = start;
            try ctx.out.writeByte('\n');
            continue;
        }
        if (body and (style == 'a' or (style == 't' and line.len != 0))) {
            var buf: [20]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{current}) catch unreachable;
            const pad = o.width -| text.len;
            if (format[0] == 'r') try ctx.out.splatByteAll(if (format[1] == 'z') '0' else ' ', pad);
            try ctx.out.writeAll(text);
            if (format[0] == 'l') try ctx.out.splatByteAll(' ', pad);
            try ctx.out.writeAll(sep);
            current += step;
        } else try ctx.out.splatByteAll(' ', o.width + sep.len);
        try ctx.out.writeAll(line);
        try ctx.out.writeByte('\n');
    }
}

fn paste(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var list: Set = .{};
    if (!list.expand(o.value('d', "\t"), true)) return error.Unsupported;
    if (list.len == 0) _ = list.append(0);
    const serial = o.flags['s'];
    const columns = @max(1, o.count);
    var it = Lines{ .rest = ctx.stdin, .end = o.end };
    var i: u32 = 0;
    while (it.rest.len != 0 or (!serial and i != 0)) {
        if (i != 0) {
            const delim = list.data[(i - 1) % list.len];
            if (delim != 0) try ctx.out.writeByte(delim);
        }
        try ctx.out.writeAll(it.next() orelse "");
        i += 1;
        if (!serial and i == columns) {
            try ctx.out.writeByte(o.end);
            i = 0;
        }
    }
    if (serial) try ctx.out.splatByteAll(o.end, columns);
}

fn tabs(ctx: c.Context, o: *const Options, expand: bool) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    const all = if (expand) !o.flags['i'] else o.flags['a'] or o.flags['t'];
    var initial = true;
    var pos: u64 = 0;
    var spaces: u32 = 0;
    for (ctx.stdin) |ch| {
        const distance: u32 = @intCast(o.width - pos % o.width);
        if (ch == '\t' and (initial or all)) {
            if (expand) try ctx.out.splatByteAll(' ', distance) else try ctx.out.writeByte('\t');
            pos += distance;
            spaces = 0;
            continue;
        }
        if (!expand and ch == ' ' and (initial or all)) {
            pos += 1;
            spaces += 1;
            if (distance == 1 and spaces > 1) {
                try ctx.out.writeByte('\t');
                spaces = 0;
            } else if (distance == 1) {
                try ctx.out.writeByte(' ');
                spaces = 0;
            }
            continue;
        }
        try ctx.out.splatByteAll(' ', spaces);
        spaces = 0;
        try ctx.out.writeByte(ch);
        if (!has(blank, ch)) initial = ch == '\n';
        pos = switch (ch) {
            '\n' => 0,
            8 => pos -| 1,
            else => pos + 1,
        };
    }
    try ctx.out.splatByteAll(' ', spaces);
}

fn fold(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var start: u32 = 0;
    var pos: u32 = 0;
    var split: u32 = 0;
    var i: u32 = 0;
    while (i < ctx.stdin.len) : (i += 1) {
        const ch = ctx.stdin[i];
        if (ch == '\n') {
            try ctx.out.writeAll(ctx.stdin[start .. i + 1]);
            start = i + 1;
            pos = 0;
            continue;
        }
        const next = if (o.flags['b']) pos + 1 else switch (ch) {
            '\t' => pos + 8 - pos % 8,
            '\r' => 0,
            8 => pos -| 1,
            else => pos + 1,
        };
        if (next > o.width and i > start) {
            const boundary = if (o.flags['s'] and split > start) split else i;
            try ctx.out.writeAll(ctx.stdin[start..boundary]);
            try ctx.out.writeByte('\n');
            start = boundary;
            i = boundary - 1;
            pos = 0;
            continue;
        }
        if (has(blank, ch)) split = i + 1;
        pos = next;
    }
    try ctx.out.writeAll(ctx.stdin[start..]);
}

fn table(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var widths: [128]u32 = @splat(0);
    var columns: u32 = 0;
    const separators = o.value('s', blank);
    for (0..2) |pass| {
        var it = Lines{ .rest = ctx.stdin };
        while (it.next()) |line| {
            if (mem.trim(u8, line, blank).len == 0) continue;
            var fields = mem.splitAny(u8, line, separators);
            var i: u32 = 0;
            while (fields.next()) |field| {
                if (!o.flags['s'] and field.len == 0) continue;
                if (i == widths.len) return error.Limit;
                assert(i != widths.len);
                if (pass == 0) {
                    widths[i] = @max(widths[i], @as(u32, @intCast(field.len)));
                    columns = @max(columns, i + 1);
                } else {
                    if (i > 0) try ctx.out.writeAll("  ");
                    try ctx.out.writeAll(field);
                    if (i + 1 < columns) try ctx.out.splatByteAll(' ', widths[i] - field.len);
                }
                i += 1;
            }
            if (pass == 1) {
                while (i < columns) : (i += 1) {
                    try ctx.out.writeAll("  ");
                    if (i + 1 < columns) try ctx.out.splatByteAll(' ', widths[i]);
                }
                try ctx.out.writeByte('\n');
            }
        }
    }
}

const Word = struct {
    text: Str,
    gap: u32,
    next: u32 = 0,
    width: u32 = 0,
    cost: u64 = std.math.maxInt(u64),
};

const Layout = struct {
    indent: u32 = 0,
    tabbed: bool = false,
    previous: u32 = 0,

    fn space(layout: Layout, ctx: c.Context, from: u32, to: u32) c.Error!void {
        std.debug.assert(from <= to);
        var start = from;
        // GNU fmt retains tab stops only when a tab saves at least one byte.
        // The psh builtin instead counts each input tab as one space.
        if (layout.tabbed and from + 1 < to - to % 8) {
            try ctx.out.splatByteAll('\t', to / 8 - from / 8);
            start = to - to % 8;
        }
        std.debug.assert(start <= to);
        try ctx.out.splatByteAll(' ', to - start);
    }
};

// GNU coreutils v9.7 src/fmt.c flush_paragraph favors later breaks by nine points per line.
fn splitPoint(words: []const Word) u32 {
    std.debug.assert(words.len > 0);
    var split: u32 = @intCast(words.len);
    var best: u64 = std.math.maxInt(u64);
    var i = words[0].next;
    while (i < words.len) : (i = words[i].next) {
        const next = words[i].next;
        std.debug.assert(next > i);
        const cost = words[i].cost - if (next == words.len) 0 else words[next].cost;
        if (cost < best) {
            best = cost;
            split = i;
        }
        best +|= 9;
    }
    return split;
}

// Minimize squared shortfall and raggedness, without GNU's punctuation penalties.
fn paragraph(ctx: c.Context, words: []Word, layout: *Layout, width: u32, more: bool) c.Error!u32 {
    const goal: i64 = width * 187 / 200;
    var i: u32 = @intCast(words.len);
    while (i > 0) {
        i -= 1;
        words[i].next = 0;
        var len = layout.indent;
        for (words[i..], i + 1..) |word, next| {
            len += @intCast(word.text.len);
            if (len >= width and next != i + 1) break;
            var cost: u64 = 0;
            if (next < words.len) {
                const short = goal - len;
                const delta = @as(i64, len) - words[next].width;
                cost = words[next].cost +| @as(u64, @intCast(short * short * 100));
                if (words[next].next < words.len) cost +|= @intCast(delta * delta * 50);
            }
            if (i == 0 and layout.previous != 0) {
                const delta = @as(i64, len) - layout.previous;
                cost +|= @intCast(delta * delta * 50);
            }
            if (cost < words[i].cost or words[i].next == 0) {
                words[i].cost = cost;
                words[i].next = @intCast(next);
                words[i].width = len;
            }
            len += @intCast(word.gap);
        }
        words[i].cost +|= 4900;
        // Penalize a final line with a single short word.
        if (!more and i + 1 == words.len) words[i].cost +|= 22500 / (words[i].text.len + 2);
    }
    const split = if (more) splitPoint(words) else words.len;
    while (i < split) {
        const stop = words[i].next;
        layout.previous = words[i].width;
        std.debug.assert(stop > i);
        std.debug.assert(stop <= words.len);
        var column = layout.indent;
        try layout.space(ctx, 0, column);
        while (i < stop) : (i += 1) {
            try ctx.out.writeAll(words[i].text);
            column += @intCast(words[i].text.len);
            if (i + 1 < stop) try layout.space(ctx, column, column + words[i].gap);
            column += words[i].gap;
        }
        try ctx.out.writeByte('\n');
    }
    if (!more) layout.previous = 0;
    return i;
}

fn formatText(ctx: c.Context, o: *const Options) c.Error!void {
    assert(ctx.args.len <= max_len);
    var it = Lines{ .rest = ctx.stdin };
    var words: std.ArrayList(Word) = .empty;
    defer words.deinit(ctx.allocator);
    var layout: Layout = .{};
    var bytes: u32 = 0;
    while (it.next()) |line| {
        const content = mem.trimStart(u8, line, blank);
        assert(content.len <= line.len);
        const prefix = line[0 .. line.len - content.len];
        var column: u32 = 0;
        for (prefix) |ch| column += if (ch == '\t') 8 - column % 8 else 1;
        if (content.len == 0 or o.flags['s'] or column != layout.indent) {
            _ = try paragraph(ctx, words.items, &layout, o.width, false);
            words.clearRetainingCapacity();
            bytes = 0;
        }
        if (content.len == 0) {
            try ctx.out.writeByte('\n');
            continue;
        }
        layout.tabbed = layout.tabbed or has(line, '\t');
        layout.indent = column;
        var rest = content;
        while (rest.len > 0) {
            const word = rest[0 .. mem.findAny(u8, rest, blank) orelse rest.len];
            const suffix = rest[word.len..];
            rest = mem.trimStart(u8, suffix, blank);
            column += @intCast(word.len);
            const before = column;
            for (suffix[0 .. suffix.len - rest.len]) |ch| {
                column += if (ch == '\t') 8 - column % 8 else 1;
            }
            var gap = column - before;
            if (rest.len == 0 or o.flags['u']) {
                const sentence = has(".!?", word[word.len - 1]) and (gap > 1 or rest.len == 0);
                gap = if (sentence) 2 else 1;
            }
            // GNU reserves two sentinel slots in its 1000-word table and stores 5000 bytes.
            // A word longer than the byte window stays intact as a borrowed slice.
            while (words.items.len > 0 and (words.items.len == 998 or bytes + word.len > 5000)) {
                const n = try paragraph(ctx, words.items, &layout, o.width, true);
                std.debug.assert(n > 0);
                for (words.items[0..n]) |used| bytes -= @intCast(used.text.len);
                const tail = words.items[n..];
                @memmove(words.items[0..tail.len], tail);
                words.items.len = tail.len;
            }
            try words.append(ctx.allocator, .{ .text = word, .gap = gap });
            bytes += @intCast(word.len);
        }
    }
    _ = try paragraph(ctx, words.items, &layout, o.width, false);
}
