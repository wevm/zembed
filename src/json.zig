//! `JSON.parse` and the native half of `JSON.stringify`, iterative so nesting depth costs heap,
//! not Zig stack. `parse` reads one token ahead, so a token error takes precedence over
//! an error in the enclosing value. Positions count UTF-8 bytes.
//!
//! `stringify` writes in one walk straight past the heap's top, where the string cell then
//! claims the bytes. The walk allocates nothing, so nothing lands on the
//! bytes it writes. A value that would allocate, a wide unit, or a heap without room sends the
//! call to the measured path: one walk to measure and one to write into a string of that
//! length, so it never grows a buffer either. A native may not call JavaScript, so when the walk
//! meets a `toJSON` method other than Date's, it returns itself, and `JSON.stringify` in
//! `builtins.js` runs the whole call in JavaScript instead. That function also normalizes the
//! replacer list and the gap before it calls the native.
//!
//! Fixed depth limits bound both walks independently of the host's stack size.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const number = @import("number.zig");
const iter = @import("iter.zig");
const small = @import("builtin").mode == .small;

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "JSON.parse", .len = 2, .f = parseFn },
    .{ .path = "JSON.rawJSON", .len = 1, .f = rawJSON },
    .{ .path = "JSON.isRawJSON", .len = 1, .f = isRawJSON },
    .{ .path = "__intrinsics.jsonParse", .len = 1, .f = parseFn },
    .{ .path = "__intrinsics.stringify", .len = 3, .f = stringifyFn },
    .{ .path = "__intrinsics.unbox", .len = 1, .f = unboxFn },
};

/// Maximum number of open containers during a parse.
const max_parse_depth: u32 = 3205;

/// The engine formats every error message into 256 bytes, so a message keeps 255.
const max_message: u32 = 255;

const Kind = enum { eof, string, number, ident, char };

/// A token: its kind, its units in the text, and its value for a string or a number.
const Token = struct { kind: Kind, start: u32, end: u32, value: Value, char: u8 = 0 };

/// The UTF-8 bytes and UTF-16 units of one code point.
const Width = struct { bytes: u32, units: u32 };

const Parser = struct {
    vm: *Vm,
    s: u32,
    len: u32,
    /// Whether the text is Latin-1, whose units `unit` reads as bytes.
    narrow: bool,
    /// A Latin-1 text's bytes. A parse runs no collection, so they stay put.
    bytes: []const u8 = &.{},
    units: []const u16 = &.{},
    at: u32 = 0,
    tok: Token = .{ .kind = .eof, .start = 0, .end = 0, .value = .undefined },
    /// The private pending array. Its elements stay put up to the next `reserve`.
    pending: Value,
    items: []Value,
    used: u32 = 0,
    /// The last object keys, which a string token with the same text reuses, so objects of
    /// one shape share key strings. A parse runs no collection, so the cells stay put.
    keys: [8]u32 = @splat(0),
    next_key: u32 = 0,
    /// The unescaped spelling of each cached key, including both quotes and the colon.
    spellings: [8][]const u8 = @splat(&.{}),
    // Nested records often reuse the same field positions with different names.
    by_initial: [32]u8 = @splat(0),
    // String values repeat too. Keep only offsets into this parse, never across a GC.
    strings: [64]u32 = @splat(0),
    tape: []Value = &.{},
    recorded: u32 = 0,

    fn record(p: *Parser, token: Value) void {
        if (small or p.tape.len == 0) return;
        if (p.recorded == p.tape.len) {
            p.tape = &.{};
            return;
        }
        p.tape[p.recorded] = token;
        p.recorded += 1;
    }

    fn push(p: *Parser, v: Value) callconv(heap_mod.hot) Error!void {
        assert(p.used <= p.items.len);
        if (p.used == p.items.len) {
            // Only `reserve` reads the length while this parse holds the array.
            const o = p.vm.objMut(p.pending);
            o.b = p.used;
            try p.vm.reserve(p.pending, p.used + 1);
            p.items = p.vm.heap.rawMut(Value, o.a)[0..o.c];
        }
        assert(p.used < p.items.len);
        p.items[p.used] = v;
        p.used += 1;
    }

    /// The unit at `i`, or 0 past the end, as the text ends in a NUL byte.
    fn unit(p: *const Parser, i: u32) callconv(heap_mod.hot) u16 {
        if (i >= p.len) return 0;
        if (p.narrow) return p.bytes[i];
        assert(p.s != 0);
        return p.units[i];
    }

    /// Reuse short unescaped strings only after comparing the complete spelling.
    fn intern(p: *Parser, start: u32, end: u32) Error!u32 {
        assert(p.narrow);
        assert(end <= p.len);
        const text = p.bytes[start..end];
        if (small or text.len == 0 or text.len > 24) return p.vm.heap.latin1(text);
        const hash = (text[0] *% 31) ^ text[text.len - 1] ^ (text.len * 7);
        const slot = &p.strings[hash % p.strings.len];
        if (slot.* != 0 and std.mem.eql(u8, p.vm.heap.narrow(slot.*), text)) return slot.*;
        slot.* = try p.vm.heap.latin1(text);
        return slot.*;
    }

    fn rememberKey(p: *Parser, k: u32) void {
        assert(k != 0);
        for (p.keys) |known| if (known == k) return;
        const i = p.next_key % p.keys.len;
        p.keys[i] = k;
        p.next_key += 1;
        if (!small and p.narrow) {
            const n = p.vm.heap.strLen(k);
            // An escaped key has no reusable spelling in the unescaped cache.
            if (p.tok.end - p.tok.start != n + 2) {
                p.spellings = @splat(&.{});
                return;
            }
            p.spellings[i] = if (p.unit(p.at) == ':')
                p.bytes[p.tok.start .. p.at + 1]
            else
                &.{};
            if (p.spellings[i].len != 0) p.by_initial[keySlot(p.spellings[i])] = @intCast(i);
        }
    }

    fn width(p: *const Parser, i: u32) Width {
        const u = p.unit(i);
        if (u < 0x80) return .{ .bytes = 1, .units = 1 };
        if (u < 0x800) return .{ .bytes = 2, .units = 1 };
        if (u >= 0xD800 and u < 0xDC00 and isLow(p.unit(i + 1))) {
            assert(i + 1 < p.len);
            return .{ .bytes = 4, .units = 2 };
        }
        assert(u >= 0x800);
        return .{ .bytes = 3, .units = 1 };
    }

    fn isChar(p: *const Parser, c: u8) callconv(heap_mod.hot) bool {
        assert(p.tok.end >= p.tok.start);
        assert(c < 0x80);
        assert(c != 0);
        return p.tok.char == c;
    }

    /// Throws a SyntaxError whose stack starts with the current token's place in the text,
    /// Formats the source location as `at <input>:line:column`.
    fn syntax(p: *Parser, msg: []const u8) Error {
        assert(msg.len > 0);
        assert(msg.len <= max_message);
        assert(p.at <= p.len + 1);
        const err = p.vm.throwError(p.vm.realm.syntax_error, msg);
        const e = p.vm.exception;
        if (!e.isObject() or !p.vm.obj(e).value.isString()) return err;
        var buf: [64]u8 = undefined;
        const where = p.place(@min(p.tok.start, p.len));
        const line = std.fmt.bufPrint(
            &buf,
            "    at <input>:{d}:{d}\n",
            .{ where[0], where[1] },
        ) catch return err;
        // A collection runs the step again, which parses up to this error once more.
        const head = try p.vm.heap.utf8(line);
        const stack = try p.vm.heap.concat(head, p.vm.obj(e).value.payload());
        p.vm.objMut(p.vm.exception).value = Value.string(stack);
        return err;
    }

    /// The line and the byte column of unit `at`, counting `\r\n` as one line break.
    fn place(p: *const Parser, at: u32) [2]u32 {
        assert(at <= p.len);
        var line: u32 = 1;
        var column: u32 = 1;
        var i: u32 = 0;
        while (i < at) {
            const u = p.unit(i);
            if (u == '\n' or (u == '\r' and p.unit(i + 1) != '\n')) {
                line += 1;
                column = 1;
                i += 1;
                continue;
            }
            const w = p.width(i);
            if (u != '\r') column += w.bytes;
            i += w.units;
        }
        assert(line >= 1);
        return .{ line, column };
    }

    fn endOfInput(p: *Parser) Error {
        assert(p.len == p.vm.heap.strLen(p.s));
        return p.syntax("Unexpected end of JSON input");
    }

    /// `json_parse_error`: `msg` at unit `at`, with the byte position, line, and column.
    fn fail(p: *Parser, at: u32, msg: []const u8) Error {
        assert(at <= p.len);
        var target: u32 = 0;
        var i: u32 = 0;
        while (i < at) {
            const w = p.width(i);
            target += w.bytes;
            i += w.units;
        }
        // Its loop jumps over a line break and then steps one more byte, so the byte after a
        // break is never a break itself, and the column may count one byte past `at`.
        var pos: u32 = 0;
        var cur: u32 = 0;
        var off: u32 = 0;
        var line: u32 = 1;
        var line_start: u32 = 0;
        while (pos < target) {
            const u = p.unit(cur);
            if (off == 0 and (u == '\r' or u == '\n')) {
                const step: u32 = if (u == '\r' and p.unit(cur + 1) == '\n') 2 else 1;
                pos += step;
                cur += step;
                line += 1;
                line_start = pos;
            }
            const w = p.width(cur);
            if (off + 1 < w.bytes) off += 1 else {
                off = 0;
                cur += w.units;
            }
            pos += 1;
        }
        assert(pos >= line_start);
        var buf: [max_message + 1]u8 = undefined;
        const fmt = "{s} in JSON at position {d} (line {d} column {d})";
        const args = .{ msg, target, line, pos - line_start + 1 };
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..max_message];
        return p.syntax(text[0..@min(text.len, max_message)]);
    }

    /// `unexpected token: '%.*s'` over the token's text, which a NUL byte ends early.
    fn unexpected(p: *Parser) Error {
        if (p.tok.kind == .eof) return p.endOfInput();
        assert(p.tok.end > p.tok.start);
        if (p.tok.kind != .ident) assert(p.tok.kind == .char);
        var buf: [max_message + 1]u8 = undefined;
        const prefix = "unexpected token: '";
        @memcpy(buf[0..prefix.len], prefix);
        var n: u32 = prefix.len;
        var i = p.tok.start;
        while (i < p.tok.end and n < buf.len) : (i += 1) {
            const u = p.unit(i);
            assert(u < 0x80);
            if (u == 0) break;
            buf[n] = @intCast(u);
            n += 1;
        }
        if (n < buf.len) {
            buf[n] = '\'';
            n += 1;
        }
        return p.syntax(buf[0..@min(n, max_message)]);
    }
};

