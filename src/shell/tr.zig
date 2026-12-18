//! `tr` as GNU coreutils 9.7 translates, deletes and squeezes ("tr invocation"): escapes,
//! ranges, `[c*n]` repeats, `[:class:]` and `[=c=]` in each set, with `-c`, `-d`, `-s` and
//! `-t`, and GNU's errors. Unlike GNU, which works on bytes, a set works on UTF-8
//! characters, as BSD tr does (psh's D1162), so `tr 'é' e` reads é as one character. Input
//! that is not UTF-8 passes through byte by byte.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);
/// A byte that is not part of a UTF-8 character reads as this base plus the byte.
const raw_base: u32 = 0x110000;
/// The most characters one set expands to.
const max_set = 1 << 16;

const Options = struct {
    complement: bool = false,
    delete: bool = false,
    squeeze: bool = false,
    truncate: bool = false,
    operands: std.ArrayList(Bytes) = .empty,
};

/// A set's characters in order, and where a `[c*]` in the second set fills.
const Set = struct {
    items: std.ArrayList(u32) = .empty,
    fill: ?u32 = null,
    fill_char: u32 = 0,
};

/// Characters mapped to values: an array for the first 256 and a list for the rest.
const Table = struct {
    fast: [256]?u32 = @splat(null),
    keys: std.ArrayList(u32) = .empty,
    values: std.ArrayList(u32) = .empty,

    fn put(t: *Table, a: std.mem.Allocator, key: u32, value: u32) Error!void {
        assert(t.keys.items.len == t.values.items.len);
        assert(t.keys.items.len <= max_set);
        if (key < 256) {
            t.fast[key] = value;
            return;
        }
        for (t.keys.items, 0..) |k, i| if (k == key) {
            t.values.items[i] = value;
            return;
        };
        try t.keys.append(a, key);
        try t.values.append(a, value);
    }

    fn get(t: *const Table, key: u32) ?u32 {
        assert(t.keys.items.len == t.values.items.len);
        assert(t.keys.items.len <= max_set);
        if (key < 256) return t.fast[key];
        for (t.keys.items, 0..) |k, i| if (k == key) return t.values.items[i];
        return null;
    }
};

/// Writes `tr: TEXT` and GNU's pointer to --help. Returns status 1.
fn fail(sh: *Shell, text: Bytes, help: bool) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(text.len > 0);
    const tail: Bytes = if (help) "Try 'tr --help' for more information.\n" else "";
    const full = sh.alloc().print("tr: {s}\n{s}", .{ text, tail }) catch return 1;
    sh.write(2, full) catch {};
    return 1;
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const longs = [_]struct { n: Bytes, c: u8 }{
        .{ .n = "--complement", .c = 'c' },      .{ .n = "--delete", .c = 'd' },
        .{ .n = "--squeeze-repeats", .c = 's' }, .{ .n = "--truncate-set1", .c = 't' },
    };
    var operands = false;
    for (argv[1..]) |arg| {
        // GNU tr parses with a leading `+`, so options end at the first operand.
        if (operands or arg.len < 2 or arg[0] != '-') {
            try o.operands.append(a, arg);
            operands = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands = true;
            continue;
        }
        const cluster: Bytes = if (arg[1] != '-') arg[1..] else for (longs) |l| {
            if (std.mem.eql(u8, l.n, arg)) break &.{l.c};
        } else return fail(sh, try a.print("unrecognized option '{s}'", .{arg}), true);
        for (cluster) |ch| switch (ch) {
            'c', 'C' => o.complement = true,
            'd' => o.delete = true,
            's' => o.squeeze = true,
            't' => o.truncate = true,
            else => return fail(sh, try a.print("invalid option -- '{c}'", .{ch}), true),
        };
    }
    return operandError(sh, o);
}

