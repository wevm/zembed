//! Default JSON conversions against CPython 3.13.5 Lib/json/{decoder,encoder}.py.
//! The cell bounds integers to i64 and nesting to 128 containers. The value arena owns
//! the result. Escaped lone surrogates use WTF-8 inside a string.

const std = @import("std");
const types = @import("../value.zig");
const Value = types.Value;
const Entry = types.Entry;
const Error = types.Error;
const Bytes = std.ArrayList(u8);
const max_depth = 128;

pub fn call(ctx: anytype, name: []const u8, args: []const Value) Error!Value {
    try ctx.charge(1);
    if (std.mem.eql(u8, name, "loads")) {
        if (args.len != 1 or args[0] != .str) return error.TypeError;
        return loads(ctx, args[0].str);
    }
    if (std.mem.eql(u8, name, "dumps")) {
        if (args.len != 1) return error.TypeError;
        return dumps(ctx, args[0]);
    }
    return error.AttributeError;
}

const Frame = struct {
    object: bool,
    key: []const u8 = "",
    entries: std.ArrayList(Entry) = .empty,
    items: std.ArrayList(Value) = .empty,

    fn add(self: *Frame, ctx: anytype, value: Value) Error!void {
        if (!self.object) return self.items.append(ctx.alloc, value);
        // The last value wins without changing the first key's position.
        for (self.entries.items) |*entry| {
            try ctx.charge(1);
            if (entry.key.len != self.key.len) continue;
            try ctx.charge(self.key.len);
            if (std.mem.eql(u8, entry.key, self.key)) {
                entry.value = value;
                return;
            }
        }
        try self.entries.append(ctx.alloc, .{ .key = self.key, .value = value });
    }

    fn finish(self: Frame) Value {
        if (self.object) return .{ .dict = self.entries.items };
        return .{ .list = self.items.items };
    }
};

fn loads(ctx: anytype, input: []const u8) Error!Value {
    // Prepay the cursor's linear scans, including whitespace, escapes and number conversion.
    try ctx.charge(input.len);
    if (!std.unicode.wtf8ValidateSlice(input)) return error.ValueError;
    var cursor: Cursor = .{ .rest = input };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(ctx.alloc);
    cursor.space();
    while (true) {
        try ctx.charge(1);
        var value: Value = undefined;
        if (cursor.peek() == '[' or cursor.peek() == '{') {
            if (stack.items.len >= max_depth) return error.LimitExceeded;
            const object = cursor.peek() == '{';
            cursor.rest = cursor.rest[1..];
            cursor.space();
            const frame: Frame = .{ .object = object };
            if (!cursor.take(if (object) "}" else "]")) {
                try stack.append(ctx.alloc, frame);
                if (object) stack.items[stack.items.len - 1].key = try cursor.key(ctx.alloc);
                continue;
            }
            value = frame.finish();
        } else {
            value = try cursor.scalar(ctx.alloc);
        }
        while (true) {
            try ctx.charge(1);
            cursor.space();
            if (stack.items.len == 0) {
                if (cursor.rest.len != 0) return error.ValueError;
                return value;
            }
            const frame = &stack.items[stack.items.len - 1];
            try frame.add(ctx, value);
            if (cursor.take(if (frame.object) "}" else "]")) {
                value = stack.pop().?.finish();
                continue;
            }
            if (!cursor.take(",")) return error.ValueError;
            cursor.space();
            if (frame.object) frame.key = try cursor.key(ctx.alloc);
            break;
        }
    }
}