fn isLow(u: u16) bool {
    return u >= 0xDC00 and u < 0xE000;
}

fn isDigit(u: u16) bool {
    return u >= '0' and u <= '9';
}

fn isIdent(u: u16) bool {
    return isDigit(u) or (u >= 'a' and u <= 'z') or (u >= 'A' and u <= 'Z') or u == '_' or u == '$';
}

/// `json_next_token`: skips JSON whitespace and reads the next token into `p.tok`.
fn next(p: *Parser) Error!void {
    assert(p.at <= p.len);
    var u = p.unit(p.at);
    while (u == ' ' or u == '\t' or u == '\n' or u == '\r') : (u = p.unit(p.at)) p.at += 1;
    const start = p.at;
    p.tok = .{ .kind = .char, .start = start, .end = start + 1, .value = .undefined };
    switch (u) {
        '"' => {
            p.at += 1;
            p.tok.value = Value.string(try stringToken(p));
            p.tok.kind = .string;
        },
        'a'...'z', 'A'...'Z', '_', '$' => {
            p.at += 1;
            while (isIdent(p.unit(p.at))) p.at += 1;
            p.tok.kind = .ident;
        },
        '-', '0'...'9' => {
            p.tok.value = try numberToken(p);
            p.tok.kind = .number;
        },
        else => {
            if (u == 0 and start >= p.len) {
                p.tok.kind = .eof;
                p.tok.end = start;
                return;
            }
            if (u >= 0x80) {
                // A pair encodes one code point. Diagnostics use its high surrogate.
                var buf: [40]u8 = undefined;
                const fmt = "Unexpected token '\\u{x:0>4}' in JSON";
                return p.syntax(std.fmt.bufPrint(&buf, fmt, .{u}) catch unreachable);
            }
            p.tok.char = @intCast(u);
            p.at += 1;
        },
    }
    p.tok.end = p.at;
    assert(p.tok.end > p.tok.start);
    assert(p.tok.end <= p.len);
}

/// A compact input usually has a separator or closer right after a value. For anything
/// else, `next` must still report token errors before the enclosing container's error.
fn afterValue(p: *Parser) callconv(heap_mod.hot) Error!void {
    const i = p.at;
    assert(i <= p.len);
    if (!small and i < p.bytes.len) {
        const c = p.bytes[i];
        if (c == ',' or c == ']' or c == '}') {
            p.at = i + 1;
            p.tok = .{ .kind = .char, .char = c, .start = i, .end = p.at, .value = .undefined };
            assert(p.tok.end <= p.len);
            return;
        }
    }
    return next(p);
}

/// `json_parse_number`, with the checks `json_next_token` makes before it.
fn numberToken(p: *Parser) Error!Value {
    const start = p.at;
    if (p.unit(p.at) == '-') {
        if (!isDigit(p.unit(p.at + 1))) return p.fail(p.at, "No number after minus sign");
        p.at += 1;
    }
    assert(isDigit(p.unit(p.at)));
    if (p.unit(p.at) == '0' and isDigit(p.unit(p.at + 1))) return p.fail(p.at, "Unexpected number");
    const digits = p.at;
    var whole: u64 = 0;
    while (isDigit(p.unit(p.at))) : (p.at += 1) whole = whole *% 10 +% (p.unit(p.at) - '0');
    // An integer of up to 15 digits is below 2^53, so its double is exact, as the decimal
    // reader would round it. A minus sign keeps -0.
    const after = p.unit(p.at);
    if (p.at - digits <= 15 and after != '.' and after != 'e' and after != 'E') {
        const x: f64 = @floatFromInt(whole);
        return Value.number(if (digits > start) -x else x);
    }
    if (after == '.') {
        p.at += 1;
        if (!isDigit(p.unit(p.at))) return p.fail(p.at, "Unterminated fractional number");
        const fraction = p.at;
        while (isDigit(p.unit(p.at))) : (p.at += 1) {
            if (!small) whole = whole *% 10 +% (p.unit(p.at) - '0');
        }
        // Clinger's fast path: both integers are exact in binary64, so only the division
        // rounds. Up to 19 digits fit in u64 even before the exactness check.
        if (!small and p.at - digits <= 20 and whole <= 1 << 53 and
            p.unit(p.at) != 'e' and p.unit(p.at) != 'E')
        {
            const powers = comptime blk: {
                var tens: [19]f64 = undefined;
                tens[0] = 1;
                for (1..tens.len) |i| tens[i] = tens[i - 1] * 10;
                break :blk tens;
            };
            const x = @as(f64, @floatFromInt(whole)) / powers[p.at - fraction];
            return Value.number(if (digits > start) -x else x);
        }
    }
    if (p.unit(p.at) == 'e' or p.unit(p.at) == 'E') {
        p.at += 1;
        if (p.unit(p.at) == '+' or p.unit(p.at) == '-') p.at += 1;
        if (!isDigit(p.unit(p.at))) return p.fail(p.at, "Exponent part is missing a number");
        while (isDigit(p.unit(p.at))) p.at += 1;
    }
    assert(p.at <= p.len);
    if (!p.narrow) return Value.number(number.fromString(.{ .wide = p.units[start..p.at] }));
    const text = p.bytes[start..p.at];
    // A short token already holds the validated decimal bytes that `fromString` builds
    // for `parseFloat`. Long numbers still need its bounds on digits and exponent.
    if (text.len <= 32) return Value.number(std.fmt.parseFloat(f64, text) catch unreachable);
    return Value.number(number.fromString(.{ .narrow = text }));
}

