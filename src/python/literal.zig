//! String and bytes literals: prefixes, escape sequences and the bounds of f-string
//! replacement fields. Decoded text is WTF-8, so a lone surrogate such as `'\ud800'` keeps its
//! code point.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const nat_ucd = @import("nat_ucd.zig");

pub const Literal = struct {
    raw: bool,
    bytes: bool,
    fmt: bool,
    /// A `t` prefix: a template string, whose fields parse as an f-string's.
    template: bool = false,
    /// The text between the quotes.
    body: []const u8,
};

pub const Error = error{ OutOfMemory, BadEscape, NonAscii, BadName, BadCodePoint };

pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.BadEscape => "(unicode error) 'unicodeescape' codec can't decode bytes: truncated escape",
        error.NonAscii => "bytes can only contain ASCII literal characters",
        error.BadName => "(unicode error) 'unicodeescape' codec can't decode bytes: unknown Unicode character name",
        error.BadCodePoint => "(unicode error) 'unicodeescape' codec can't decode bytes: illegal Unicode character",
    };
}

/// The offset in `body` of the first `\U` escape past U+10FFFF, which `BadCodePoint` reports
/// with its position as CPython's codec does.
pub fn badCodePointAt(body: []const u8) ?u32 {
    assert(body.len <= std.math.maxInt(u32));
    var i: u32 = 0;
    while (i + 1 < body.len) : (i += 1) {
        if (body[i] != '\\') continue;
        if (body[i + 1] == 'U' and (hexValue(body, i + 2, 8) catch 0) > 0x10FFFF) return i;
        i += 1;
    }
    assert(i <= body.len);
    return null;
}

/// Splits a string token into its prefix flags and body.
pub fn split(token: []const u8) Literal {
    var i: u32 = 0;
    var lit: Literal = .{ .raw = false, .bytes = false, .fmt = false, .body = "" };
    while (token[i] != '"' and token[i] != '\'') : (i += 1) {
        switch (std.ascii.toLower(token[i])) {
            'r' => lit.raw = true,
            'b' => lit.bytes = true,
            'f' => lit.fmt = true,
            't' => {
                lit.fmt = true;
                lit.template = true;
            },
            else => {},
        }
    }
    const q = token[i];
    const triple = token.len - i >= 6 and token[i + 1] == q and token[i + 2] == q;
    const n: u32 = if (triple) 3 else 1;
    assert(token.len >= i + 2 * n);
    lit.body = token[i + n .. token.len - n];
    return lit;
}

/// Encodes a code point, a surrogate included, as WTF-8.
pub fn encode(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n: u3 = if (cp < 0x80) 1 else if (cp < 0x800) 2 else if (cp < 0x10000) 3 else 4;
    switch (n) {
        1 => buf[0] = @intCast(cp),
        2 => {
            buf[0] = @intCast(0xC0 | (cp >> 6));
            buf[1] = @intCast(0x80 | (cp & 0x3F));
        },
        3 => {
            buf[0] = @intCast(0xE0 | (cp >> 12));
            buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            buf[2] = @intCast(0x80 | (cp & 0x3F));
        },
        else => {
            buf[0] = @intCast(0xF0 | (cp >> 18));
            buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
            buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            buf[3] = @intCast(0x80 | (cp & 0x3F));
        },
    }
    try out.appendSlice(gpa, buf[0..n]);
}

/// Appends the decoded body of `lit` to `out`.
pub fn decode(gpa: Allocator, lit: Literal, out: *std.ArrayList(u8)) Error!void {
    const s = lit.body;
    var i: u32 = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\r') {
            try out.append(gpa, '\n');
            i += if (i + 1 < s.len and s[i + 1] == '\n') 2 else 1;
            continue;
        }
        if (lit.bytes and c >= 0x80) return error.NonAscii;
        if (c != '\\' or lit.raw) {
            try out.append(gpa, c);
            i += 1;
            continue;
        }
        i = try escape(gpa, lit, s, i + 1, out);
    }
}

fn hexValue(s: []const u8, start: u32, count: u32) Error!u32 {
    if (start + count > s.len) return error.BadEscape;
    var v: u32 = 0;
    for (s[start .. start + count]) |d| {
        v = v * 16 + (std.fmt.charToDigit(d, 16) catch return error.BadEscape);
    }
    return v;
}