/// Checks the operand count as GNU tr's main does.
fn operandError(sh: *Shell, o: *const Options) Error!?u8 {
    assert(o.operands.items.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const n = o.operands.items.len;
    const ops = o.operands.items;
    if (n == 0) return fail(sh, "missing operand", true);
    const two = !(o.delete and !o.squeeze) and !(o.squeeze and !o.delete and n == 1);
    if (n == 1 and two) {
        const why = if (o.delete) "deleting and squeezing repeats" else "translating";
        const text = "missing operand after \u{2018}{s}\u{2019}\n" ++
            "Two strings must be given when {s}.";
        return fail(sh, try a.print(text, .{ ops[0], why }), true);
    }
    const most: u32 = if (o.delete and !o.squeeze) 1 else 2;
    if (n <= most) return null;
    const extra = try a.print("extra operand \u{2018}{s}\u{2019}", .{ops[most]});
    if (most == 1) {
        const why = "\nOnly one string may be given when deleting without squeezing repeats.";
        return fail(sh, try std.mem.concat(a, u8, &.{ extra, why }), true);
    }
    return fail(sh, extra, true);
}

/// Reads one character of a set at `i.*`: an escape, a UTF-8 character or a lone byte.
fn decode(text: Bytes, i: *u32) u32 {
    assert(i.* < text.len);
    assert(text.len <= max_len);
    const c = text[i.*];
    if (c == '\\' and i.* + 1 < text.len) {
        i.* += 1;
        const e = text[i.*];
        if (e >= '0' and e <= '7') {
            var v: u32 = 0;
            var k: u32 = 0;
            while (k < 3 and i.* < text.len and text[i.*] >= '0' and text[i.*] <= '7') : (k += 1) {
                v = v * 8 + (text[i.*] - '0');
                i.* += 1;
            }
            return v & 0xff;
        }
        i.* += 1;
        const at = std.mem.findScalar(u8, "abfnrtv", e) orelse return e;
        return "\x07\x08\x0c\n\r\t\x0b"[at];
    }
    const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
    if (n > 1 and i.* + n <= text.len) {
        if (std.unicode.utf8Decode(text[i.* .. i.* + n])) |cp| {
            i.* += n;
            return cp;
        } else |_| {}
    }
    i.* += 1;
    return if (c < 128) c else raw_base + c;
}

fn inClass(name: Bytes, c: u8) ?bool {
    assert(name.len <= max_len);
    assert(c < 128);
    const eql = std.mem.eql;
    if (eql(u8, name, "alnum")) return std.ascii.isAlphanumeric(c);
    if (eql(u8, name, "alpha")) return std.ascii.isAlphabetic(c);
    if (eql(u8, name, "blank")) return c == ' ' or c == '\t';
    if (eql(u8, name, "cntrl")) return std.ascii.isControl(c);
    if (eql(u8, name, "digit")) return std.ascii.isDigit(c);
    if (eql(u8, name, "graph")) return std.ascii.isPrint(c) and c != ' ';
    if (eql(u8, name, "lower")) return std.ascii.isLower(c);
    if (eql(u8, name, "print")) return std.ascii.isPrint(c);
    if (eql(u8, name, "punct")) return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and
        c != ' ';
    if (eql(u8, name, "space")) return std.ascii.isWhitespace(c);
    if (eql(u8, name, "upper")) return std.ascii.isUpper(c);
    if (eql(u8, name, "xdigit")) return std.ascii.isHex(c);
    return null;
}

/// Reads a `[...]` construct at `i.*`. Returns false when the bracket is a plain `[`.
fn bracket(sh: *Shell, text: Bytes, i: *u32, set: *Set, second: bool) Error!?bool {
    assert(text[i.*] == '[');
    assert(set.items.items.len <= max_set);
    const a = sh.alloc();
    const at = i.*;
    if (at + 1 >= text.len) return false;
    const kind = text[at + 1];
    if (kind == ':' or kind == '=') {
        const close = [_]u8{ kind, ']' };
        const end: u32 = @intCast(std.mem.findPos(u8, text, at + 2, &close) orelse return false);
        const inner = text[at + 2 .. end];
        if (kind == '=') {
            var k: u32 = 0;
            if (inner.len == 0) return false;
            try set.items.append(a, decode(inner, &k));
        } else {
            if (inClass(inner, 'a') == null) {
                const msg = "invalid character class \u{2018}{s}\u{2019}";
                _ = fail(sh, try a.print(msg, .{inner}), false);
                return null;
            }
            for (0..128) |c| {
                if (inClass(inner, @intCast(c)).?) try set.items.append(a, @intCast(c));
            }
        }
        i.* = end + 2;
        return true;
    }
    var k = at + 1;
    const c = decode(text, &k);
    if (k >= text.len or text[k] != '*') return false;
    const close: u32 = @intCast(std.mem.findScalarPos(u8, text, k, ']') orelse return false);
    const digits = text[k + 1 .. close];
    for (digits) |d| if (!std.ascii.isDigit(d)) return false;
    const base: u8 = if (digits.len > 0 and digits[0] == '0') 8 else 10;
    const count: u32 = if (digits.len == 0) 0 else std.fmt.parseInt(u32, digits, base) catch
        return false;
    if (count == 0) {
        if (!second) {
            _ = fail(sh, "the [c*] repeat construct may not appear in string1", false);
            return null;
        }
        set.fill = @intCast(set.items.items.len);
        set.fill_char = c;
    } else {
        if (count > max_set) return error.Limit;
        try set.items.appendNTimes(a, c, count);
    }
    i.* = close + 1;
    return true;
}

/// Expands a set's text into its characters. Returns null after reporting an error.
fn expand(sh: *Shell, text: Bytes, second: bool) Error!?Set {
    assert(text.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var set: Set = .{};
    var i: u32 = 0;
    while (i < text.len) {
        if (set.items.items.len > max_set) return error.Limit;
        if (text[i] == '[') {
            const done = (try bracket(sh, text, &i, &set, second)) orelse return null;
            if (done) continue;
        }
        const start = i;
        const lo = decode(text, &i);
        if (i + 1 < text.len and text[i] == '-') {
            i += 1;
            const hi = decode(text, &i);
            if (hi < lo) {
                const range = text[start..i];
                const msg = "range-endpoints of '{s}' are in reverse collating sequence order";
                _ = fail(sh, try a.print(msg, .{range}), false);
                return null;
            }
            if (hi - lo > max_set) return error.Limit;
            var c = lo;
            while (c <= hi) : (c += 1) try set.items.append(a, c);
            continue;
        }
        try set.items.append(a, lo);
    }
    return set;
}

/// The `tr` tool: translates, deletes and squeezes standard input.
pub fn tr(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    const ops = o.operands.items;
    const one = (try expand(sh, ops[0], false)) orelse return 1;
    const two: ?Set = if (ops.len > 1) (try expand(sh, ops[1], true)) orelse return 1 else null;
    const translating = !o.delete and two != null;
    var map: Table = .{};
    if (translating) {
        if (try buildMap(sh, &o, one, two.?, &map)) |status| return status;
    }
    var first: Table = .{};
    for (one.items.items) |c| try first.put(sh.alloc(), c, 1);
    var squeezed: Table = .{};
    const squeeze_set = if (two) |t| t.items.items else one.items.items;
    for (squeeze_set) |c| try squeezed.put(sh.alloc(), c, 1);
    const plan: Plan = .{
        .o = &o,
        .map = if (translating) &map else null,
        .first = &first,
        .squeezed = &squeezed,
        .squeeze_complement = o.complement and two == null,
        .last = if (two) |t| lastOf(t) else 0,
    };
    return run(sh, &plan);
}

/// What one run applies to each input character.
const Plan = struct {
    o: *const Options,
    map: ?*const Table,
    first: *const Table,
    squeezed: *const Table,
    squeeze_complement: bool,
    /// The last character of the second set.
    last: u32 = 0,
};

/// Maps each character of the first set, or of its complement in byte order, to the
/// second set, padded with its last character or cut at its end with -t.
fn buildMap(sh: *Shell, o: *const Options, one: Set, two: Set, map: *Table) Error!?u8 {
    assert(one.items.items.len <= max_set);
    assert(two.items.items.len <= max_set);
    const a = sh.alloc();
    var from: std.ArrayList(u32) = .empty;
    if (o.complement) {
        var member: Table = .{};
        for (one.items.items) |c| try member.put(a, c, 1);
        for (0..256) |c| if (member.get(@intCast(c)) == null) try from.append(a, @intCast(c));
    } else try from.appendSlice(a, one.items.items);
    var to: std.ArrayList(u32) = .empty;
    try to.appendSlice(a, two.items.items);
    if (two.fill) |at| {
        const room = from.items.len -| to.items.len;
        if (room > max_set) return error.Limit;
        try to.insertSlice(a, at, try fillOf(a, two.fill_char, @intCast(room)));
    }
    if (to.items.len == 0 and from.items.len > 0 and !o.truncate) {
        return fail(sh, "when not truncating set1, string2 must be non-empty", false);
    }
    for (from.items, 0..) |c, k| {
        if (k >= to.items.len and o.truncate) break;
        try map.put(a, c, to.items[@min(k, to.items.len - 1)]);
    }
    return null;
}

fn lastOf(set: Set) u32 {
    assert(set.items.items.len <= max_set);
    assert(set.fill_char < raw_base + 256);
    if (set.items.items.len > 0) return set.items.items[set.items.items.len - 1];
    return set.fill_char;
}

fn fillOf(a: std.mem.Allocator, c: u32, n: u32) Error![]u32 {
    assert(n <= max_set);
    const out = try a.alloc(u32, n);
    @memset(out, c);
    assert(out.len == n);
    return out;
}

fn run(sh: *Shell, plan: *const Plan) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const o = plan.o;
    assert(o.operands.items.len > 0);
    const a = sh.alloc();
    const data = sh.takeInput();
    if (bytePlan(plan)) |bytes| return runBytes(sh, &bytes, data);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, data.len);
    var prev: ?u32 = null;
    var i: u32 = 0;
    while (i < data.len) {
        var u = unitAt(data, &i);
        const in_first = (plan.first.get(u) != null) != o.complement;
        if (o.delete and in_first) continue;
        // A complement maps bytes in order, and a character past them takes set2's last.
        if (plan.map) |m| u = m.get(u) orelse if (in_first and o.complement) plan.last else u;
        if (o.squeeze) {
            const member = (plan.squeezed.get(u) != null) != plan.squeeze_complement;
            if (member and prev == u) continue;
        }
        prev = u;
        try encode(a, &out, u);
    }
    try sh.write(1, out.items);
    return 0;
}