/// What a scan of a string token found: its length in units, where it ends, and whether it
/// has an escape or a unit above Latin-1.
const Scan = struct { len: u32, end: u32, escaped: bool, wide: bool };

/// `json_parse_string` after the opening quote. Writes the units into string `out` when it is
/// not 0, so a first call measures and a second fills.
fn scanString(p: *Parser, out: u32) Error!Scan {
    const heap = &p.vm.heap;
    var scan: Scan = .{ .len = 0, .end = p.at, .escaped = false, .wide = false };
    var i = p.at;
    while (true) {
        if (i >= p.len) return p.endOfInput();
        var c = p.unit(i);
        i += 1;
        if (c == '"') break;
        if (c < 0x20) return p.fail(i - 1, "Bad control character in string literal");
        if (c == '\\') {
            scan.escaped = true;
            c = try escape(p, &i);
        }
        if (c >= 0x100) scan.wide = true;
        if (out != 0) {
            if (heap.strWide(out)) heap.wideUnitsMut(out)[scan.len] = c else {
                heap.narrowMut(out)[scan.len] = @intCast(c);
            }
        }
        scan.len += 1;
    }
    scan.end = i;
    assert(scan.len < scan.end - p.at);
    return scan;
}

/// Decodes the escape after a backslash at `i.*`, and moves `i` past it.
fn escape(p: *Parser, i: *u32) Error!u16 {
    assert(i.* <= p.len);
    const e = p.unit(i.*);
    i.* += 1;
    switch (e) {
        'b' => return 8,
        'f' => return 12,
        'n' => return '\n',
        'r' => return '\r',
        't' => return '\t',
        '"', '\\', '/' => return e,
        'u' => {
            var c: u16 = 0;
            var k: u32 = 0;
            while (k < 4) : (k += 1) {
                const h = p.unit(i.*);
                i.* += 1;
                const d = if (h < 0x80) std.fmt.charToDigit(@intCast(h), 16) catch null else null;
                c = (c << 4) | (d orelse return p.fail(i.* - 1, "Bad Unicode escape"));
            }
            assert(i.* <= p.len);
            return c;
        },
        else => {
            if (i.* > p.len) return p.endOfInput();
            return p.fail(i.* - 1, "Bad escaped character");
        },
    }
}

/// The first quote, backslash or control byte terminates an unescaped Latin-1 run.
fn specialByte(bytes: *const [16]u8) u16 {
    const V = @Vector(16, u8);
    const block: V = bytes.*;
    const quotes: u16 = @bitCast(block == @as(V, @splat('"')));
    const slashes: u16 = @bitCast(block == @as(V, @splat('\\')));
    const controls: u16 = @bitCast(block < @as(V, @splat(0x20)));
    return quotes | slashes | controls;
}

/// Reads a string token after its opening quote and returns the string.
fn stringToken(p: *Parser) Error!u32 {
    const start = p.at;
    // Unescaped Latin-1 needs neither a measure pass nor a width check.
    var i = start;
    if (!small and p.narrow) while (p.len - i >= 16) : (i += 16) {
        const mask = specialByte(p.bytes[i..][0..16]);
        if (mask != 0) {
            i += @ctz(mask);
            break;
        }
    };
    while (i < p.bytes.len) : (i += 1) {
        const c = p.bytes[i];
        if (c == '"') {
            p.at = i + 1;
            return p.intern(start, i);
        }
        if (c == '\\' or c < 0x20) break;
    }
    const scan = try scanString(p, 0);
    assert(scan.end > start);
    if (!scan.escaped) {
        assert(!p.narrow);
        assert(scan.len == scan.end - start - 1);
        p.at = scan.end;
        return p.vm.heap.substring(p.s, start, scan.end - 1);
    }
    assert(scan.len < scan.end - start);
    const out = try p.vm.heap.newString(scan.len, scan.wide);
    const filled = try scanString(p, out);
    assert(filled.len == scan.len);
    p.at = scan.end;
    return out;
}

/// Parses JSON text `s` into a value. The members of every
/// open container wait in one array, an object's as key and value pairs, after a marker that
/// holds the enclosing container's start. A container is built at its exact size when it
/// closes.
pub fn parse(vm: *Vm, s: u32) Error!Value {
    const pending = try vm.newArray(0);
    const o = vm.objMut(pending);
    assert(o.b == 0);
    var p: Parser = .{
        .vm = vm,
        .s = s,
        .len = vm.heap.strLen(s),
        .narrow = !vm.heap.strWide(s),
        .pending = pending,
        .items = vm.heap.rawMut(Value, o.a)[0..o.c],
    };
    defer o.b = p.used;
    if (!small and p.narrow and p.len >= 1024) {
        if (try integerArray(vm, vm.heap.narrow(s))) |array| return array;
    }
    const cache = &vm.json_tokens;
    if (!small and p.len >= 1024 and !vm.gc_retry and vm.heap.inject == 0) {
        const same = cache.epoch == vm.collections and cache.source != 0 and
            vm.heap.strEql(cache.source, s);
        if (same and cache.count != 0)
            return replay(&p, vm.heap.raw(Value, cache.cell)[0..cache.count]);
        // One speculative tape per collection. A different source must repeat first.
        const record = cache.source == 0 or cache.epoch != vm.collections or same;
        cache.* = .{ .epoch = vm.collections, .source = s };
        if (record and p.len <= (vm.heap.limit -| vm.heap.top) / 16) {
            cache.cell = try vm.heap.rawCell(.bytes, p.len * 2);
            p.tape = vm.heap.rawMut(Value, cache.cell);
        }
    }
    if (p.narrow) p.bytes = vm.heap.narrow(s) else p.units = vm.heap.wideUnits(s);
    if (p.narrow) assert(p.bytes.len == p.len);
    // The innermost open container's first member, its depth, and whether it is an array.
    var start: u32 = 0;
    var depth: u32 = 0;
    var is_array = false;
    try next(&p);
    while (true) {
        if (depth >= max_parse_depth) {
            return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
        }
        var v: Value = undefined;
        if (try value(&p)) |scalar| {
            p.record(scalar);
            v = scalar;
        } else {
            // A container opened: the marker saves the enclosing one's state.
            const marker = start * 2 + @intFromBool(is_array);
            try p.push(Value.number(@floatFromInt(marker)));
            start = p.used;
            depth += 1;
            is_array = p.isChar('[');
            if (is_array) {
                try next(&p);
                if (!p.isChar(']')) continue;
            } else if (try objectKey(&p, start)) {
                continue;
            }
            try afterValue(&p);
            v = try closeContainer(&p, &start, &is_array);
            depth -= 1;
        }
        while (true) {
            if (depth == 0) {
                if (p.tok.kind != .eof) return p.syntax("unexpected data at the end");
                assert(p.at == p.len);
                if (!small and p.tape.len != 0) {
                    cache.count = p.recorded;
                    // Leave space to replay the tape before collection discards it.
                    vm.collect_after = @max(
                        vm.collect_after,
                        vm.heap.top - vm.pinned +| Vm.collection_window,
                    );
                }
                return v;
            }
            try p.push(v);
            if (p.isChar(',')) {
                if (is_array) try next(&p) else _ = try objectKey(&p, start);
                break;
            }
            if (p.isChar(if (is_array) ']' else '}')) {
                try afterValue(&p);
                v = try closeContainer(&p, &start, &is_array);
                depth -= 1;
                continue;
            }
            const msg = if (is_array)
                "Expected ',' or ']' after array element"
            else
                "Expected ',' or '}' after property value";
            return p.fail(p.tok.start, msg);
        }
    }
}

