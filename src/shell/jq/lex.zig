//! The tokens of a jq program, as jq 1.7.1's lexer (src/lexer.l) reads them. A string with
//! interpolations becomes `str_start`, the tokens of each `\(...)`, `str_mid` between
//! them and `str_end`, so the parser sees one flat token list. An explicit stack tracks
//! the parentheses of nested interpolations.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Tag = enum(u8) {
    eof,
    dot,
    dotdot,
    field,
    lbracket,
    rbracket,
    lbrace,
    rbrace,
    lparen,
    rparen,
    pipe,
    comma,
    colon,
    semicolon,
    assign,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    plus,
    minus,
    star,
    slash,
    percent,
    plus_assign,
    minus_assign,
    star_assign,
    slash_assign,
    percent_assign,
    alt,
    alt_assign,
    update,
    question,
    alt_destructure,
    number,
    string,
    str_start,
    str_mid,
    str_end,
    ident,
    variable,
    format,
};

pub const Token = struct { tag: Tag, text: Bytes = "", line: u32 = 1 };

pub const Error = error{ OutOfMemory, Syntax };

pub fn tokenize(a: Allocator, src: Bytes) Error![]Token {
    assert(src.len <= max_len);
    var lx: Lexer = .{ .a = a, .src = src };
    var out: std.ArrayList(Token) = .empty;
    assert(lx.i == 0);
    for (0..src.len + 2) |_| {
        const t = try lx.next();
        try out.append(a, t);
        assert(out.items.len > 0);
        if (t.tag == .eof) break;
    }
    if (out.items.len == 0 or out.items[out.items.len - 1].tag != .eof) return error.Syntax;
    if (lx.depths.items.len != 0) return error.Syntax;
    return out.items;
}