/// A plan over single bytes: what happens to each of the 256 byte values.
const Bytes256 = struct {
    map: [256]u8,
    delete: [256]bool,
    squeeze: [256]bool,
};

/// The plan as byte tables, when every character it names is ASCII and no set is a
/// complement. Then a byte of a UTF-8 sequence is in no set and passes through as the
/// character it belongs to would, so the run needs no decoding.
fn bytePlan(plan: *const Plan) ?Bytes256 {
    const o = plan.o;
    assert(o.operands.items.len > 0);
    if (o.complement or plan.squeeze_complement) return null;
    var t: Bytes256 = .{
        .map = undefined,
        .delete = @splat(false),
        .squeeze = @splat(false),
    };
    for (&t.map, 0..) |*m, c| m.* = @intCast(c);
    for (0..128) |c| {
        const in_first = plan.first.get(@intCast(c)) != null;
        if (o.delete and in_first) t.delete[c] = true;
        if (plan.map) |m| if (m.get(@intCast(c))) |v| {
            if (v >= 128) return null;
            t.map[c] = @intCast(v);
        };
        if (o.squeeze and plan.squeezed.get(@intCast(c)) != null) t.squeeze[c] = true;
    }
    // A key or value past ASCII needs the decoding run.
    for ([_]*const Table{ plan.first, plan.squeezed }) |table| {
        for (128..256) |c| if (table.fast[c] != null) return null;
        if (table.keys.items.len > 0) return null;
    }
    if (plan.map) |m| {
        for (128..256) |c| if (m.fast[c] != null) return null;
        if (m.keys.items.len > 0) return null;
    }
    return t;
}

