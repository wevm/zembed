//! The tokens of an awk program, as gawk 5.3 reads them: POSIX awk's lexical conventions
//! (POSIX.1-2024, awk, "Lexical Conventions") with gawk's hexadecimal constants.
//!
//! A `/` starts a regular expression unless the token before it ends an operand, so the
//! lexer tracks the previous token. Strings decode their escapes here. Newlines are tokens,
//! since they end statements, and a backslash before a newline joins the lines.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Tag = enum(u8) {
    eof,
    newline,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    semicolon,
    comma,
    number,
    string,
    ere,
    name,
    funcname,
    builtin,
    kw_begin,
    kw_end,
    kw_function,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_do,
    kw_break,
    kw_continue,
    kw_next,
    kw_nextfile,
    kw_exit,
    kw_return,
    kw_delete,
    kw_in,
    kw_getline,
    kw_print,
    kw_printf,
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    not,
    gt,
    lt,
    ge,
    le,
    eq,
    ne,
    match,
    nomatch,
    and_,
    or_,
    question,
    colon,
    assign,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
    mod_assign,
    pow_assign,
    incr,
    decr,
    dollar,
    pipe,
    append,
};

pub const Token = struct { tag: Tag, text: Bytes = "", num: f64 = 0, line: u32 = 1 };

pub const Error = error{ OutOfMemory, Syntax };

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "BEGIN", .kw_begin },       .{ "END", .kw_end },           .{ "function", .kw_function },
    .{ "func", .kw_function },     .{ "if", .kw_if },             .{ "else", .kw_else },
    .{ "while", .kw_while },       .{ "for", .kw_for },           .{ "do", .kw_do },
    .{ "break", .kw_break },       .{ "continue", .kw_continue }, .{ "next", .kw_next },
    .{ "nextfile", .kw_nextfile }, .{ "exit", .kw_exit },         .{ "return", .kw_return },
    .{ "delete", .kw_delete },     .{ "in", .kw_in },             .{ "getline", .kw_getline },
    .{ "print", .kw_print },       .{ "printf", .kw_printf },
});

/// The builtin functions gawk provides, by name.
pub const builtins = [_]Bytes{
    "length",  "substr",   "index",   "split",   "sub",      "gsub",   "match",
    "sprintf", "sin",      "cos",     "atan2",   "exp",      "log",    "sqrt",
    "int",     "rand",     "srand",   "tolower", "toupper",  "system", "close",
    "fflush",  "strftime", "systime", "gensub",  "mktime",   "and",    "or",
    "xor",     "lshift",   "rshift",  "compl",   "strtonum", "asort",  "asorti",
    "typeof",  "isarray",
};

/// Returns the index of a builtin function's name.
pub fn builtinIndex(name: Bytes) ?u32 {
    assert(name.len > 0);
    for (builtins, 0..) |b, i| if (std.mem.eql(u8, b, name)) return @intCast(i);
    assert(builtins.len < 64);
    return null;
}

/// Reads a program into tokens. Each string, name and expression borrows from or is
/// allocated in `a`.
pub fn tokenize(a: Allocator, src: Bytes) Error![]Token {
    var lx: Lexer = .{ .a = a, .src = src };
    var out: std.ArrayList(Token) = .empty;
    while (true) {
        const prev: ?Tag = if (out.items.len > 0) out.items[out.items.len - 1].tag else null;
        const t = try lx.next(prev);
        try out.append(a, t);
        assert(out.items.len > 0);
        if (t.tag == .eof) break;
    }
    assert(out.items.len > 0);
    assert(out.items[out.items.len - 1].tag == .eof);
    return out.items;
}