// Decode the escape whose letter is at `i` and return the index after it.
fn escape(gpa: Allocator, lit: Literal, s: []const u8, i: u32, out: *std.ArrayList(u8)) Error!u32 {
    if (i >= s.len) {
        try out.append(gpa, '\\');
        return i;
    }
    const c = s[i];
    const simple: ?u8 = switch (c) {
        '\\' => '\\',
        '\'' => '\'',
        '"' => '"',
        'a' => 7,
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 11,
        else => null,
    };
    if (simple) |b| {
        try out.append(gpa, b);
        return i + 1;
    }
    if (c == '\n') return i + 1;
    if (c == '\r') return if (i + 1 < s.len and s[i + 1] == '\n') i + 2 else i + 1;
    if (c >= '0' and c <= '7') {
        var v: u32 = 0;
        var j = i;
        while (j < s.len and j < i + 3 and s[j] >= '0' and s[j] <= '7') : (j += 1) v = v * 8 + (s[j] - '0');
        try put(gpa, lit, out, v);
        return j;
    }
    if (c == 'x') {
        try put(gpa, lit, out, try hexValue(s, i + 1, 2));
        return i + 3;
    }
    if (!lit.bytes and (c == 'u' or c == 'U')) {
        const count: u32 = if (c == 'u') 4 else 8;
        const v = try hexValue(s, i + 1, count);
        if (v > 0x10FFFF) return error.BadCodePoint;
        try encode(gpa, out, @intCast(v));
        return i + 1 + count;
    }
    if (!lit.bytes and c == 'N') return named(gpa, s, i + 1, out);
    try out.append(gpa, '\\');
    return i;
}

fn put(gpa: Allocator, lit: Literal, out: *std.ArrayList(u8), v: u32) Error!void {
    if (lit.bytes) {
        try out.append(gpa, @truncate(v));
    } else {
        try encode(gpa, out, @intCast(v));
    }
}

fn named(gpa: Allocator, s: []const u8, i: u32, out: *std.ArrayList(u8)) Error!u32 {
    if (i >= s.len or s[i] != '{') return error.BadEscape;
    const close = std.mem.indexOfScalarPos(u8, s, i, '}') orelse return error.BadEscape;
    const found = nat_ucd.lookupKey(gpa, s[i + 1 .. close], false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt => return error.BadName,
    };
    const f = found orelse return error.BadName;
    assert(f.len == 1);
    try encode(gpa, out, f.cps[0]);
    return @intCast(close + 1);
}

pub const FieldEnd = struct { expr: u32, close: u32 };

/// The end of a replacement field's expression (at `!`, `:` or `}`) and its closing brace.
pub fn fieldEnd(body: []const u8, start: u32) ?FieldEnd {
    var i = start;
    var depth: u32 = 0;
    var expr_end: ?u32 = null;
    var spec_depth: u32 = 0;
    while (i < body.len) {
        const c = body[i];
        if (expr_end == null and c == '#') {
            // A comment in the expression runs to the end of the line (PEP 701).
            i = @intCast(std.mem.indexOfScalarPos(u8, body, i, '\n') orelse return null);
            continue;
        }
        if (expr_end == null and (c == '"' or c == '\'')) {
            i = skipString(body, i) orelse return null;
            continue;
        }
        if (expr_end == null) {
            switch (c) {
                '(', '[', '{' => depth += 1,
                ')', ']' => depth -|= 1,
                '}' => {
                    if (depth == 0) return .{ .expr = i, .close = i };
                    depth -= 1;
                },
                '!' => if (depth == 0 and i + 1 < body.len and body[i + 1] != '=') {
                    expr_end = i;
                },
                ':' => if (depth == 0) {
                    expr_end = i;
                },
                else => {},
            }
        } else if (spec_depth > 0 and (c == '"' or c == '\'')) {
            // A string in a nested field's expression may hold a brace, as `{3:{"}"}>10}` does.
            i = skipString(body, i) orelse return null;
            continue;
        } else if (c == '{' and spec_depth == 0 and i + 1 < body.len and body[i + 1] == '{') {
            // A doubled brace in a spec is a literal brace, and a single `}` still ends the
            // field, as CPython's tokenizer reads a format spec.
            i += 2;
            continue;
        } else if (c == '{') {
            spec_depth += 1;
        } else if (c == '}') {
            if (spec_depth == 0) return .{ .expr = expr_end.?, .close = i };
            spec_depth -= 1;
        }
        i += 1;
    }
    return null;
}

/// The index past the string literal that opens at `start`, or null when it does not close.
pub fn skipString(body: []const u8, start: u32) ?u32 {
    const q = body[start];
    const triple = start + 2 < body.len and body[start + 1] == q and body[start + 2] == q;
    var i = start + @as(u32, if (triple) 3 else 1);
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\') {
            i += 1;
            continue;
        }
        if (body[i] != q) continue;
        if (!triple) return i + 1;
        if (i + 2 < body.len and body[i + 1] == q and body[i + 2] == q) return i + 3;
    }
    return null;
}