/// Runs a byte plan in one pass: a table lookup per byte and no decoding.
fn runBytes(sh: *Shell, t: *const Bytes256, data: Bytes) Error!u8 {
    assert(data.len <= max_len);
    if (data.len == 0) return 0;
    // The output goes straight into the capture when it can. Otherwise raw memory takes it:
    // every byte is written before it is read, so the safe-mode fill is waste.
    const room = try sh.outRoom(1, @intCast(data.len));
    const out = room orelse (sh.alloc().rawAlloc(data.len, .@"1", @returnAddress()) orelse
        return error.OutOfMemory)[0..data.len];
    const plain = std.mem.findScalar(bool, &t.delete, true) == null and
        std.mem.findScalar(bool, &t.squeeze, true) == null;
    const n: usize = if (plain) translate(&t.map, data, out) else blk: {
        var k: usize = 0;
        var prev: ?u8 = null;
        for (data) |c| {
            if (t.delete[c]) continue;
            const u = t.map[c];
            if (t.squeeze[u] and prev == u) continue;
            prev = u;
            out[k] = u;
            k += 1;
        }
        break :blk k;
    };
    assert(n <= data.len);
    if (room != null) sh.outCommit(1, @intCast(n)) else try sh.write(1, out[0..n]);
    return 0;
}

