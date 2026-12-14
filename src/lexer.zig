//! Tokens of JavaScript source in UTF-8. The compiler pulls one token at a time and may save and
//! restore the lexer, which it does to look past a parenthesis for `=>`. A slash after a token
//! that ends an expression is division, and elsewhere the compiler asks for a regular
//! expression literal with `regexp`. Template literals scan one chunk at a time with
//! `template`. Literal values are decoded by the compiler from the token's bytes.
//!
//! Follows ECMA-262 clause 12 (lexical grammar). A non-ASCII identifier character must have the
//! Unicode property ID_Start, or after the first ID_Continue or be ZWNJ or ZWJ (12.7).
//! Script code accepts HTML-like comments (Annex B.1.1). Modules reject them.

const std = @import("std");
const unicode = @import("unicode.zig");
const assert = std.debug.assert;

pub const Kind = enum(u8) {
    eof,
    ident,
    /// An identifier written with a `\u` escape, which never acts as a keyword.
    escaped_ident,
    private_name,
    number,
    bigint,
    string,
    /// A whole template with no substitution: `` `abc` ``.
    template_full,
    /// The head of a template up to its first `${`.
    template_head,
    regexp,
    punct,
    invalid,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,
    /// A line terminator came between this token and the one before.
    newline: bool,
    /// For `.invalid`, SyntaxError text.
    message: []const u8 = "",
    /// The offset used for a token's column: `mark`
    /// minus its line's start. The mark is the token's start for
    /// an identifier, and otherwise the end of the last run of white space or comments, so
    /// tokens with no space between them share a column. On the first line the lexer counts
    /// columns from 0 and clamps them to 1, so the offset there is one less.
    loc: u32 = 0,
};