// Count compact integer arrays before allocation. The result needs neither a copy of
// each token nor a growing stack of pending values. Leave diagnostics to the full parser.
fn integerArray(vm: *Vm, bytes: []const u8) Error!?Value {
    assert(bytes.len >= 1024);
    const end = bytes.len - 1;
    if (bytes[0] != '[' or bytes[end] != ']') return null;
    var count: u32 = 0;
    var pos: u32 = 1;
    while (true) {
        pos += @intFromBool(bytes[pos] == '-');
        const digits = pos;
        while (isDigit(bytes[pos])) pos += 1;
        if (digits == pos or pos - digits > 15) return null;
        if (bytes[digits] == '0' and pos != digits + 1) return null;
        count += 1;
        if (pos == end) break;
        if (bytes[pos] != ',') return null;
        pos += 1;
    }
    const array = try vm.newArray(count);
    pos = 1;
    for (vm.elementsMut(array)) |*item| {
        const negative = bytes[pos] == '-';
        pos += @intFromBool(negative);
        var n: u64 = 0;
        while (isDigit(bytes[pos])) : (pos += 1) n = n * 10 + (bytes[pos] - '0');
        const x: f64 = @floatFromInt(n);
        item.* = Value.number(if (negative) -x else x);
        pos += 1;
    }
    assert(pos == bytes.len);
    return array;
}

/// Decode a compact record of small integers straight from a host buffer. Validate
/// before allocating. Other spellings and larger records take the full parser.
pub fn integerRecord(vm: *Vm, bytes: []const u8) Error!?Value {
    if (bytes.len < 6 or bytes.len > 256 or bytes[0] != '{' or bytes[bytes.len - 1] != '}')
        return null;
    var keys: [heap_mod.max_inline][]const u8 = undefined;
    var pairs: [heap_mod.max_inline * 2]Value = undefined;
    var pos: u32 = 1;
    for (&keys, 0..) |*key, i| {
        if (bytes[pos] != '"') return null;
        pos += 1;
        const start = pos;
        while (bytes[pos] != '"') : (pos += 1) {
            if (bytes[pos] < 32 or bytes[pos] >= 128 or bytes[pos] == '\\' or pos + 1 == bytes.len)
                return null;
        }
        key.* = bytes[start..pos];
        if (bytes[pos + 1] != ':') return null;
        pos += 2;
        const negative = bytes[pos] == '-';
        pos += @intFromBool(negative);
        const digits = pos;
        var n: u32 = 0;
        while (isDigit(bytes[pos])) : (pos += 1) {
            if (pos - digits == 9) return null;
            n = 10 * n + (bytes[pos] - '0');
        }
        if (digits == pos or (bytes[digits] == '0' and pos > digits + 1)) return null;
        const x: f64 = @floatFromInt(n);
        pairs[i * 2 + 1] = Value.number(if (negative) -x else x);
        if (pos + 1 == bytes.len) {
            for (keys[0 .. i + 1], 0..) |k, j| pairs[j * 2] = Value.string(try vm.heap.latin1(k));
            return try closeObject(vm, pairs[0 .. 2 * (i + 1)]);
        }
        if (bytes[pos] != ',') return null;
        pos += 1;
    }
    return null;
}

/// Postfix tokens hold immutable scalars and keys. An object tag encodes a container's
/// arity and kind, never a reference to an object the previous caller could have changed.
fn replay(p: *Parser, tape: []const Value) Error!Value {
    assert(p.used == 0);
    for (tape) |token| {
        if (!token.isObject()) {
            try p.push(token);
            continue;
        }
        const desc = token.payload() - 1;
        const from = p.used - (desc >> 1);
        const v = try container(p.vm, p.items[from..p.used], desc & 1 != 0);
        p.used = from;
        try p.push(v);
    }
    assert(p.used == 1);
    return p.items[0];
}

/// Builds the innermost open container from its members in `pending`, drops them and its
/// marker, and restores the enclosing container's `start` and `is_array` from the marker.
fn closeContainer(p: *Parser, start: *u32, is_array: *bool) Error!Value {
    const from = start.*;
    assert(from >= 1);
    assert(from <= p.used);
    const items = p.items[from..p.used];
    const out = try container(p.vm, items, is_array.*);
    if (!small)
        p.record(Value.object(1 + (p.used - from) * 2 + @as(u32, @intFromBool(is_array.*))));
    const marker: u32 = @intFromFloat(p.items[from - 1].asNumber());
    p.used = from - 1;
    start.* = marker / 2;
    is_array.* = marker % 2 == 1;
    return out;
}

fn container(vm: *Vm, items: []const Value, is_array: bool) Error!Value {
    if (!is_array) return closeObject(vm, items);
    const a = try vm.newArray(@intCast(items.len));
    @memcpy(vm.elementsMut(a), items);
    return a;
}

/// An object of the key and value pairs in `pending`. A repeated key keeps its first place and
/// takes the last value, as CreateDataProperty on an existing key does.
fn closeObject(vm: *Vm, items: []const Value) Error!Value {
    assert(items.len % 2 == 0);
    const pairs: u32 = @intCast(items.len / 2);
    if (pairs == 0) return vm.newObject(vm.realm.object, .plain);
    // A small object holds its members inline (`heap.inline_props`), a larger one in a props
    // cell of exact size.
    const o = try vm.newPlainObject(
        vm.realm.object,
        if (pairs <= heap_mod.max_inline) pairs else 0,
    );
    if (pairs > heap_mod.max_inline) {
        const cell = try vm.heap.rawCell(.props, pairs * @sizeOf(heap_mod.Prop));
        vm.objMut(o).props = cell;
        vm.objMut(o).cap = pairs;
    }
    assert(vm.heap.capacity(o.payload()) >= pairs);
    vm.heap.mark(vm.obj(o).props, 16 + pairs * @sizeOf(heap_mod.Prop));
    const base: [*]heap_mod.Prop = @ptrCast(@alignCast(&vm.heap.bytes[vm.obj(o).props + 16]));
    const props = base[0..pairs];
    var seen: u64 = 0;
    var count: u32 = 0;
    var i: u32 = 0;
    while (i < pairs) : (i += 1) {
        const k = items[i * 2].payload();
        const v = items[i * 2 + 1];
        // Only a repeated first unit could start a duplicate key. Collisions and empty
        // strings still take the full comparison, including across widths.
        const first = if (small or vm.heap.strLen(k) == 0) 0 else vm.heap.unit(k, 0);
        const bit = @as(u64, 1) << @truncate(first);
        const same = if (seen & bit == 0) null else for (props[0..count], 0..) |q, j| {
            if (vm.heap.strEql(q.key, k)) break @as(?u32, @intCast(j));
        } else null;
        seen |= bit;
        if (same) |j| props[j].value = v else {
            props[count] = .{ .key = k, .flags = 0, .value = v };
            count += 1;
        }
    }
    assert(count >= 1);
    assert(count <= pairs);
    vm.objMut(o).count = count;
    return o;
}