const Lexer = struct {
    a: Allocator,
    src: Bytes,
    i: u32 = 0,
    line: u32 = 1,
    /// The position where the last error happened, for the message.
    err_line: u32 = 0,

    fn peekAt(lx: *const Lexer, k: u32) u8 {
        assert(lx.i <= lx.src.len);
        assert(lx.line >= 1);
        return if (lx.i + k < lx.src.len) lx.src[lx.i + k] else 0;
    }

    fn skipBlank(lx: *Lexer) void {
        assert(lx.i <= lx.src.len);
        while (lx.i < lx.src.len) {
            const c = lx.src[lx.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                lx.i += 1;
            } else if (c == '\\' and lx.peekAt(1) == '\n') {
                lx.i += 2;
                lx.line += 1;
            } else if (c == '\\' and lx.peekAt(1) == '\r' and lx.peekAt(2) == '\n') {
                lx.i += 3;
                lx.line += 1;
            } else if (c == '#') {
                while (lx.i < lx.src.len and lx.src[lx.i] != '\n') lx.i += 1;
            } else break;
        }
        assert(lx.i <= lx.src.len);
    }

    fn next(lx: *Lexer, prev: ?Tag) Error!Token {
        assert(lx.i <= lx.src.len);
        lx.skipBlank();
        if (lx.i >= lx.src.len) return .{ .tag = .eof, .line = lx.line };
        const c = lx.src[lx.i];
        const line = lx.line;
        if (c == '\n') {
            lx.i += 1;
            lx.line += 1;
            return .{ .tag = .newline, .line = line };
        }
        if (c == '"') return .{ .tag = .string, .text = try lx.string(), .line = line };
        if (c == '/' and !endsOperand(prev)) {
            return .{ .tag = .ere, .text = try lx.ere(), .line = line };
        }
        if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(lx.peekAt(1)))) {
            return lx.number();
        }
        if (std.ascii.isAlphabetic(c) or c == '_') return lx.word();
        const t = lx.operator() orelse return error.Syntax;
        assert(lx.i <= lx.src.len);
        return .{ .tag = t, .line = line };
    }

    fn word(lx: *Lexer) Token {
        assert(lx.i <= lx.src.len);
        const start = lx.i;
        while (lx.i < lx.src.len and (std.ascii.isAlphanumeric(lx.src[lx.i]) or
            lx.src[lx.i] == '_')) lx.i += 1;
        const text = lx.src[start..lx.i];
        assert(text.len > 0);
        if (keywords.get(text)) |k| return .{ .tag = k, .text = text, .line = lx.line };
        if (builtinIndex(text) != null) return .{ .tag = .builtin, .text = text, .line = lx.line };
        const call = lx.i < lx.src.len and lx.src[lx.i] == '(';
        return .{ .tag = if (call) .funcname else .name, .text = text, .line = lx.line };
    }

    fn number(lx: *Lexer) Token {
        assert(lx.i <= lx.src.len);
        const start = lx.i;
        const hex = lx.src[lx.i] == '0' and (lx.peekAt(1) == 'x' or lx.peekAt(1) == 'X') and
            std.ascii.isHex(lx.peekAt(2));
        if (hex) {
            lx.i += 2;
            while (lx.i < lx.src.len and std.ascii.isHex(lx.src[lx.i])) lx.i += 1;
            const v = std.fmt.parseInt(u64, lx.src[start + 2 .. lx.i], 16) catch 0;
            return .{ .tag = .number, .num = @floatFromInt(v), .line = lx.line };
        }
        while (lx.i < lx.src.len and (std.ascii.isDigit(lx.src[lx.i]) or lx.src[lx.i] == '.'))
            lx.i += 1;
        const e = lx.peekAt(0);
        if (e == 'e' or e == 'E') {
            const sign = lx.peekAt(1) == '+' or lx.peekAt(1) == '-';
            const d = lx.peekAt(if (sign) 2 else 1);
            if (std.ascii.isDigit(d)) {
                lx.i += if (sign) 2 else 1;
                while (lx.i < lx.src.len and std.ascii.isDigit(lx.src[lx.i])) lx.i += 1;
            }
        }
        const text = lx.src[start..lx.i];
        assert(text.len <= lx.src.len);
        assert(text.len > 0);
        return .{ .tag = .number, .num = prefixNumber(text), .text = text, .line = lx.line };
    }

    fn string(lx: *Lexer) Error!Bytes {
        assert(lx.i <= lx.src.len);
        assert(lx.src[lx.i] == '"');
        lx.i += 1;
        var out: std.ArrayList(u8) = .empty;
        while (lx.i < lx.src.len and lx.src[lx.i] != '"') {
            const c = lx.src[lx.i];
            if (c == '\n') return error.Syntax;
            if (c != '\\') {
                try out.append(lx.a, c);
                assert(out.items.len > 0);
                lx.i += 1;
                continue;
            }
            lx.i += 1;
            if (lx.i >= lx.src.len) return error.Syntax;
            if (lx.src[lx.i] == '\n') {
                lx.i += 1;
                lx.line += 1;
                continue;
            }
            lx.i += try escape(lx.a, &out, lx.src[lx.i..]);
        }
        if (lx.i >= lx.src.len) return error.Syntax;
        lx.i += 1;
        return out.items;
    }

    /// Reads a regular expression literal. Escapes stay for the regex compiler, except
    /// `\/`, which only hides the slash from the lexer.
    fn ere(lx: *Lexer) Error!Bytes {
        assert(lx.i <= lx.src.len);
        assert(lx.src[lx.i] == '/');
        lx.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var bracket = false;
        while (lx.i < lx.src.len) {
            const c = lx.src[lx.i];
            if (c == '\n') return error.Syntax;
            if (c == '/' and !bracket) break;
            if (c == '[' and !bracket) {
                bracket = true;
                try out.append(lx.a, c);
                assert(out.items.len > 0);
                lx.i += 1;
                if (lx.peekAt(0) == '^') try lx.take(&out);
                if (lx.peekAt(0) == ']') try lx.take(&out);
                continue;
            }
            if (c == ']' and bracket) bracket = false;
            if (c == '\\' and lx.peekAt(1) == '/') {
                try out.append(lx.a, '/');
                lx.i += 2;
                continue;
            }
            if (c == '\\' and lx.i + 1 < lx.src.len) try lx.take(&out);
            try lx.take(&out);
        }
        if (lx.i >= lx.src.len) return error.Syntax;
        lx.i += 1;
        return out.items;
    }

    fn take(lx: *Lexer, out: *std.ArrayList(u8)) Error!void {
        assert(lx.i <= lx.src.len);
        assert(lx.i < lx.src.len);
        try out.append(lx.a, lx.src[lx.i]);
        lx.i += 1;
    }

    fn operator(lx: *Lexer) ?Tag {
        assert(lx.i <= lx.src.len);
        assert(lx.line >= 1);
        const c = lx.src[lx.i];
        const d = lx.peekAt(1);
        const two: ?Tag = switch (c) {
            '+' => if (d == '+') .incr else if (d == '=') .add_assign else null,
            '-' => if (d == '-') .decr else if (d == '=') .sub_assign else null,
            '*' => if (d == '*') .pow else if (d == '=') .mul_assign else null,
            '/' => if (d == '=') .div_assign else null,
            '%' => if (d == '=') .mod_assign else null,
            '^' => if (d == '=') .pow_assign else null,
            '=' => if (d == '=') .eq else null,
            '!' => if (d == '=') .ne else if (d == '~') .nomatch else null,
            '<' => if (d == '=') .le else null,
            '>' => if (d == '=') .ge else if (d == '>') .append else null,
            '&' => if (d == '&') .and_ else null,
            '|' => if (d == '|') .or_ else null,
            else => null,
        };
        if (two) |t| {
            lx.i += 2;
            // `**=` is gawk's spelling of `^=`.
            if (t == .pow and lx.peekAt(0) == '=') {
                lx.i += 1;
                return .pow_assign;
            }
            return t;
        }
        lx.i += 1;
        return single(c);
    }
};

