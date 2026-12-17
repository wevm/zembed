//! JSON values for `jq`, as jq 1.7.1 reads and prints them: objects keep insertion order,
//! and a number keeps the canonical text of its literal until arithmetic replaces it
//! (jq's decNumber literals). Parsing and printing use explicit stacks, so nesting costs
//! memory, not native stack.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Value = union(enum) {
    null,
    false,
    true,
    number: Number,
    string: Bytes,
    array: []const Value,
    object: []const Pair,

    pub fn num(f: f64) Value {
        return .{ .number = .{ .f = f } };
    }

    pub fn boolean(b: bool) Value {
        return if (b) .true else .false;
    }

    pub fn truthy(v: Value) bool {
        return v != .null and v != .false;
    }

    /// The value of a key in an object, or null.
    pub fn get(v: Value, key: Bytes) ?Value {
        assert(key.len <= max_len);
        assert(v == .object);
        for (v.object) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
        return null;
    }
};

pub const Pair = struct { key: Bytes, value: Value };

/// A number: its value, and the canonical text of the literal it came from, if any.
pub const Number = struct { f: f64, lit: ?Bytes = null };

/// jq's name for a value's type.
pub fn typeName(v: Value) Bytes {
    return switch (v) {
        .null => "null",
        .false, .true => "boolean",
        .number => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

pub const ParseError = error{ OutOfMemory, Invalid };

/// Reads a stream of JSON texts, one value at a time.
pub const Reader = struct {
    a: Allocator,
    src: Bytes,
    i: u32 = 0,
    /// The message of the last error, as jq words it.
    message: Bytes = "",
    consumed: bool = false,
    /// The members of every open container, innermost last. A container that closes takes
    /// an exact copy of its members, so the arena holds no outgrown lists.
    values: std.ArrayList(Value) = .empty,
    pairs: std.ArrayList(Pair) = .empty,

    fn skip(r: *Reader) void {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        while (r.i < r.src.len) : (r.i += 1) switch (r.src[r.i]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    pub fn line(r: *const Reader) u32 {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        return @intCast(std.mem.count(u8, r.src[0..@min(r.i, r.src.len)], "\n") + 1);
    }

    pub fn column(r: *const Reader) u32 {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        const start = if (std.mem.findScalarLast(u8, r.src[0..@min(r.i, r.src.len)], '\n')) |k|
            k + 1
        else
            0;
        return @intCast(r.i - start);
    }

    fn fail(r: *Reader, msg: Bytes) ParseError {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        r.message = msg;
        r.i = @min(r.i + 1, r.src.len);
        return error.Invalid;
    }

    /// Returns the next value, or null at the end of the input.
    pub fn next(r: *Reader) ParseError!?Value {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        r.skip();
        if (r.i >= r.src.len) return null;
        var stack: std.ArrayList(Open) = .empty;
        for (0..r.src.len + 1) |_| {
            r.skip();
            if (r.i >= r.src.len) return r.fail("Unfinished JSON term at EOF");
            const c = r.src[r.i];
            assert(r.i < r.src.len);
            const v: Value = blk: {
                if (stack.items.len > 0) {
                    if (try r.punct(&stack, c)) |done| break :blk done;
                    if (r.consumed) continue;
                }
                if (c == '[' or c == '{') {
                    r.i += 1;
                    const start = if (c == '{') r.pairs.items.len else r.values.items.len;
                    try stack.append(r.a, .{ .object = c == '{', .start = @intCast(start) });
                    continue;
                }
                if (c == ',' or c == ':' or c == ']' or c == '}')
                    return r.fail("Expected value before ','");
                break :blk try r.scalar();
            };
            if (stack.items.len == 0) return v;
            try r.place(&stack.items[stack.items.len - 1], v);
        }
        return r.fail("Unfinished JSON term");
    }

    const Open = struct {
        object: bool,
        state: enum { first, key, value, colon, member, comma } = .first,
        /// Where the container's members start in `values` or `pairs`.
        start: u32,
        key: Bytes = "",
    };

    /// Handles a separator or closing bracket. Returns a finished container.
    fn punct(r: *Reader, stack: *std.ArrayList(Open), c: u8) ParseError!?Value {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        r.consumed = false;
        const t = &stack.items[stack.items.len - 1];
        assert(stack.items.len > 0);
        const close: u8 = if (t.object) '}' else ']';
        switch (t.state) {
            .comma => {
                if (c == ',') {
                    r.i += 1;
                    r.consumed = true;
                    t.state = if (t.object) .key else .value;
                    return null;
                }
                if (c != close) return r.fail(if (t.object)
                    "Expected separator between values"
                else
                    "Expected separator between values");
            },
            .colon => {
                if (c != ':') return r.fail("Objects must consist of key:value pairs");
                r.i += 1;
                r.consumed = true;
                t.state = .member;
                return null;
            },
            .first => if (c != close) return null,
            .key, .value, .member => {
                if (c == ']' or c == '}') return r.fail(if (t.object)
                    "Expected another key-value pair"
                else
                    "Expected another array element");
                return null;
            },
        }
        r.i += 1;
        const v: Value = if (t.object) obj: {
            const members = try r.a.dupe(Pair, r.pairs.items[t.start..]);
            r.pairs.shrinkRetainingCapacity(t.start);
            break :obj .{ .object = members };
        } else arr: {
            const members = try r.a.dupe(Value, r.values.items[t.start..]);
            r.values.shrinkRetainingCapacity(t.start);
            break :arr .{ .array = members };
        };
        _ = stack.pop();
        return v;
    }

    fn place(r: *Reader, t: *Open, v: Value) ParseError!void {
        assert(r.src.len <= max_len);
        assert(r.i <= r.src.len);
        if (!t.object) {
            try r.values.append(r.a, v);
            t.state = .comma;
            return;
        }
        if (t.state == .first or t.state == .key) {
            if (v != .string) return r.fail("Object keys must be strings");
            t.key = v.string;
            t.state = .colon;
            return;
        }
        assert(t.state == .member);
        try r.pairs.append(r.a, .{ .key = t.key, .value = v });
        t.state = .comma;
    }

    fn scalar(r: *Reader) ParseError!Value {
        assert(r.i < r.src.len);
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        const c = r.src[r.i];
        if (c == '"') return .{ .string = try r.string() };
        if (c == '-' or std.ascii.isDigit(c)) return r.number();
        const words = .{
            .{ "true", Value.true },
            .{ "false", Value.false },
            .{ "null", Value.null },
        };
        inline for (words) |w| {
            if (std.mem.startsWith(u8, r.src[r.i..], w[0])) {
                r.i += w[0].len;
                return w[1];
            }
        }
        if (std.mem.startsWith(u8, r.src[r.i..], "nan")) {
            r.i += 3;
            return Value.num(std.math.nan(f64));
        }
        while (r.i < r.src.len and std.ascii.isAlphanumeric(r.src[r.i])) r.i += 1;
        return r.fail("Invalid numeric literal");
    }

    fn string(r: *Reader) ParseError!Bytes {
        assert(r.i <= r.src.len);
        assert(r.src[r.i] == '"');
        r.i += 1;
        const start = r.i;
        assert(start > 0);
        while (r.i < r.src.len and r.src[r.i] != '"' and r.src[r.i] != '\\') r.i += 1;
        if (r.i < r.src.len and r.src[r.i] == '"') {
            r.i += 1;
            return r.src[start .. r.i - 1];
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(r.a, r.src[start..r.i]);
        while (r.i < r.src.len and r.src[r.i] != '"') {
            const c = r.src[r.i];
            r.i += 1;
            if (c != '\\') {
                try out.append(r.a, c);
                continue;
            }
            if (r.i >= r.src.len) break;
            const e = r.src[r.i];
            r.i += 1;
            switch (e) {
                'n' => try out.append(r.a, '\n'),
                't' => try out.append(r.a, '\t'),
                'r' => try out.append(r.a, '\r'),
                'b' => try out.append(r.a, 8),
                'f' => try out.append(r.a, 12),
                '/', '\\', '"' => try out.append(r.a, e),
                'u' => try r.unicode(&out),
                else => return r.fail("Invalid escape"),
            }
        }
        if (r.i >= r.src.len) return r.fail("Unfinished string");
        r.i += 1;
        return out.items;
    }

    fn hex4(r: *Reader) ParseError!u21 {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        if (r.i + 4 > r.src.len) return r.fail("Invalid escape");
        const v = std.fmt.parseInt(
            u16,
            r.src[r.i .. r.i + 4],
            16,
        ) catch return r.fail("Invalid escape");
        r.i += 4;
        assert(r.i <= r.src.len);
        return v;
    }

    fn unicode(r: *Reader, out: *std.ArrayList(u8)) ParseError!void {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        var cp = try r.hex4();
        if (cp >= 0xd800 and cp < 0xdc00 and std.mem.startsWith(u8, r.src[r.i..], "\\u")) {
            r.i += 2;
            const lo = try r.hex4();
            if (lo >= 0xdc00 and lo < 0xe000) {
                cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
            } else cp = 0xfffd;
        } else if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
        var buf: [4]u8 = undefined;
        assert(cp <= 0x10ffff);
        const n = std.unicode.utf8Encode(cp, &buf) catch return r.fail("Invalid escape");
        try out.appendSlice(r.a, buf[0..n]);
    }

    fn number(r: *Reader) ParseError!Value {
        assert(r.i <= r.src.len);
        assert(r.src.len <= max_len);
        const start = r.i;
        assert(start < r.src.len);
        if (r.src[r.i] == '-') r.i += 1;
        const digits = r.i;
        while (r.i < r.src.len and std.ascii.isDigit(r.src[r.i])) r.i += 1;
        if (r.i == digits) return r.fail("Invalid numeric literal");
        if (r.i < r.src.len and r.src[r.i] == '.') {
            r.i += 1;
            while (r.i < r.src.len and std.ascii.isDigit(r.src[r.i])) r.i += 1;
        }
        if (r.i < r.src.len and (r.src[r.i] == 'e' or r.src[r.i] == 'E')) {
            r.i += 1;
            if (r.i < r.src.len and (r.src[r.i] == '+' or r.src[r.i] == '-')) r.i += 1;
            while (r.i < r.src.len and std.ascii.isDigit(r.src[r.i])) r.i += 1;
        }
        if (r.i < r.src.len and (std.ascii.isAlphabetic(r.src[r.i]) or r.src[r.i] == '_')) {
            while (r.i < r.src.len and std.ascii.isAlphanumeric(r.src[r.i])) r.i += 1;
            return r.fail("Invalid numeric literal");
        }
        return try literal(r.a, r.src[start..r.i]);
    }
};

/// A number from its literal text, keeping decNumber's canonical spelling of it.
pub fn literal(a: Allocator, text: Bytes) Allocator.Error!Value {
    assert(text.len <= max_len);
    const f = std.fmt.parseFloat(f64, text) catch 0;
    assert(text.len > 0);
    return .{ .number = .{ .f = f, .lit = try canonical(a, text) } };
}

/// Spells a literal as decNumber's to-scientific-string does.
fn canonical(a: Allocator, text: Bytes) Allocator.Error!Bytes {
    assert(text.len <= max_len);
    var i: u32 = 0;
    const negative = text.len > 0 and text[0] == '-';
    if (negative) i = 1;
    assert(i <= text.len);
    var coef: std.ArrayList(u8) = .empty;
    var frac: i64 = 0;
    var seen_dot = false;
    while (i < text.len and (std.ascii.isDigit(text[i]) or text[i] == '.')) : (i += 1) {
        if (text[i] == '.') {
            seen_dot = true;
            continue;
        }
        if (seen_dot) frac += 1;
        if (coef.items.len == 1 and coef.items[0] == '0') coef.items.len = 0;
        try coef.append(a, text[i]);
        assert(coef.items.len > 0);
    }
    if (coef.items.len == 0) try coef.append(a, '0');
    var exp: i64 = 0;
    if (i < text.len) exp = std.fmt.parseInt(i64, text[i + 1 ..], 10) catch 0;
    exp -= frac;
    const sign: Bytes = if (negative) "-" else "";
    const n: i64 = @intCast(coef.items.len);
    const adjusted = exp + n - 1;
    if (exp == 0) return std.mem.concat(a, u8, &.{ sign, coef.items });
    if (exp < 0 and adjusted >= -6) {
        const point = n + exp;
        if (point > 0) {
            const k: u32 = @intCast(point);
            return std.mem.concat(a, u8, &.{ sign, coef.items[0..k], ".", coef.items[k..] });
        }
        const zeros = try a.alloc(u8, @intCast(-point));
        @memset(zeros, '0');
        return std.mem.concat(a, u8, &.{ sign, "0.", zeros, coef.items });
    }
    const rest = if (n > 1) try std.mem.concat(a, u8, &.{ ".", coef.items[1..] }) else "";
    const esign: Bytes = if (adjusted < 0) "-" else "+";
    return a.print("{s}{c}{s}E{s}{d}", .{ sign, coef.items[0], rest, esign, @abs(adjusted) });
}

/// Formats a double as jq's jvp_dtoa_fmt does: the shortest digits that read back, in
/// plain notation unless the exponent is small or large.
pub fn formatNumber(a: Allocator, f: f64) Allocator.Error!Bytes {
    if (std.math.isNan(f)) return "null";
    const x = if (std.math.isInf(f))
        std.math.copysign(std.math.floatMax(f64), f)
    else
        f;
    if (x == 0) return if (std.math.signbit(x)) "-0" else "0";
    const sci = try a.print("{e}", .{@abs(x)});
    const e_at = std.mem.findScalar(u8, sci, 'e').?;
    assert(e_at > 0);
    var digits: std.ArrayList(u8) = .empty;
    for (sci[0..e_at]) |c| if (c != '.') try digits.append(a, c);
    while (digits.items.len > 1 and digits.items[digits.items.len - 1] == '0')
        digits.items.len -= 1;
    const e = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
    var decpt: i32 = e + 1;
    const nd: i32 = @intCast(digits.items.len);
    assert(nd > 0);
    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(a, '-');
    if (decpt <= -4 or decpt > nd + 15) {
        try out.append(a, digits.items[0]);
        if (digits.items.len > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits.items[1..]);
        }
        decpt -= 1;
        try out.append(a, 'e');
        try out.append(a, if (decpt < 0) '-' else '+');
        try out.print(a, "{d:0>2}", .{@abs(decpt)});
    } else if (decpt <= 0) {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', @intCast(-decpt));
        try out.appendSlice(a, digits.items);
    } else {
        for (digits.items, 0..) |c, k| {
            try out.append(a, c);
            if (k + 1 == decpt and k + 1 < digits.items.len) try out.append(a, '.');
        }
        if (decpt > nd) try out.appendNTimes(a, '0', @intCast(decpt - nd));
    }
    assert(out.items.len > 0);
    return out.items;
}

pub fn numberText(a: Allocator, n: Number) Allocator.Error!Bytes {
    if (n.lit) |l| return l;
    return formatNumber(a, n.f);
}

pub const PrintOptions = struct {
    indent: u32 = 2,
    tab: bool = false,
    sort: bool = false,
    ascii: bool = false,
    color: bool = false,
};

const colors = struct {
    const null_: Bytes = "0;90";
    const false_: Bytes = "0;39";
    const true_: Bytes = "0;39";
    const number: Bytes = "0;39";
    const string: Bytes = "0;32";
    const array: Bytes = "1;39";
    const object: Bytes = "1;39";
    const key: Bytes = "1;34";
};

/// Appends a string literal with jq's escapes.
pub fn writeString(a: Allocator, out: *std.ArrayList(u8), s: Bytes, ascii: bool) !void {
    assert(s.len <= max_len);
    try out.append(a, '"');
    assert(out.items.len > 0);
    var i: u32 = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try out.appendSlice(a, "\\\""),
                '\\' => try out.appendSlice(a, "\\\\"),
                '\n' => try out.appendSlice(a, "\\n"),
                '\t' => try out.appendSlice(a, "\\t"),
                '\r' => try out.appendSlice(a, "\\r"),
                8 => try out.appendSlice(a, "\\b"),
                12 => try out.appendSlice(a, "\\f"),
                else => if (c < 0x20 or c == 0x7f)
                    try out.print(a, "\\u{x:0>4}", .{c})
                else
                    try out.append(a, c),
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const cp: ?u21 = if (len > 0 and i + len <= s.len)
            std.unicode.utf8Decode(s[i .. i + len]) catch null
        else
            null;
        const step: u32 = if (cp != null) len else 1;
        const code = cp orelse 0xfffd;
        if (ascii) {
            if (code >= 0x10000) {
                const v = code - 0x10000;
                try out.print(
                    a,
                    "\\u{x:0>4}\\u{x:0>4}",
                    .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) },
                );
            } else try out.print(a, "\\u{x:0>4}", .{code});
        } else if (cp != null) {
            try out.appendSlice(a, s[i .. i + len]);
        } else try out.appendSlice(a, "\u{fffd}");
        i += step;
    }
    try out.append(a, '"');
}

const Frame = struct { v: Value, k: u32 = 0, keys: ?[]const u32 = null };

/// Appends a value as JSON. A zero indent without a tab prints compactly.
pub fn write(a: Allocator, out: *std.ArrayList(u8), root: Value, options: PrintOptions) !void {
    var stack: std.ArrayList(Frame) = .empty;
    const reset = "\x1b[0m";
    const box = "\x1b[" ++ colors.array ++ "m";
    try scalarOrOpen(a, out, &stack, root, options);
    assert(stack.items.len <= 1);
    while (stack.items.len > 0) {
        const f = &stack.items[stack.items.len - 1];
        const n = if (f.v == .array) f.v.array.len else f.v.object.len;
        assert(f.k <= n);
        if (f.k >= n) {
            try newline(a, out, @intCast(stack.items.len - 1), options);
            if (options.color) try out.appendSlice(a, box);
            try out.append(a, if (f.v == .array) ']' else '}');
            assert(out.items.len > 0);
            if (options.color) try out.appendSlice(a, reset);
            _ = stack.pop();
            if (options.color and stack.items.len > 0) try out.appendSlice(a, box);
            continue;
        }
        if (f.k > 0) {
            try out.append(a, ',');
            try newline(a, out, @intCast(stack.items.len), options);
        }
        const idx = if (f.keys) |ks| ks[f.k] else f.k;
        f.k += 1;
        const child = if (f.v == .array) f.v.array[idx] else blk: {
            const p = f.v.object[idx];
            if (options.color) try out.appendSlice(a, reset ++ "\x1b[" ++ colors.key ++ "m");
            try writeString(a, out, p.key, options.ascii);
            if (options.color) try out.appendSlice(a, reset ++ box);
            try out.appendSlice(a, if (pretty(options)) ": " else ":");
            if (options.color) try out.appendSlice(a, reset);
            break :blk p.value;
        };
        const depth = stack.items.len;
        try scalarOrOpen(a, out, &stack, child, options);
        if (options.color and stack.items.len == depth) try out.appendSlice(a, box);
    }
}

fn pretty(options: PrintOptions) bool {
    return options.tab or options.indent > 0;
}

fn newline(a: Allocator, out: *std.ArrayList(u8), depth: u32, options: PrintOptions) !void {
    assert(depth <= max_len);
    if (!pretty(options)) return;
    try out.append(a, '\n');
    assert(out.items.len > 0);
    if (options.tab) return out.appendNTimes(a, '\t', depth);
    try out.appendNTimes(a, ' ', depth * options.indent);
}

fn scalarOrOpen(
    a: Allocator,
    out: *std.ArrayList(u8),
    stack: *std.ArrayList(Frame),
    v: Value,
    options: PrintOptions,
) !void {
    assert(stack.items.len <= max_len);
    const col: ?Bytes = if (!options.color) null else switch (v) {
        .null => colors.null_,
        .false => colors.false_,
        .true => colors.true_,
        .number => colors.number,
        .string => colors.string,
        .array => colors.array,
        .object => colors.object,
    };
    if (col) |c| try out.print(a, "\x1b[{s}m", .{c});
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .false => try out.appendSlice(a, "false"),
        .true => try out.appendSlice(a, "true"),
        .number => |n| try out.appendSlice(a, try numberText(a, n)),
        .string => |s| try writeString(a, out, s, options.ascii),
        .array, .object => {
            const n = if (v == .array) v.array.len else v.object.len;
            try out.append(a, if (v == .array) '[' else '{');
            assert(out.items.len > 0);
            if (n == 0) {
                try out.append(a, if (v == .array) ']' else '}');
            } else {
                const keys = if (v == .object and options.sort) try sortedKeys(
                    a,
                    v.object,
                ) else null;
                try stack.append(a, .{ .v = v, .keys = keys });
                assert(stack.items.len > 0);
                try newline(a, out, @intCast(stack.items.len), options);
                return;
            }
        },
    }
    if (col != null) try out.appendSlice(a, "\x1b[0m");
}

pub fn sortedKeys(a: Allocator, pairs: []const Pair) ![]const u32 {
    assert(pairs.len <= max_len);
    const idx = try a.alloc(u32, pairs.len);
    assert(idx.len == pairs.len);
    for (idx, 0..) |*x, k| x.* = @intCast(k);
    const Ctx = struct {
        pairs: []const Pair,
        fn less(ctx: @This(), p: u32, q: u32) bool {
            assert(p < ctx.pairs.len);
            assert(q < ctx.pairs.len);
            return std.mem.order(u8, ctx.pairs[p].key, ctx.pairs[q].key) == .lt;
        }
    };
    std.sort.pdq(u32, idx, Ctx{ .pairs = pairs }, Ctx.less);
    return idx;
}

/// Renders a value compactly.
pub fn stringify(a: Allocator, v: Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try write(a, &out, v, .{ .indent = 0 });
    assert(out.items.len > 0);
    return out.items;
}