/// `json_parse_value` for the current token. Returns null at a container's opener, which
/// `parse` opens.
fn value(p: *Parser) Error!?Value {
    const t = p.tok;
    assert(t.end >= t.start);
    switch (t.kind) {
        .string, .number => {
            try afterValue(p);
            return t.value;
        },
        .ident => {
            const v: Value = ident: {
                if (identIs(p, "true")) break :ident .true;
                if (identIs(p, "false")) break :ident .false;
                if (identIs(p, "null")) break :ident .null;
                return p.unexpected();
            };
            try afterValue(p);
            return v;
        },
        .eof => return p.endOfInput(),
        .char => {},
    }
    assert(t.kind == .char);
    if (t.char != '[' and t.char != '{') return p.unexpected();
    return null;
}

fn identIs(p: *const Parser, word: []const u8) bool {
    assert(p.tok.kind == .ident);
    assert(word.len > 0);
    if (p.tok.end - p.tok.start != word.len) return false;
    for (word, 0..) |c, i| if (p.unit(p.tok.start + @as(u32, @intCast(i))) != c) return false;
    return true;
}

fn keySlot(bytes: []const u8) u8 {
    assert(bytes.len >= 3);
    const prefix: u32 = std.mem.readInt(u16, bytes[1..3], .little);
    return @intCast((prefix *% 0x9E3779B1) >> 27);
}

/// Returns false for an empty object. Try the whole key and colon before tokenizing. Its prefix
/// predicts a cache slot, but only equal bytes can skip the scan.
fn objectKey(p: *Parser, start: u32) Error!bool {
    const n = p.used - start;
    assert(n % 2 == 0);
    if (!small and p.narrow and p.at + 2 < p.len) {
        const i = p.by_initial[keySlot(p.bytes[p.at..])];
        const spelling = p.spellings[i];
        if (spelling.len != 0 and std.mem.startsWith(u8, p.bytes[p.at..], spelling)) {
            p.at += @intCast(spelling.len);
            try next(p);
            p.record(Value.string(p.keys[i]));
            try p.push(Value.string(p.keys[i]));
            return true;
        }
    }
    try next(p);
    if (n == 0 and p.isChar('}')) return false;
    if (p.tok.kind != .string) return p.fail(p.tok.start, "Expected property name or '}'");
    const k = p.tok.value;
    assert(k.isString());
    p.rememberKey(k.payload());
    try next(p);
    if (!p.isChar(':')) return p.fail(p.tok.start, "Expected ':' after property name");
    try next(p);
    p.record(k);
    try p.push(k);
    return true;
}

fn parseFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    assert(args.len <= std.math.maxInt(u32));
    assert(vm.realm.syntax_error != 0);
    if (vm_mod.isCallable(vm, arg(args, 1))) return vm.slowPath("jsonParse");
    return parse(vm, try vm_mod.toStr(vm, arg(args, 0)));
}

/// `JSON.rawJSON(text)`: a frozen object with no prototype that holds JSON text for a
/// primitive. Its first and last units must be a
/// lowercase letter, a digit, `-`, or `"`, and it parses.
fn rawJSON(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const n = vm.heap.strLen(s);
    const ok = n > 0 and rawEdge(vm.heap.unit(s, 0)) and rawEdge(vm.heap.unit(s, n - 1));
    if (!ok) return vm.throwError(vm.realm.syntax_error, "invalid rawJSON string");
    _ = parse(vm, s) catch |err| switch (err) {
        error.Throw => return vm.throwError(vm.realm.syntax_error, "invalid rawJSON string"),
        else => return err,
    };
    const o = try vm.newObject(0, .plain);
    try vm_mod.setOwn(
        vm,
        o,
        try vm.key("rawJSON"),
        Value.string(s),
        vm_mod.prop_readonly | vm_mod.prop_nonconfig,
    );
    vm.objMut(o).bits |= heap_mod.is_raw_json;
    vm.objMut(o).lock = heap_mod.lock_closed | heap_mod.lock_sealed | heap_mod.lock_frozen;
    assert(vm.obj(o).proto == 0);
    return o;
}

fn rawEdge(u: u16) bool {
    return (u >= 'a' and u <= 'z') or (u >= '0' and u <= '9') or u == '-' or u == '"';
}

fn isRawJSON(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (!v.isObject()) return .false;
    return Value.boolean(vm.obj(v).bits & heap_mod.is_raw_json != 0);
}

/// Where `stringify` writes: a count of code units, or a string it fills.
const Sink = struct {
    vm: *Vm,
    /// The `toJSON` key, made once per `stringify`, which `prepare` looks up on each value.
    to_json: u32,
    /// What `toJSON` reads through the last two prototypes `prepare` met. A walk runs no
    /// JavaScript, so no prototype changes during it.
    protos: [2]Proto = @splat(.{ .at = 0, .found = .{ .value = .undefined } }),
    /// Quoted keys and colons refer directly to the output, without a second buffer.
    prefixes: [if (small) 0 else 16]Prefix = @splat(.{}),
    len: u32 = 0,
    out: u32 = 0,
    wide: bool = false,
    write: bool = false,
    /// A direct walk's bytes: 16 bytes past the heap's top, at most `cap` of them.
    direct: bool = false,
    base: [*]u8 = undefined,
    cap: u32 = 0,
    /// A direct walk met what it cannot write in place: a wide unit, no room, or a value whose
    /// writing allocates.
    failed: bool = false,
    /// A promise ends the walk with a retry, as `Options.stop_at_promise` asks.
    stop_at_promise: bool = false,

    const Prefix = struct { key: u32 = 0, start: u32 = 0, len: u32 = 0 };

    fn unit(s: *Sink, u: u16) callconv(heap_mod.hot) void {
        if (s.direct) {
            if (u >= 0x100 or s.len >= s.cap) {
                s.failed = true;
                return;
            }
            s.base[s.len] = @intCast(u);
            s.len += 1;
            return;
        }
        if (s.write) assert(s.out != 0);
        if (s.write) {
            assert(s.len < s.vm.heap.strLen(s.out));
            if (s.vm.heap.strWide(s.out)) s.vm.heap.wideUnitsMut(s.out)[s.len] = u else {
                s.vm.heap.narrowMut(s.out)[s.len] = @intCast(u);
            }
        } else if (u >= 0x100) s.wide = true;
        s.len += 1;
    }

    /// Writes Latin-1 `text`, which never makes the output wide, in one copy.
    fn latin1(s: *Sink, text: []const u8) callconv(heap_mod.hot) void {
        const n: u32 = @intCast(text.len);
        if (s.direct) {
            if (n > s.cap - @min(s.len, s.cap)) {
                s.failed = true;
                return;
            }
            @memcpy(s.base[s.len..][0..n], text);
            s.len += n;
            return;
        }
        if (s.write) {
            assert(s.len + n <= s.vm.heap.strLen(s.out));
            if (s.vm.heap.strWide(s.out)) {
                for (s.vm.heap.wideUnitsMut(s.out)[s.len..][0..n], text) |*d, c| d.* = c;
            } else @memcpy(s.vm.heap.narrowMut(s.out)[s.len..][0..n], text);
        }
        s.len += n;
        assert(s.len >= n);
    }

    fn ascii(s: *Sink, text: []const u8) void {
        assert(text.len > 0);
        const before = s.len;
        s.latin1(text);
        if (!s.failed) assert(s.len == before + text.len);
    }
};