pub const Lexer = struct {
    src: []const u8,
    at: u32 = 0,
    /// Where the last run of white space ended, or an identifier began.
    mark: u32,
    /// Whether a line terminator came before `mark`.
    past_first_line: bool = false,
    module: bool = false,

    pub fn init(src: []const u8) Lexer {
        assert(src.len < std.math.maxInt(u32));
        return .{ .src = src, .mark = @min(1, @as(u32, @intCast(src.len))) };
    }

    /// The 1-based line and column of byte `at`.
    pub fn position(lex: *const Lexer, at: u32) struct { line: u32, col: u32 } {
        assert(at <= lex.src.len);
        var line: u32 = 1;
        var col: u32 = 1;
        for (lex.src[0..at]) |c| {
            if (c == '\n') {
                line += 1;
                col = 1;
            } else col += 1;
        }
        return .{ .line = line, .col = col };
    }

    pub fn next(lex: *Lexer) Token {
        const before = lex.at;
        const newline = lex.skipSpace() catch return lex.fail(lex.at, "unexpected end of comment");
        if (newline) lex.past_first_line = true;
        if (lex.at != before) lex.mark = lex.at;
        const start = lex.at;
        if (start < lex.src.len and isIdentStart(lex.src[start])) lex.mark = start;
        if (start >= lex.src.len)
            return .{ .kind = .eof, .start = start, .end = start, .newline = newline };
        const c = lex.src[start];
        var token: Token = .{ .kind = .punct, .start = start, .end = start, .newline = newline };
        if (isIdentStart(c)) {
            if (c >= 0x80 and lex.identUnit(true) == 0) {
                return lex.fail(start, "unexpected character");
            }
            token.kind = lex.ident();
        } else if (c == '#') {
            lex.at += 1;
            if (lex.at >= lex.src.len or lex.identUnit(true) == 0 and lex.src[lex.at] != '\\') {
                return lex.fail(start, "invalid private name");
            }
            _ = lex.ident();
            token.kind = .private_name;
        } else if (isDigit(c) or
            (c == '.' and start + 1 < lex.src.len and isDigit(lex.src[start + 1])))
        {
            token.kind = lex.number() catch return lex.fail(start, "invalid number literal");
        } else if (c == '"' or c == '\'') {
            lex.string(c) catch return lex.fail(start, "unexpected end of string");
            token.kind = .string;
        } else if (c == '`') {
            lex.at += 1;
            token.kind = lex.templateChunk() catch
                return lex.fail(start, "unexpected end of string");
            token.kind = if (token.kind == .template_full) .template_full else .template_head;
        } else {
            lex.at += punctLen(lex.src[start..]);
            if (lex.at == start) return lex.fail(start, "unexpected character");
        }
        token.end = lex.at;
        token.loc = if (lex.past_first_line) lex.mark else lex.mark -| 1;
        assert(token.end > token.start);
        assert(token.loc <= token.start);
        return token;
    }

    /// Scans the template chunk after a `}` that closes a substitution. Returns `.template_full`
    /// for the tail (ending in a backtick) and `.template_head` for a middle (ending in `${`).
    pub fn template(lex: *Lexer) Token {
        assert(lex.at > 0);
        assert(lex.src[lex.at - 1] == '}');
        const start = lex.at - 1;
        const kind = lex.templateChunk() catch return lex.fail(start, "unexpected end of string");
        return .{ .kind = kind, .start = start, .end = lex.at, .newline = false };
    }

    /// Scans a regular expression literal whose `/` starts at `start`.
    pub fn regexp(lex: *Lexer, start: u32) Token {
        assert(lex.src[start] == '/');
        lex.at = start + 1;
        var in_class = false;
        while (true) {
            // ECMA-262 12.9.5: no line terminator appears in a regexp, escaped or not.
            if (lex.at >= lex.src.len or lineTerminatorLen(lex.src[lex.at..]) != 0) {
                return lex.fail(start, "unexpected end of regexp");
            }
            const ch = lex.src[lex.at];
            lex.at += 1;
            if (ch == '\\') {
                if (lex.at >= lex.src.len or lineTerminatorLen(lex.src[lex.at..]) != 0) {
                    return lex.fail(start, "unexpected end of regexp");
                }
                lex.at += 1;
            } else if (ch == '[') {
                in_class = true;
            } else if (ch == ']') {
                in_class = false;
            } else if (ch == '/' and !in_class) break;
        }
        while (lex.at < lex.src.len) {
            const n = lex.identUnit(false);
            if (n == 0) break;
            lex.at += n;
        }
        assert(lex.at > start + 1);
        return .{ .kind = .regexp, .start = start, .end = lex.at, .newline = false };
    }

    fn fail(lex: *Lexer, at: u32, message: []const u8) Token {
        lex.at = @intCast(lex.src.len);
        assert(message.len > 0);
        return .{ .kind = .invalid, .start = at, .end = at, .newline = false, .message = message };
    }

    /// Skips white space and comments. Returns whether a line terminator was among them.
    fn skipSpace(lex: *Lexer) error{Unterminated}!bool {
        const first = lex.at == 0;
        var newline = false;
        while (lex.at < lex.src.len) {
            const c = lex.src[lex.at];
            if (c == '\n' or c == '\r') {
                newline = true;
                lex.at += 1;
            } else if (c == ' ' or c == '\t' or c == 0x0B or c == 0x0C) {
                lex.at += 1;
            } else if ((c == '/' and std.mem.startsWith(u8, lex.src[lex.at..], "//")) or
                (!lex.module and c == '<' and std.mem.startsWith(u8, lex.src[lex.at..], "<!--")) or
                (!lex.module and c == '-' and (first or newline) and
                    std.mem.startsWith(u8, lex.src[lex.at..], "-->")))
            {
                // A single-line comment ends at any line terminator (ECMA-262 12.4).
                while (lex.at < lex.src.len and lineTerminatorLen(lex.src[lex.at..]) == 0) {
                    lex.at += 1;
                }
            } else if (c == '#' and lex.at == 0 and lex.src.len > 1 and lex.src[1] == '!') {
                // A hashbang comment ends at the first line terminator (ECMA-262 12.5).
                while (lex.at < lex.src.len and lineTerminatorLen(lex.src[lex.at..]) == 0)
                    lex.at += 1;
            } else if (c == '/' and lex.at + 1 < lex.src.len and lex.src[lex.at + 1] == '*') {
                const end = std.mem.indexOfPos(u8, lex.src, lex.at + 2, "*/") orelse
                    return error.Unterminated;
                const comment = lex.src[lex.at..end];
                newline = newline or std.mem.indexOfAny(u8, comment, "\n\r") != null or
                    std.mem.indexOf(u8, comment, "\u{2028}") != null or
                    std.mem.indexOf(u8, comment, "\u{2029}") != null;
                lex.at = @intCast(end + 2);
            } else if (c >= 0x80) {
                const n = unicodeSpace(lex.src[lex.at..]);
                if (n == 0) break;
                if (n == 3 and lex.src[lex.at + 2] >= 0xA8 and lex.src[lex.at + 1] == 0x80 and
                    lex.src[lex.at] == 0xE2) newline = true;
                lex.at += n;
            } else break;
        }
        assert(lex.at <= lex.src.len);
        return newline;
    }

    /// The byte length of the line terminator that starts `s`, or 0: LF, CR, U+2028, U+2029.
    pub fn lineTerminatorLen(s: []const u8) u32 {
        if (s[0] == '\n' or s[0] == '\r') return 1;
        const wide = s.len >= 3 and s[0] == 0xE2 and s[1] == 0x80 and
            (s[2] == 0xA8 or s[2] == 0xA9);
        return if (wide) 3 else 0;
    }

    fn ident(lex: *Lexer) Kind {
        var kind: Kind = .ident;
        while (lex.at < lex.src.len) {
            const c = lex.src[lex.at];
            if (c == '\\') {
                kind = .escaped_ident;
                lex.at += 2;
                if (lex.at < lex.src.len and lex.src[lex.at] == '{') {
                    while (lex.at < lex.src.len and lex.src[lex.at] != '}') lex.at += 1;
                    lex.at += 1;
                } else lex.at += 4;
            } else {
                const n = lex.identUnit(false);
                if (n == 0) break;
                lex.at += n;
            }
        }
        lex.at = @min(lex.at, @as(u32, @intCast(lex.src.len)));
        return kind;
    }

    /// The length of the code point at `at` when it starts an identifier (`first`) or continues
    /// one, or 0. A backslash is neither: `ident` scans escapes itself.
    fn identUnit(lex: *Lexer, first: bool) u32 {
        assert(lex.at < lex.src.len);
        const c = lex.src[lex.at];
        if (c < 0x80) {
            if (c == '\\') return 0;
            const ok = if (first) isIdentStart(c) else isIdentPart(c);
            return @intFromBool(ok);
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch return 0;
        if (lex.at + n > lex.src.len) return 0;
        const cp = std.unicode.utf8Decode(lex.src[lex.at..][0..n]) catch return 0;
        assert(n > 1);
        return if (identCodePoint(cp, first)) n else 0;
    }

    fn number(lex: *Lexer) error{Invalid}!Kind {
        const start = lex.at;
        const kind = try lex.numberEnd();
        assert(lex.at > start);
        if (!separatorsValid(lex.src[start..lex.at])) return error.Invalid;
        return kind;
    }

    fn numberEnd(lex: *Lexer) error{Invalid}!Kind {
        const s = lex.src;
        if (s[lex.at] == '0' and lex.at + 1 < s.len and std.ascii.isAlphabetic(s[lex.at + 1])) {
            const base = std.ascii.toLower(s[lex.at + 1]);
            if (base == 'x' or base == 'o' or base == 'b') {
                lex.at += 2;
                const digits_start = lex.at;
                while (lex.at < s.len and
                    (std.ascii.isAlphanumeric(s[lex.at]) or s[lex.at] == '_'))
                {
                    lex.at += 1;
                }
                if (lex.at == digits_start) return error.Invalid;
                if (s[lex.at - 1] == 'n') return .bigint;
                return .number;
            }
        }
        while (lex.at < s.len and (isDigit(s[lex.at]) or s[lex.at] == '_')) lex.at += 1;
        if (lex.at < s.len and s[lex.at] == 'n') {
            lex.at += 1;
            return .bigint;
        }
        if (lex.at < s.len and s[lex.at] == '.') {
            lex.at += 1;
            while (lex.at < s.len and (isDigit(s[lex.at]) or s[lex.at] == '_')) lex.at += 1;
        }
        if (lex.at < s.len and (s[lex.at] == 'e' or s[lex.at] == 'E')) {
            lex.at += 1;
            if (lex.at < s.len and (s[lex.at] == '+' or s[lex.at] == '-')) lex.at += 1;
            if (lex.at >= s.len or !isDigit(s[lex.at])) return error.Invalid;
            while (lex.at < s.len and (isDigit(s[lex.at]) or s[lex.at] == '_')) lex.at += 1;
        }
        if (lex.at < s.len and (s[lex.at] == '\\' or lex.identUnit(true) != 0)) return error.Invalid;
        return .number;
    }

    fn string(lex: *Lexer, quote: u8) error{Unterminated}!void {
        assert(lex.src[lex.at] == quote);
        lex.at += 1;
        while (lex.at < lex.src.len) {
            const c = lex.src[lex.at];
            lex.at += 1;
            if (c == quote) return;
            if (c == '\\') {
                if (std.mem.startsWith(u8, lex.src[lex.at..], "\r\n")) lex.at += 1;
                lex.at += 1;
            } else if (c == '\n' or c == '\r') return error.Unterminated;
        }
        return error.Unterminated;
    }

    /// Scans template characters after a backtick or a `}`, up to and including a backtick or
    /// a `${`.
    fn templateChunk(lex: *Lexer) error{Unterminated}!Kind {
        while (lex.at < lex.src.len) {
            const c = lex.src[lex.at];
            lex.at += 1;
            if (c == '`') return .template_full;
            if (c == '\\') {
                lex.at += 1;
            } else if (c == '$' and lex.at < lex.src.len and lex.src[lex.at] == '{') {
                lex.at += 1;
                return .template_head;
            }
        }
        return error.Unterminated;
    }
};

const puncts = [_][]const u8{
    ">>>=", "...", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=",
    "=>",   "==",  "!=",  "<=",  ">=",  "&&",  "||",  "??",  "?.",  "++",  "--",
    "+=",   "-=",  "*=",  "/=",  "%=",  "&=",  "|=",  "^=",  "<<",  ">>",  "**",
    "{",    "}",   "(",   ")",   "[",   "]",   ";",   ",",   "<",   ">",   "+",
    "-",    "*",   "/",   "%",   "&",   "|",   "^",   "!",   "~",   "?",   ":",
    "=",    ".",   "@",
};

fn punctLen(s: []const u8) u32 {
    assert(s.len > 0);
    for (puncts) |p| {
        if (p[0] != s[0] or p.len > s.len) continue;
        if (std.mem.eql(u8, s[0..p.len], p)) {
            // `?.` followed by a digit is a conditional and a number, as in `a?.5:b`.
            if (std.mem.eql(u8, p, "?.") and s.len > 2 and isDigit(s[2])) return 1;
            return @intCast(p.len);
        }
    }
    return 0;
}

/// The byte length of a Unicode space or line terminator at the start of `s`, or 0.
fn unicodeSpace(s: []const u8) u32 {
    assert(s.len > 0);
    assert(s[0] >= 0x80);
    if (s.len >= 2 and s[0] == 0xC2 and s[1] == 0xA0) return 2;
    if (s.len >= 3 and s[0] == 0xEF and s[1] == 0xBB and s[2] == 0xBF) return 3;
    if (s.len >= 3 and s[0] == 0xE2 and s[1] == 0x80 and
        ((s[2] >= 0x80 and s[2] <= 0x8A) or s[2] == 0xA8 or s[2] == 0xA9 or s[2] == 0xAF)) return 3;
    if (s.len >= 3 and s[0] == 0xE2 and s[1] == 0x81 and s[2] == 0x9F) return 3;
    if (s.len >= 3 and s[0] == 0xE3 and s[1] == 0x80 and s[2] == 0x80) return 3;
    if (s.len >= 3 and s[0] == 0xE1 and s[1] == 0x9A and s[2] == 0x80) return 3;
    return 0;
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Whether each `_` in numeric literal `text` stands between two digits of its base, and none
/// follows a leading 0 of a decimal literal (ECMA-262 12.9.3, NumericLiteralSeparator).
fn separatorsValid(text: []const u8) bool {
    assert(text.len > 0);
    const prefixed = text.len > 1 and text[0] == '0' and std.ascii.isAlphabetic(text[1]);
    const digits = if (prefixed) text[2..] else text;
    // `0_1`, `00_1`, and `08_1` are legacy forms, which take no separator.
    const leading_zero = !prefixed and text[0] == '0' and text.len > 1 and isDigitOrSep(text[1]);
    if (leading_zero and std.mem.indexOfScalar(u8, integerPart(text), '_') != null) return false;
    for (digits, 0..) |c, i| {
        if (c != '_') continue;
        if (i == 0 or i + 1 >= digits.len) return false;
        if (!digitOf(prefixed, digits[i - 1]) or !digitOf(prefixed, digits[i + 1])) return false;
    }
    return true;
}

fn isDigitOrSep(c: u8) bool {
    return isDigit(c) or c == '_';
}

/// The digits of decimal literal `text` before its `.`, exponent, or BigInt suffix.
fn integerPart(text: []const u8) []const u8 {
    var end: u32 = 0;
    while (end < text.len and isDigitOrSep(text[end])) end += 1;
    return text[0..end];
}

/// Whether `c` is a digit next to which a separator may stand: a hex digit in a prefixed
/// literal, a decimal digit in any other.
fn digitOf(prefixed: bool, c: u8) bool {
    return if (prefixed) std.ascii.isHex(c) else isDigit(c);
}

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c == '\\' or c >= 0x80;
}

/// Whether the non-ASCII code point `cp` starts an identifier (`first`) or continues one
/// (ECMA-262 12.7, IdentifierStartChar and IdentifierPartChar).
pub fn identCodePoint(cp: u21, first: bool) bool {
    assert(cp >= 0x80);
    if (first) return unicode.has("ID_Start", cp);
    return cp == 0x200C or cp == 0x200D or unicode.has("ID_Continue", cp);
}

pub fn isIdentPart(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}