fn single(c: u8) ?Tag {
    return switch (c) {
        '{' => .lbrace,
        '}' => .rbrace,
        '(' => .lparen,
        ')' => .rparen,
        '[' => .lbracket,
        ']' => .rbracket,
        ';' => .semicolon,
        ',' => .comma,
        '+' => .add,
        '-' => .sub,
        '*' => .mul,
        '/' => .div,
        '%' => .mod,
        '^' => .pow,
        '!' => .not,
        '>' => .gt,
        '<' => .lt,
        '~' => .match,
        '?' => .question,
        ':' => .colon,
        '=' => .assign,
        '$' => .dollar,
        '|' => .pipe,
        else => null,
    };
}

/// Whether a token ends an operand, so a `/` after it divides.
fn endsOperand(prev: ?Tag) bool {
    const t = prev orelse return false;
    return switch (t) {
        .number, .string, .ere, .name, .rparen, .rbracket, .incr, .decr, .builtin => true,
        else => false,
    };
}

/// Appends the character an escape after a backslash names, and returns how many bytes of
/// `rest` it used. An unknown escape keeps its backslash, as gawk does with a warning.
pub fn escape(a: Allocator, out: *std.ArrayList(u8), rest: Bytes) Allocator.Error!u32 {
    assert(rest.len <= max_len);
    assert(rest.len > 0);
    const c = rest[0];
    const simple: ?u8 = switch (c) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'f' => 0x0c,
        'v' => 0x0b,
        'a' => 0x07,
        'b' => 0x08,
        '\\' => '\\',
        '"' => '"',
        '/' => '/',
        else => null,
    };
    if (simple) |s| {
        try out.append(a, s);
        assert(out.items.len > 0);
        return 1;
    }
    if (c >= '0' and c <= '7') {
        var v: u32 = 0;
        var k: u32 = 0;
        while (k < 3 and k < rest.len and rest[k] >= '0' and rest[k] <= '7') : (k += 1)
            v = v * 8 + (rest[k] - '0');
        try out.append(a, @truncate(v));
        return k;
    }
    try out.appendSlice(a, &.{ '\\', c });
    return 1;
}