/// The indentation and the property list of a `stringify` call. `gap` counts spaces, or with
/// bit 31 set counts the units of the gap string, at most 10.
/// `stop_at_promise` sends a value holding a promise to JavaScript, as a `toJSON` does, so a
/// tool call waits for the promise instead of sending `{}`.
pub const Options = struct { gap: u32, replacer_keys: Value, stop_at_promise: bool = false };

/// How a walk ended: with output, with no JSON form, or at a call it must leave to JavaScript.
const Outcome = enum { written, absent, retry };

/// `__intrinsics.stringify(value, keys, gap)`, where `JSON.stringify` already turned the
/// replacer into a list of unique keys or undefined, and the space into a gap string. Returns
/// the native itself when the value needs a call into JavaScript.
fn stringifyFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const self = vm.current_native;
    const keys = arg(args, 1);
    const space = arg(args, 2);
    if (keys != .undefined) assert(vm.obj(keys).class == .array);
    if (space != .undefined) assert(space.isString());
    const gap_str: u32 = if (space.isString()) space.payload() else 0;
    const gap_len: u32 = if (gap_str != 0) @min(10, vm.heap.strLen(gap_str)) else 0;
    const gap: u32 = if (gap_len > 0) gap_len | (1 << 31) else 0;
    const options: Options = .{ .gap = gap, .replacer_keys = keys };
    return try run(vm, arg(args, 0), options, gap_str) orelse self;
}

/// `__intrinsics.unbox(v)`: the primitive inside a Number, String, or Boolean object, else `v`.
fn unboxFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (!v.isObject()) return v;
    const o = vm.obj(v);
    if (o.class == .box) assert(!o.value.isObject());
    assert(v.payload() != 0);
    return if (o.class == .box) o.value else v;
}

/// `JSON.stringify(v)` for a host: a `toJSON` method in JavaScript throws a TypeError here.
pub fn stringify(vm: *Vm, v: Value, options: Options, gap_str: u32) Error!Value {
    if (options.gap & (1 << 31) != 0) assert(gap_str != 0);
    if (options.replacer_keys != .undefined) assert(options.replacer_keys.isObject());
    return try run(vm, v, options, gap_str) orelse
        vm.throwType("toJSON methods are not supported", .{});
}

/// Writes `v`. Returns null when it needs a call into JavaScript.
pub fn run(vm: *Vm, v: Value, options: Options, gap_str: u32) Error!?Value {
    const to_json = try vm.key("toJSON");
    // A replacer list reads each key through `toKey` and `getProp`, which may allocate.
    if (options.replacer_keys == .undefined) switch (try direct(vm, v, options, gap_str, to_json)) {
        .result => |r| return r,
        .measure => {},
    };
    const stop = options.stop_at_promise;
    var count: Sink = .{ .vm = vm, .to_json = to_json, .stop_at_promise = stop };
    switch (try walk(vm, v, options, gap_str, &count)) {
        .written => {},
        .absent => return .undefined,
        .retry => return null,
    }
    const out = try vm.heap.newString(count.len, count.wide);
    var fill: Sink = .{
        .vm = vm,
        .to_json = to_json,
        .out = out,
        .write = true,
        .stop_at_promise = stop,
    };
    const again = try walk(vm, v, options, gap_str, &fill);
    assert(again == .written);
    assert(fill.len == count.len);
    return Value.string(out);
}

const Direct = union(enum) { result: ?Value, measure };

/// Writes `v` in one walk past the heap's top and claims the bytes as a string. Returns
/// `measure` when the walk failed, and the measured path writes the value instead.
fn direct(vm: *Vm, v: Value, options: Options, gap_str: u32, to_json: u32) Error!Direct {
    const top = vm.heap.top;
    const room = vm.heap.limit -| top;
    // The header and up to 15 bytes of padding follow the text, short of `limit`.
    if (room <= 32) return .measure;
    var sink: Sink = .{
        .vm = vm,
        .to_json = to_json,
        .direct = true,
        .base = vm.heap.bytes.ptr + top + 16,
        .cap = room - 32,
        .stop_at_promise = options.stop_at_promise,
    };
    const outcome = try walk(vm, v, options, gap_str, &sink);
    assert(vm.heap.top == top);
    switch (outcome) {
        .absent => return .{ .result = .undefined },
        .retry => return .{ .result = null },
        .written => {},
    }
    if (sink.failed) return .measure;
    return .{ .result = Value.string(vm.heap.claimNarrow(sink.len)) };
}

/// A container being written: the value, its keys for an object, and the next index.
const Level = struct { v: Value, keys: Value, i: u32, any: bool };

const max_depth = 1024;

/// Writes `root`, or reports that it has no JSON form or needs JavaScript.
fn walk(vm: *Vm, root: Value, options: Options, gap_str: u32, sink: *Sink) Error!Outcome {
    assert(sink.len == 0);
    const first = try prepare(vm, root, sink) orelse return .retry;
    if (!serializable(vm, first)) return .absent;
    if (try scalarOut(vm, first, sink)) return .written;
    // A native never reenters the interpreter. Borrow the idle regexp stack so a shallow
    // report touches only its own levels. Safe modes fill an undefined local at its
    // declaration, so only the fallback frame declares the 24 KiB array.
    if (vm.regexp_scratch.len >= @sizeOf([max_depth]Level) and
        @intFromPtr(vm.regexp_scratch.ptr) % @alignOf(Level) == 0)
        return walkLevels(vm, first, options, gap_str, sink, @ptrCast(@alignCast(vm.regexp_scratch.ptr)));
    return walkOnStack(vm, first, options, gap_str, sink);
}

/// Walks with its levels on the native stack, for a VM without a large enough regexp stack.
noinline fn walkOnStack(vm: *Vm, first: Value, options: Options, gap_str: u32, sink: *Sink) Error!Outcome {
    var fallback: [max_depth]Level = undefined;
    return walkLevels(vm, first, options, gap_str, sink, &fallback);
}

/// Writes the container `first` through the level stack `levels`.
fn walkLevels(
    vm: *Vm,
    first: Value,
    options: Options,
    gap_str: u32,
    sink: *Sink,
    levels: *[max_depth]Level,
) Error!Outcome {
    assert(sink.len == 0 or sink.failed);
    assert(first.isObject() or first.isBigInt());
    levels[0] = try open(vm, first, options, sink);
    var depth: u32 = 1;
    while (depth > 0) {
        assert(depth <= max_depth);
        if (sink.failed) return .written;
        const level = &levels[depth - 1];
        const member = try nextChild(vm, level, options, gap_str, depth, sink);
        const next_value = switch (member) {
            .done => {
                close(vm, level, options, gap_str, depth - 1, sink);
                depth -= 1;
                continue;
            },
            .retry => return .retry,
            .full => return .written,
            .child => |m| m,
        };
        if (depth >= max_depth) {
            return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
        }
        for (levels[0..depth]) |l| {
            if (l.v == next_value) return vm.throwType("circular reference", .{});
        }
        levels[depth] = try open(vm, next_value, options, sink);
        depth += 1;
        assert(next_value.isObject());
    }
    return .written;
}

/// Applies Date's `toJSON` and unwraps a boxed primitive. Returns null for any other callable
/// `toJSON`, which only JavaScript may call.
fn prepare(vm: *Vm, v: Value, sink: *Sink) callconv(heap_mod.hot) Error!?Value {
    if (!v.isObject() and !v.isBigInt()) return v;
    return prepareObject(vm, v, sink);
}