/// Maps every byte of `data` through `map` into `out` and returns the length. A map that
/// shifts one range of bytes by a constant, as `a-z A-Z` does, runs on vectors.
fn translate(map: *const [256]u8, data: Bytes, out: []u8) usize {
    assert(out.len >= data.len);
    assert(data.len <= max_len);
    var lo: ?u8 = null;
    var hi: u8 = 0;
    for (map, 0..) |m, c| if (m != c) {
        if (lo == null) lo = @intCast(c);
        hi = @intCast(c);
    };
    var i: usize = 0;
    if (lo) |l| {
        const delta = map[l] -% l;
        const shifted = for (l..@as(usize, hi) + 1) |c| {
            if (map[c] != @as(u8, @intCast(c)) +% delta) break false;
        } else true;
        const len = comptime std.simd.suggestVectorLength(u8) orelse 16;
        const V = @Vector(len, u8);
        if (shifted) while (i + len <= data.len) : (i += len) {
            const v: V = data[i..][0..len].*;
            const in = v -% @as(V, @splat(l)) <= @as(V, @splat(hi - l));
            out[i..][0..len].* = @select(u8, in, v +% @as(V, @splat(delta)), v);
        };
    }
    for (data[i..], out[i..data.len]) |c, *d| d.* = map[c];
    return data.len;
}

fn unitAt(data: Bytes, i: *u32) u32 {
    assert(i.* < data.len);
    assert(data.len <= max_len);
    const c = data[i.*];
    const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
    if (n > 1 and i.* + n <= data.len) {
        if (std.unicode.utf8Decode(data[i.* .. i.* + n])) |cp| {
            i.* += n;
            return cp;
        } else |_| {}
    }
    i.* += 1;
    return if (c < 128) c else raw_base + c;
}

fn encode(a: std.mem.Allocator, out: *std.ArrayList(u8), u: u32) Error!void {
    assert(out.items.len <= max_len);
    assert(u < raw_base + 256);
    if (u >= raw_base) return out.append(a, @intCast(u - raw_base));
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(u), &buf) catch return out.append(a, '?');
    try out.appendSlice(a, buf[0..n]);
}