/// Converts the longest numeric prefix of a string, as strtod does, after leading blanks.
pub fn prefixNumber(s: Bytes) f64 {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) i += 1;
    assert(i <= s.len);
    const start = i;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var digits = false;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits = true;
    }
    if (!digits) return 0;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    assert(i > start);
    return std.fmt.parseFloat(f64, s[start..i]) catch 0;
}

/// The bytes that `wholeNumber` accepts first.
const number_start = blk: {
    var table: [256]bool = @splat(false);
    for ("0123456789+-. \t\n") |c| table[c] = true;
    break :blk table;
};

/// The number a whole string reads as, apart from surrounding blanks, or null when it does
/// not look numeric, in one pass. It accepts what `looksNumeric` accepts and returns what
/// `prefixNumber` returns. A mantissa of 15 digits or fewer with at most 22 decimals and no
/// exponent divides by an exact power of ten, which rounds once, as the full parse does
/// (W. Clinger, "How to Read Floating Point Numbers Accurately", 1990).
pub fn wholeNumber(s: Bytes) ?f64 {
    assert(s.len <= max_len);
    // A number opens with a blank, a sign, a digit or a point, and most text fields do not.
    if (s.len > 0 and !number_start[s[0]]) return null;
    const t = std.mem.trim(u8, s, " \t\n");
    assert(t.len <= s.len);
    if (t.len == 0) return null;
    var i: u32 = 0;
    const negative = t[0] == '-';
    if (t[0] == '+' or t[0] == '-') i = 1;
    var mantissa: u64 = 0;
    var count: u32 = 0;
    var places: u32 = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
        if (mantissa != 0 or t[i] != '0') count += 1;
        mantissa = mantissa *% 10 +% (t[i] - '0');
    }
    var digits = i > @intFromBool(t[0] == '+' or t[0] == '-');
    if (i < t.len and t[i] == '.') {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
            digits = true;
            if (mantissa != 0 or t[i] != '0') count += 1;
            mantissa = mantissa *% 10 +% (t[i] - '0');
            places += 1;
        }
    }
    if (!digits) return null;
    var exponent = false;
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        i += 1;
        if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
        if (i >= t.len or !std.ascii.isDigit(t[i])) return null;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        exponent = true;
    }
    if (i != t.len) return null;
    if (exponent or count > 15 or places > 22) return std.fmt.parseFloat(f64, t) catch 0;
    const powers = comptime blk: {
        var p: [23]f64 = undefined;
        // Each product up to 10^22 is exact in a double.
        var power: f64 = 1;
        for (&p) |*x| {
            x.* = power;
            power *= 10;
        }
        break :blk p;
    };
    const magnitude = @as(f64, @floatFromInt(mantissa)) / powers[places];
    return if (negative) -magnitude else magnitude;
}

/// Whether a whole string, apart from surrounding blanks, reads as a number, so input
/// that holds it compares as a number.
pub fn looksNumeric(s: Bytes) bool {
    assert(s.len <= max_len);
    const t = std.mem.trim(u8, s, " \t\n");
    assert(t.len <= s.len);
    if (t.len == 0) return false;
    var i: u32 = 0;
    if (t[0] == '+' or t[0] == '-') i = 1;
    var digits = false;
    while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits = true;
    if (i < t.len and t[i] == '.') {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits = true;
    }
    if (!digits) return false;
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        i += 1;
        if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
        if (i >= t.len or !std.ascii.isDigit(t[i])) return false;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    }
    return i == t.len;
}