fn prepareObject(vm: *Vm, v: Value, sink: *Sink) Error!?Value {
    // A BigInt reads `toJSON` too (ECMA-262 25.5.2.2 SerializeJSONProperty), and only
    // JavaScript may call one.
    if (v.isBigInt()) return switch (try vm_mod.lookup(vm, v, sink.to_json)) {
        .value => |f| if (vm_mod.isCallable(vm, f)) null else v,
        .accessor, .proxy => null,
    };
    assert(v.isObject());
    // A getter among the properties runs only in JavaScript.
    if (vm.obj(v).bits & heap_mod.has_accessor != 0) return null;
    // A proxy's traps run only in JavaScript.
    if (vm.obj(v).class == .proxy) return null;
    if (sink.stop_at_promise and vm.obj(v).class == .promise) return null;
    const to_json = switch (try toJsonOf(vm, v, sink)) {
        .value => |f| f,
        .accessor, .proxy => return null,
    };
    const o = vm.obj(v);
    if (to_json.isObject() and vm_mod.isCallable(vm, to_json)) {
        const date_to_json = builtins.nativeId("Date.prototype.toJSON");
        const is_date_method = vm.obj(to_json).class == .native and
            vm.obj(to_json).a == date_to_json;
        if (!is_date_method or o.class != .date) return null;
        assert(o.value.isNumber());
        // Its ISO text is a new string, which a direct walk must not allocate.
        if (sink.direct) {
            sink.failed = true;
            return .null;
        }
        const t = o.value.asNumber();
        if (!std.math.isFinite(t)) return .null;
        var buf: [32]u8 = undefined;
        const iso = @import("date.zig").toISOString(t, &buf);
        assert(iso.len > 0);
        return Value.string(try vm.heap.latin1(iso));
    }
    if (o.class == .box) assert(!o.value.isObject());
    if (o.class == .box) {
        if (o.value.isNumber() or o.value.isString()) return null;
        if (!o.value.isSymbol()) return o.value;
    }
    return v;
}

/// A prototype and what `toJSON` reads through it.
const Proto = struct { at: u32, found: vm_mod.Found };

/// What `toJSON` reads on object `v`: its own property, or for a plain object or an array,
/// which keep no `toJSON` outside their property tables, the prototype's answer from the cache.
fn toJsonOf(vm: *Vm, v: Value, sink: *Sink) Error!vm_mod.Found {
    const o = vm.obj(v);
    if (o.class != .plain and o.class != .array) return vm_mod.lookup(vm, v, sink.to_json);
    if (o.count != 0) for (vm_mod.props(vm, v.payload())) |p| {
        if (p.flags & vm_mod.prop_private != 0) continue;
        if (vm.heap.strLen(p.key) != "toJSON".len) continue;
        if (!vm.heap.strEql(p.key, sink.to_json)) continue;
        if (p.flags & vm_mod.prop_accessor != 0) return .{ .accessor = p.value };
        return .{ .value = vm_mod.dataValue(vm, p) };
    };
    if (o.proto == 0) return .{ .value = .undefined };
    for (sink.protos) |c| if (c.at == o.proto) return c.found;
    const found = try vm_mod.lookup(vm, Value.object(o.proto), sink.to_json);
    sink.protos[1] = sink.protos[0];
    sink.protos[0] = .{ .at = o.proto, .found = found };
    assert(sink.protos[0].at != 0);
    return found;
}

fn serializable(vm: *Vm, v: Value) bool {
    if (v == .hole) assert(!vm_mod.isCallable(vm, v));
    if (v.isObject()) return !vm_mod.isCallable(vm, v);
    return v != .undefined and !v.isSymbol();
}

/// Writes a non-container value. Returns false for an object or array.
fn scalarOut(vm: *Vm, v: Value, sink: *Sink) Error!bool {
    const before = sink.len;
    defer assert(sink.len >= before);
    if (v.isNumber()) {
        const x = v.asNumber();
        if (!std.math.isFinite(x)) {
            sink.ascii("null");
        } else {
            var buf: [40]u8 = undefined;
            sink.ascii(number.toString(x, &buf));
        }
        return true;
    }
    switch (v.tag().?) {
        .null, .undefined, .hole, .symbol => sink.ascii("null"),
        .bigint => return vm.throwType("BigInt are forbidden in JSON.stringify", .{}),
        .boolean => sink.ascii(if (v == .true) "true" else "false"),
        .string => quote(vm, v.payload(), sink),
        .object => {
            if (vm.obj(v).bits & heap_mod.is_raw_json == 0) return false;
            // Reading the text makes its key, which a direct walk must not allocate.
            if (sink.direct) {
                sink.failed = true;
                return true;
            }
            const text = try vm_mod.getProp(vm, v, try vm.key("rawJSON"));
            assert(text.isString());
            const t = text.payload();
            var i: u32 = 0;
            while (i < vm.heap.strLen(t)) : (i += 1) sink.unit(vm.heap.unit(t, i));
        },
    }
    return true;
}

/// Writes string `s` quoted.
fn quote(vm: *Vm, s: u32, sink: *Sink) void {
    assert(s != 0);
    sink.unit('"');
    if (!vm.heap.strWide(s)) return quoteLatin1(vm.heap.narrow(s), sink);
    quoteWide(vm, s, sink);
}

/// The rest of `quote` for a UTF-16 string. It stays out of line, so the Latin-1 path that
/// most strings take compiles small.
noinline fn quoteWide(vm: *Vm, s: u32, sink: *Sink) void {
    assert(vm.heap.strWide(s));
    const n = vm.heap.strLen(s);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const u = vm.heap.unit(s, i);
        if (u >= 0xD800 and u < 0xE000) {
            if (!isLow(u) and i + 1 < n and isLow(vm.heap.unit(s, i + 1))) {
                sink.unit(u);
                i += 1;
                sink.unit(vm.heap.unit(s, i));
            } else quotedEscape(u, sink);
        } else if (u < 0x20 or u == '"' or u == '\\') {
            quotedEscape(u, sink);
        } else {
            sink.unit(u);
        }
    }
    sink.unit('"');
    if (!sink.failed) assert(sink.len >= n + 2);
}

/// The rest of `quote` for a Latin-1 string, which holds no surrogate: copies each run that
/// needs no escape in one piece.
fn quoteLatin1(text: []const u8, sink: *Sink) void {
    const before = sink.len;
    var start: u32 = 0;
    // With room for the original text and closing quote, copy as we scan. Only the first
    // escape needs to switch to individually checked writes.
    if (!small and sink.direct and text.len < sink.cap - before) {
        while (text.len - start >= 16) : (start += 16) {
            const block = text[start..][0..16];
            if (specialByte(block) != 0) break;
            sink.base[before + start ..][0..16].* = block.*;
        }
        while (start < text.len) : (start += 1) {
            const c = text[start];
            if (c < 0x20 or c == '"' or c == '\\') break;
            sink.base[before + start] = c;
        } else {
            sink.base[before + text.len] = '"';
            sink.len += @intCast(text.len + 1);
            return;
        }
        sink.len += start;
    }
    for (text[start..], start..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        if (i > start) sink.latin1(text[start..i]);
        start = @intCast(i + 1);
        quotedEscape(c, sink);
    }
    if (text.len > start) sink.latin1(text[start..]);
    sink.unit('"');
    if (!sink.failed) assert(sink.len >= before + text.len + 1);
}