/// The bridge shares the guest lexer but requires UTF-8 rather than WTF-8.
pub const Cursor = struct {
    rest: []const u8,
    compact_strings: bool = false,

    pub fn space(self: *Cursor) void {
        while (self.rest.len != 0) switch (self.rest[0]) {
            ' ', '\r', '\n', '\t' => self.rest = self.rest[1..],
            else => break,
        };
    }

    fn peek(self: Cursor) u8 {
        return if (self.rest.len == 0) 0 else self.rest[0];
    }

    pub fn take(self: *Cursor, token: []const u8) bool {
        if (token.len == 1) {
            if (self.peek() != token[0]) return false;
        } else if (!std.mem.startsWith(u8, self.rest, token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    fn key(self: *Cursor, alloc: std.mem.Allocator) Error![]const u8 {
        const text = try self.string(alloc);
        self.space();
        if (!self.take(":")) return error.ValueError;
        self.space();
        return text;
    }

    fn scalar(self: *Cursor, alloc: std.mem.Allocator) Error!Value {
        switch (self.peek()) {
            '"' => return .{ .str = try self.string(alloc) },
            'n' => if (self.take("null")) return .none,
            't' => if (self.take("true")) return .{ .boolean = true },
            'f' => if (self.take("false")) return .{ .boolean = false },
            'N' => if (self.take("NaN")) return .{ .float = std.math.nan(f64) },
            'I' => if (self.take("Infinity")) return .{ .float = std.math.inf(f64) },
            '-' => if (self.take("-Infinity")) return .{ .float = -std.math.inf(f64) },
            '0'...'9' => {},
            else => return error.ValueError,
        }
        const start = self.rest;
        const negative = self.take("-");
        if (!std.ascii.isDigit(self.peek())) return error.ValueError;
        // Accumulate short integers during the grammar scan. Longer mantissas
        // may still have an exponent, so defer overflow until the token ends.
        var magnitude: i64 = 0;
        if (!self.take("0")) {
            while (std.ascii.isDigit(self.peek())) {
                magnitude = magnitude *% 10 +% (self.rest[0] - '0');
                self.rest = self.rest[1..];
            }
        }
        const fraction = self.take(".");
        if (fraction) try self.digits();
        const exponent = self.take("e") or self.take("E");
        if (exponent) {
            _ = self.take("-") or self.take("+");
            try self.digits();
        }
        const text = start[0 .. start.len - self.rest.len];
        if (fraction or exponent) {
            return .{ .float = std.fmt.parseFloat(f64, text) catch return error.ValueError };
        }
        if (text.len <= 18) return .{ .int = if (negative) -magnitude else magnitude };
        return .{ .int = std.fmt.parseInt(i64, text, 10) catch return error.OverflowError };
    }

    fn digits(self: *Cursor) Error!void {
        if (!std.ascii.isDigit(self.peek())) return error.ValueError;
        while (std.ascii.isDigit(self.peek())) self.rest = self.rest[1..];
    }

    fn unit(self: *Cursor) Error!u21 {
        if (self.rest.len < 4) return error.ValueError;
        var result: u21 = 0;
        for (self.rest[0..4]) |c| {
            const digit = std.fmt.charToDigit(c, 16) catch return error.ValueError;
            result = result * 16 + digit;
        }
        self.rest = self.rest[4..];
        return result;
    }

    fn unicode(self: *Cursor) Error!u21 {
        const high = try self.unit();
        if (high < 0xd800 or high > 0xdbff) return high;
        var look = self.*;
        if (!look.take("\\u")) return high;
        const low = try look.unit();
        if (low < 0xdc00 or low > 0xdfff) return high;
        self.* = look;
        return 0x10000 + ((high - 0xd800) << 10) + (low - 0xdc00);
    }

    pub fn string(self: *Cursor, alloc: std.mem.Allocator) Error![]const u8 {
        if (!self.take("\"")) return error.ValueError;
        var out: Bytes = .empty;
        while (self.rest.len != 0) {
            const start = self.rest;
            for (start, 0..) |byte, i| {
                if (byte < 32) return error.ValueError;
                if (byte != '"' and byte != '\\') continue;
                self.rest = start[i + 1 ..];
                // Unescaped strings borrow the validated job input until the next reset.
                if (byte == '"' and out.items.len == 0) return start[0..i];
                try out.appendSlice(alloc, start[0..i]);
                if (byte == '"') {
                    if (self.compact_strings) return out.toOwnedSlice(alloc);
                    return out.items;
                }
                break;
            } else return error.ValueError;
            if (self.take("u")) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.wtf8Encode(try self.unicode(), &buf) catch unreachable;
                try out.appendSlice(alloc, buf[0..len]);
                continue;
            }
            const escaped: u8 = switch (self.peek()) {
                '"', '/', '\\' => self.peek(),
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.ValueError,
            };
            self.rest = self.rest[1..];
            try out.append(alloc, escaped);
        }
        return error.ValueError;
    }
};

const Level = struct { container: Value, index: u32 = 0 };

fn dumps(ctx: anytype, root: Value) Error!Value {
    var stack: std.ArrayList(Level) = .empty;
    defer stack.deinit(ctx.alloc);
    var out: Bytes = .empty;
    var value = root;
    while (true) {
        try ctx.charge(1);
        var buf: [64]u8 = undefined;
        switch (value) {
            .none => try emit(ctx, &out, "null"),
            .boolean => |b| try emit(ctx, &out, if (b) "true" else "false"),
            .int => |i| try emit(ctx, &out, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable),
            .float => |f| try emit(ctx, &out, floatText(&buf, f)),
            .str => |s| try quote(ctx, &out, s),
            .dict, .list => {
                if (stack.items.len >= max_depth) return error.LimitExceeded;
                try stack.append(ctx.alloc, .{ .container = value });
                try emit(ctx, &out, if (value == .list) "[" else "{");
            },
            else => return error.TypeError,
        }
        while (stack.items.len != 0) {
            try ctx.charge(1);
            std.debug.assert(stack.items.len <= max_depth);
            const level = &stack.items[stack.items.len - 1];
            const parent = level.container;
            const list = parent == .list;
            const len = if (list) parent.list.len else parent.dict.len;
            const i = level.index;
            std.debug.assert(i <= len);
            if (i == len) {
                try emit(ctx, &out, if (list) "]" else "}");
                _ = stack.pop();
                continue;
            }
            if (i != 0) try emit(ctx, &out, ", ");
            if (!list) {
                try quote(ctx, &out, parent.dict[i].key);
                try emit(ctx, &out, ": ");
            }
            value = if (list) parent.list[i] else parent.dict[i].value;
            level.index = std.math.add(u32, i, 1) catch return error.LimitExceeded;
            break;
        } else return .{ .str = out.items };
    }
}

fn emit(ctx: anytype, out: *Bytes, text: []const u8) Error!void {
    try ctx.charge(text.len);
    if (out.unusedCapacitySlice().len < text.len) try out.ensureUnusedCapacity(ctx.alloc, text.len);
    out.appendSliceAssumeCapacity(text);
}

fn quote(ctx: anytype, out: *Bytes, text: []const u8) Error!void {
    try ctx.charge(text.len);
    var rest = text;
    while (true) {
        var plain: u32 = 0;
        for (rest) |byte| {
            if (byte < 32 or byte > 126 or byte == '"' or byte == '\\') break;
            plain += 1;
        }
        // One reservation covers the quotes and payload of an ordinary ASCII string.
        if (plain == text.len) {
            try ctx.charge(text.len + 2);
            const dest = try out.addManyAsSlice(ctx.alloc, text.len + 2);
            dest[0] = '"';
            @memcpy(dest[1..][0..text.len], text);
            dest[dest.len - 1] = '"';
            return;
        }
        if (rest.len == text.len) try emit(ctx, out, "\"");
        if (plain != 0) {
            try emit(ctx, out, rest[0..plain]);
            rest = rest[plain..];
        }
        if (rest.len == 0) break;
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch return error.ValueError;
        if (n > rest.len) return error.ValueError;
        const cp = std.unicode.wtf8Decode(rest[0..n]) catch return error.ValueError;
        switch (cp) {
            '"' => try emit(ctx, out, "\\\""),
            '\\' => try emit(ctx, out, "\\\\"),
            8 => try emit(ctx, out, "\\b"),
            12 => try emit(ctx, out, "\\f"),
            '\n' => try emit(ctx, out, "\\n"),
            '\r' => try emit(ctx, out, "\\r"),
            '\t' => try emit(ctx, out, "\\t"),
            else => {
                if (cp < 0x10000) {
                    try escape(ctx, out, @intCast(cp));
                } else {
                    try escape(ctx, out, @intCast(0xd800 + ((cp - 0x10000) >> 10)));
                    try escape(ctx, out, @intCast(0xdc00 + (cp & 1023)));
                }
            },
        }
        rest = rest[n..];
    }
    try emit(ctx, out, "\"");
}

fn escape(ctx: anytype, out: *Bytes, cp: u16) Error!void {
    try ctx.charge(6);
    var buf: [6]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{cp}) catch unreachable;
    try out.appendSlice(ctx.alloc, text);
}

fn floatText(buf: *[64]u8, f: f64) []const u8 {
    if (std.math.isNan(f)) return "NaN";
    if (std.math.isInf(f)) return if (f < 0) "-Infinity" else "Infinity";
    if (f == 0 or (@abs(f) >= 1e-4 and @abs(f) < 1e16)) {
        const text = std.fmt.bufPrint(buf, "{d}", .{f}) catch unreachable;
        if (std.mem.indexOfScalar(u8, text, '.') != null) return text;
        @memcpy(buf[text.len..][0..2], ".0");
        return buf[0 .. text.len + 2];
    }
    const text = std.fmt.bufPrint(buf, "{e}", .{f}) catch unreachable;
    const start = std.mem.indexOfScalar(u8, text, 'e').? + 1;
    const exponent = std.fmt.parseInt(i16, text[start..], 10) catch unreachable;
    buf[start] = if (exponent < 0) '-' else '+';
    const tail = buf[start + 1 ..];
    const digits = std.fmt.bufPrint(tail, "{d:0>2}", .{@abs(exponent)}) catch unreachable;
    return buf[0 .. start + 1 + digits.len];
}