const Lexer = struct {
    a: Allocator,
    src: Bytes,
    i: u32 = 0,
    line: u32 = 1,
    /// The open parentheses inside each interpolation being lexed, innermost last.
    depths: std.ArrayList(u32) = .empty,

    fn peekAt(lx: *const Lexer, k: u32) u8 {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        return if (lx.i + k < lx.src.len) lx.src[lx.i + k] else 0;
    }

    fn skip(lx: *Lexer) void {
        assert(lx.i <= lx.src.len);
        while (lx.i < lx.src.len) {
            const c = lx.src[lx.i];
            if (c == '\n') {
                lx.line += 1;
                lx.i += 1;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                lx.i += 1;
            } else if (c == '#') {
                while (lx.i < lx.src.len and lx.src[lx.i] != '\n') lx.i += 1;
            } else break;
        }
        assert(lx.i <= lx.src.len);
    }

    fn next(lx: *Lexer) Error!Token {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        lx.skip();
        if (lx.i >= lx.src.len) return .{ .tag = .eof, .line = lx.line };
        const c = lx.src[lx.i];
        if (c == '"') {
            lx.i += 1;
            return lx.string(true);
        }
        const closes = lx.depths.items.len > 0 and lx.depths.items[lx.depths.items.len - 1] == 0;
        if (c == ')' and closes) {
            _ = lx.depths.pop();
            lx.i += 1;
            return lx.string(false);
        }
        if (c == '(' and lx.depths.items.len > 0) lx.depths.items[lx.depths.items.len - 1] += 1;
        if (c == ')' and lx.depths.items.len > 0) lx.depths.items[lx.depths.items.len - 1] -= 1;
        if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(
            lx.peekAt(1),
        ))) return lx.number();
        if (c == '.' and (std.ascii.isAlphabetic(lx.peekAt(1)) or lx.peekAt(1) == '_')) {
            lx.i += 1;
            return .{ .tag = .field, .text = lx.word(), .line = lx.line };
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            return .{ .tag = .ident, .text = lx.word(), .line = lx.line };
        }
        if (c == '$' or c == '@') {
            lx.i += 1;
            const w = lx.word();
            if (w.len == 0) return error.Syntax;
            assert(w.len != 0);
            return .{ .tag = if (c == '$') .variable else .format, .text = w, .line = lx.line };
        }
        const t = lx.operator() orelse return error.Syntax;
        return .{ .tag = t, .line = lx.line };
    }

    fn word(lx: *Lexer) Bytes {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        const start = lx.i;
        while (lx.i < lx.src.len) {
            const ch = lx.src[lx.i];
            if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                lx.i += 1;
            } else if (ch == ':' and lx.peekAt(1) == ':') {
                lx.i += 2;
            } else break;
        }
        return lx.src[start..lx.i];
    }

    fn number(lx: *Lexer) Token {
        assert(lx.i <= lx.src.len);
        const start = lx.i;
        while (lx.i < lx.src.len and (std.ascii.isDigit(lx.src[lx.i]) or lx.src[lx.i] == '.'))
            lx.i += 1;
        const e = lx.peekAt(0);
        if (e == 'e' or e == 'E') {
            const sign = lx.peekAt(1) == '+' or lx.peekAt(1) == '-';
            if (std.ascii.isDigit(lx.peekAt(if (sign) 2 else 1))) {
                lx.i += if (sign) 2 else 1;
                while (lx.i < lx.src.len and std.ascii.isDigit(lx.src[lx.i])) lx.i += 1;
            }
        }
        assert(lx.i > start);
        return .{ .tag = .number, .text = lx.src[start..lx.i], .line = lx.line };
    }

    /// Reads string text up to its end or the next interpolation.
    fn string(lx: *Lexer, first: bool) Error!Token {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        var out: std.ArrayList(u8) = .empty;
        while (lx.i < lx.src.len) {
            const c = lx.src[lx.i];
            lx.i += 1;
            if (c == '"') {
                const tag: Tag = if (first) .string else .str_end;
                return .{ .tag = tag, .text = out.items, .line = lx.line };
            }
            if (c == '\n') lx.line += 1;
            if (c != '\\') {
                try out.append(lx.a, c);
                assert(out.items.len > 0);
                continue;
            }
            if (lx.i >= lx.src.len) return error.Syntax;
            const e = lx.src[lx.i];
            lx.i += 1;
            switch (e) {
                '(' => {
                    try lx.depths.append(lx.a, 0);
                    const tag: Tag = if (first) .str_start else .str_mid;
                    return .{ .tag = tag, .text = out.items, .line = lx.line };
                },
                'n' => try out.append(lx.a, '\n'),
                't' => try out.append(lx.a, '\t'),
                'r' => try out.append(lx.a, '\r'),
                'b' => try out.append(lx.a, 8),
                'f' => try out.append(lx.a, 12),
                '"', '\\', '/' => try out.append(lx.a, e),
                'u' => try lx.unicode(&out),
                else => return error.Syntax,
            }
        }
        return error.Syntax;
    }

    fn hex4(lx: *Lexer) Error!u21 {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        if (lx.i + 4 > lx.src.len) return error.Syntax;
        const v = std.fmt.parseInt(u16, lx.src[lx.i .. lx.i + 4], 16) catch return error.Syntax;
        lx.i += 4;
        return v;
    }

    fn unicode(lx: *Lexer, out: *std.ArrayList(u8)) Error!void {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        var cp = try lx.hex4();
        if (cp >= 0xd800 and cp < 0xdc00 and lx.peekAt(0) == '\\' and lx.peekAt(1) == 'u') {
            lx.i += 2;
            const lo = try lx.hex4();
            cp = if (lo >= 0xdc00 and lo < 0xe000)
                0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00)
            else
                0xfffd;
        } else if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.Syntax;
        try out.appendSlice(lx.a, buf[0..n]);
    }

    fn operator(lx: *Lexer) ?Tag {
        assert(lx.i <= lx.src.len);
        assert(lx.line > 0);
        const c = lx.src[lx.i];
        const d = lx.peekAt(1);
        const e = lx.peekAt(2);
        if (c == '?' and d == '/' and e == '/') {
            lx.i += 3;
            return .alt_destructure;
        }
        if (c == '/' and d == '/' and e == '=') {
            lx.i += 3;
            return .alt_assign;
        }
        const two: ?Tag = switch (c) {
            '.' => if (d == '.') .dotdot else null,
            '=' => if (d == '=') .eq else null,
            '!' => if (d == '=') .ne else null,
            '<' => if (d == '=') .le else null,
            '>' => if (d == '=') .ge else null,
            '+' => if (d == '=') .plus_assign else null,
            '-' => if (d == '=') .minus_assign else null,
            '*' => if (d == '=') .star_assign else null,
            '/' => if (d == '=') .slash_assign else if (d == '/') .alt else null,
            '%' => if (d == '=') .percent_assign else null,
            '|' => if (d == '=') .update else null,
            else => null,
        };
        if (two) |t| {
            lx.i += 2;
            return t;
        }
        lx.i += 1;
        return switch (c) {
            '.' => .dot,
            '[' => .lbracket,
            ']' => .rbracket,
            '{' => .lbrace,
            '}' => .rbrace,
            '(' => .lparen,
            ')' => .rparen,
            '|' => .pipe,
            ',' => .comma,
            ':' => .colon,
            ';' => .semicolon,
            '=' => .assign,
            '<' => .lt,
            '>' => .gt,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '?' => .question,
            else => null,
        };
    }
};