fn quotedEscape(u: u16, sink: *Sink) void {
    const before = sink.len;
    switch (u) {
        '"' => sink.ascii("\\\""),
        '\\' => sink.ascii("\\\\"),
        '\n' => sink.ascii("\\n"),
        '\r' => sink.ascii("\\r"),
        '\t' => sink.ascii("\\t"),
        8 => sink.ascii("\\b"),
        12 => sink.ascii("\\f"),
        else => {
            const digits = "0123456789abcdef";
            const buf = [6]u8{
                '\\',
                'u',
                digits[u >> 12],
                digits[(u >> 8) & 0xf],
                digits[(u >> 4) & 0xf],
                digits[u & 0xf],
            };
            sink.ascii(&buf);
        },
    }
    if (!sink.failed) assert(sink.len >= before + 2);
    assert(sink.len <= before + 6);
}

fn open(vm: *Vm, v: Value, options: Options, sink: *Sink) Error!Level {
    const is_array = vm.obj(v).class == .array;
    sink.unit(if (is_array) '[' else '{');
    const target = if (vm.obj(v).class == .proxy) Value.object(vm.obj(v).a) else v;
    const keys: Value = keys: {
        if (is_array) break :keys .undefined;
        if (options.replacer_keys != .undefined) break :keys options.replacer_keys;
        if (plainData(vm, target, sink)) break :keys .null;
        // The key list is a new array, which a direct walk must not allocate. The walk stops
        // before it reads this level.
        if (sink.direct) {
            sink.failed = true;
            break :keys .null;
        }
        break :keys try iter.ownKeys(vm, target);
    };
    if (!is_array and keys != .null) assert(keys.isObject());
    if (!sink.failed) assert(sink.len > 0);
    return .{ .v = v, .keys = keys, .i = 0, .any = false };
}

/// Whether `v` is a plain object whose own properties are all data properties with no array
/// index key. Its members are then its props in order, so the walk reads them in place and
/// lists no keys. A walk runs no JavaScript, so the props stay put while it reads them.
fn plainData(vm: *Vm, v: Value, sink: *const Sink) bool {
    assert(v.isObject());
    if (vm.obj(v).class != .plain) return false;
    for (vm_mod.props(vm, v.payload())) |p| {
        if (p.flags & vm_mod.prop_accessor != 0) return false;
        // A direct walk only writes keys of plain data objects, never index keys.
        if (!small and
            sink.prefixes[vm_mod.ownSlot(p.key, 0) % sink.prefixes.len].key == p.key) continue;
        if (vm_mod.arrayIndex(vm, p.key) != null) return false;
    }
    assert(vm.obj(v).class == .plain);
    return true;
}

/// The count of members a container's level steps through.
fn memberCount(vm: *Vm, level: *const Level) callconv(heap_mod.hot) u32 {
    if (level.keys == .undefined) return vm.obj(level.v).b;
    if (level.keys == .null) return vm.obj(level.v).count;
    assert(level.keys.isObject());
    return vm.obj(level.keys).b;
}

fn newline(options: Options, gap_str: u32, depth: u32, sink: *Sink) void {
    assert(options.gap != 0);
    assert(options.gap & 0x7FFF_FFFF <= 10);
    if (options.gap & (1 << 31) != 0) assert(gap_str != 0);
    sink.unit('\n');
    var d: u32 = 0;
    while (d < depth) : (d += 1) {
        if (options.gap & (1 << 31) != 0) {
            const n = options.gap & 0xFF;
            var i: u32 = 0;
            while (i < n) : (i += 1) sink.unit(sink.vm.heap.unit(gap_str, i));
        } else {
            var i: u32 = 0;
            while (i < options.gap) : (i += 1) sink.unit(' ');
        }
    }
}

/// A nested container, the end of this one, a failed direct write, or a call to JavaScript.
const Member = union(enum) { child: Value, done, full, retry };

fn writeKey(vm: *Vm, sink: *Sink, k: u32) callconv(heap_mod.hot) void {
    assert(k != 0);
    const i = vm_mod.ownSlot(k, 0);
    const start = sink.len;
    if (!small and sink.direct) {
        const cache = &sink.prefixes[i % sink.prefixes.len];
        if (cache.key == k) {
            assert(cache.start + cache.len <= start);
            // Copy a short prefix in two fixed-width moves. The ranges within each
            // prefix may overlap, but both reads precede the current write position.
            if (cache.len >= 4 and cache.len <= 8 and cache.len <= sink.cap - start) {
                const tail = cache.len - 4;
                sink.base[start..][0..4].* = sink.base[cache.start..][0..4].*;
                sink.base[start + tail ..][0..4].* = sink.base[cache.start + tail ..][0..4].*;
                sink.len += cache.len;
            } else sink.latin1(sink.base[cache.start..][0..cache.len]);
            return;
        }
    }
    quote(vm, k, sink);
    sink.unit(':');
    if (!small and sink.direct and !sink.failed) {
        const cache = &sink.prefixes[i % sink.prefixes.len];
        cache.* = .{ .key = k, .start = start, .len = sink.len - start };
    }
}

/// Write a run of scalar members before returning to `walk` for a nested container. No
/// JavaScript or collection runs here, so the array elements and property table stay put.
fn nextChild(
    vm: *Vm,
    level: *Level,
    options: Options,
    gap_str: u32,
    depth: u32,
    sink: *Sink,
) Error!Member {
    const is_array = level.keys == .undefined;
    assert(depth > 0);
    assert(is_array == (vm.obj(level.v).class == .array));
    const count = memberCount(vm, level);
    if (level.i == count) return .done;
    const elements = if (is_array) vm.elements(level.v) else &.{};
    const props = if (level.keys == .null) vm_mod.props(vm, level.v.payload()) else &.{};
    while (level.i < count) {
        const i = level.i;
        level.i += 1;
        var k: u32 = undefined;
        var raw: Value = undefined;
        if (is_array) {
            if (level.any) sink.unit(',');
            level.any = true;
            if (options.gap != 0) newline(options, gap_str, depth, sink);
            // A hole reads through the prototype chain by a key string, which a direct walk
            // must not allocate.
            raw = if (i < elements.len) elements[i] else .hole;
            if (raw == .hole) {
                if (sink.direct) {
                    sink.failed = true;
                    return .full;
                }
                raw = try vm_mod.readElement(vm, level.v, i);
            }
        } else if (level.keys == .null) {
            const p = props[i];
            if (p.flags & (vm_mod.prop_hidden | vm_mod.prop_private) != 0) continue;
            if (vm.heap.isSym(p.key)) continue;
            assert(p.flags & vm_mod.prop_accessor == 0);
            k = p.key;
            raw = vm_mod.dataValue(vm, p);
        } else {
            k = try vm_mod.toKey(vm, vm.elements(level.keys)[i]);
            const proxied = vm.obj(level.v).class == .proxy;
            const source = if (proxied) Value.object(vm.obj(level.v).a) else level.v;
            raw = try vm_mod.getProp(vm, source, k);
        }
        const e = try prepare(vm, raw, sink) orelse return .retry;
        if (!serializable(vm, e)) {
            if (is_array) sink.ascii("null");
            continue;
        }
        assert(e != .undefined);
        if (!is_array) {
            if (level.any) sink.unit(',');
            level.any = true;
            if (options.gap != 0) newline(options, gap_str, depth, sink);
            writeKey(vm, sink, k);
            if (options.gap != 0) sink.unit(' ');
        }
        if (!try scalarOut(vm, e, sink)) return .{ .child = e };
        if (sink.failed) return .full;
    }
    return .done;
}

fn close(vm: *Vm, level: *Level, options: Options, gap_str: u32, depth: u32, sink: *Sink) void {
    const is_array = vm.obj(level.v).class == .array;
    assert(level.i >= memberCount(vm, level));
    if (!level.any and level.i != 0) assert(!is_array);
    if (level.any and options.gap != 0) newline(options, gap_str, depth, sink);
    sink.unit(if (is_array) ']' else '}');
}
