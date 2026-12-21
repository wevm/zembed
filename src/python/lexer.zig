//! Python 3 tokens from UTF-8 source, as CPython's tokenizer reads them: indentation becomes
//! `indent` and `dedent`, brackets join lines, and a backslash continues one. A string token
//! keeps its prefix and quotes, which the parser decodes, so an f-string reaches the parser
//! whole with its nested replacement fields.
const std = @import("std");
const assert = std.debug.assert;

pub const Kind = enum { name, number, string, op, newline, indent, dedent, end };

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    line: u32,
    /// The UTF-8 byte offset of the token's first byte within its line.
    col: u32,
    /// The line and column after the token's last byte, which differ from the start only for
    /// a string that spans lines.
    end_line: u32 = 0,
    end_col: u32 = 0,
};

pub const Error = error{ SyntaxError, IndentationError, OutOfMemory };

pub const Lexer = struct {
    src: []const u8,
    pos: u32 = 0,
    line: u32 = 1,
    line_start: u32 = 0,
    /// Columns before the source's first line, for a field's expression inside a string.
    col_base: u32 = 0,
    /// Open brackets. Inside them newlines and indentation are insignificant.
    depth: u32 = 0,
    indents: [100]u32 = undefined,
    levels: u32 = 1,
    pending_dedents: u32 = 0,
    at_line_start: bool = true,
    /// The message and line of the first error, for the caller's SyntaxError.
    message: []const u8 = "",
    error_line: u32 = 0,
    /// The 1-based byte column of the first error on its line, or 0 when unknown.
    error_col: u32 = 0,

    pub fn init(src: []const u8) Lexer {
        assert(src.len < std.math.maxInt(u32));
        var l: Lexer = .{ .src = src };
        l.indents[0] = 0;
        // A UTF-8 byte order mark starts no token.
        if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) l.pos = 3;
        return l;
    }

    pub fn fail(l: *Lexer, message: []const u8) Error {
        if (l.message.len == 0) {
            l.message = message;
            l.error_line = l.line;
            l.error_col = l.colOf(@min(l.pos, @as(u32, @intCast(l.src.len)))) + 1;
        }
        return error.SyntaxError;
    }

    fn peekByte(l: *const Lexer, ahead: u32) u8 {
        const i = l.pos + ahead;
        return if (i < l.src.len) l.src[i] else 0;
    }

    /// The column of byte `pos` on the current line.
    fn colOf(l: *const Lexer, pos: u32) u32 {
        assert(pos <= l.src.len);
        const base = if (l.line_start == 0) l.col_base else 0;
        return (pos -| l.line_start) + base;
    }

    fn token(l: *const Lexer, kind: Kind, start: u32) Token {
        assert(start <= l.pos);
        assert(l.pos - start < std.math.maxInt(u32));
        const col = l.colOf(start);
        return .{
            .kind = kind,
            .text = l.src[start..l.pos],
            .line = l.line,
            .col = col,
            .end_line = l.line,
            .end_col = col + (l.pos - start),
        };
    }

    pub fn next(l: *Lexer) Error!Token {
        if (l.pending_dedents > 0) {
            l.pending_dedents -= 1;
            return l.token(.dedent, l.pos);
        }
        if (l.at_line_start and l.depth == 0) {
            if (try l.indentation()) |t| return t;
        }
        try l.skipSpace();
        if (l.pos >= l.src.len) return l.finish();
        const c = l.src[l.pos];
        if (c == '\n' or c == '\r') {
            const start = l.pos;
            l.newlineChars();
            if (l.depth > 0) {
                l.line += 1;
                l.line_start = l.pos;
                return l.next();
            }
            l.at_line_start = true;
            const t: Token = .{ .kind = .newline, .text = l.src[start..l.pos], .line = l.line, .col = 0 };
            l.line += 1;
            l.line_start = l.pos;
            return t;
        }
        if (isNameStart(c)) return l.nameOrString();
        if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(l.peekByte(1)))) return l.number();
        if (c == '"' or c == '\'') return l.string(l.pos);
        return l.operator();
    }

    fn newlineChars(l: *Lexer) void {
        if (l.src[l.pos] == '\r' and l.peekByte(1) == '\n') l.pos += 1;
        l.pos += 1;
    }

    fn finish(l: *Lexer) Error!Token {
        if (!l.at_line_start and l.depth == 0) {
            l.at_line_start = true;
            return l.token(.newline, l.pos);
        }
        if (l.depth > 0) return l.fail("unexpected EOF while parsing");
        if (l.levels > 1) {
            l.levels -= 1;
            return l.token(.dedent, l.pos);
        }
        return l.token(.end, l.pos);
    }

    fn skipSpace(l: *Lexer) Error!void {
        while (l.pos < l.src.len) {
            const c = l.src[l.pos];
            if (c == ' ' or c == '\t' or c == '\x0c') {
                l.pos += 1;
            } else if (c == '#') {
                while (l.pos < l.src.len and l.src[l.pos] != '\n' and l.src[l.pos] != '\r') l.pos += 1;
            } else if (c == '\\' and (l.peekByte(1) == '\n' or l.peekByte(1) == '\r')) {
                l.pos += 1;
                l.newlineChars();
                l.line += 1;
                l.line_start = l.pos;
                // A continuation must continue into more source, as CPython's tokenizer requires.
                if (l.pos >= l.src.len) return l.fail("unexpected EOF while parsing");
            } else if (c == '\\' and l.pos + 1 == l.src.len) {
                // A source ends in a newline, so a final backslash continues past the end.
                return l.fail("unexpected EOF while parsing");
            } else break;
        }
    }

    // Measure the indentation of a logical line, skipping blank and comment lines.
    fn indentation(l: *Lexer) Error!?Token {
        while (true) {
            var col: u32 = 0;
            const start = l.pos;
            while (l.pos < l.src.len) : (l.pos += 1) {
                switch (l.src[l.pos]) {
                    ' ' => col += 1,
                    '\t' => col = (col / 8 + 1) * 8,
                    '\x0c' => col = 0,
                    else => break,
                }
            }
            const c = l.peekByte(0);
            if (c == '#') {
                while (l.pos < l.src.len and l.src[l.pos] != '\n' and l.src[l.pos] != '\r') l.pos += 1;
            }
            const d = l.peekByte(0);
            if (d == '\n' or d == '\r') {
                l.newlineChars();
                l.line += 1;
                l.line_start = l.pos;
                continue;
            }
            if (d == '\\' and (l.peekByte(1) == '\n' or l.peekByte(1) == '\r')) {
                // A continuation line at the start counts as indentation of what follows.
                l.pos = start;
                l.at_line_start = false;
                return null;
            }
            if (l.pos >= l.src.len) return null;
            l.at_line_start = false;
            return l.indentTo(col);
        }
    }

    fn indentTo(l: *Lexer, col: u32) Error!?Token {
        const current = l.indents[l.levels - 1];
        if (col == current) return null;
        if (col > current) {
            if (l.levels == l.indents.len) return l.fail("too many levels of indentation");
            l.indents[l.levels] = col;
            l.levels += 1;
            return l.token(.indent, l.pos);
        }
        var count: u32 = 0;
        while (l.levels > 1 and l.indents[l.levels - 1] > col) {
            l.levels -= 1;
            count += 1;
        }
        if (l.indents[l.levels - 1] != col) {
            l.message = "unindent does not match any outer indentation level";
            l.error_line = l.line;
            return error.IndentationError;
        }
        assert(count > 0);
        l.pending_dedents = count - 1;
        return l.token(.dedent, l.pos);
    }

    fn isNameStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
    }

    fn isNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }

    fn nameOrString(l: *Lexer) Error!Token {
        const start = l.pos;
        while (l.pos < l.src.len and isNameChar(l.src[l.pos])) l.pos += 1;
        const word = l.src[start..l.pos];
        const q = l.peekByte(0);
        if ((q == '"' or q == '\'') and word.len <= 3 and isPrefix(word)) return l.string(start);
        if (q == '"' or q == '\'') if (incompatible(word)) |message| return l.fail(message);
        return l.token(.name, start);
    }

    /// The error for prefix letters that cannot combine before a quote, as CPython's
    /// `maybe_raise_syntax_error_for_string_prefixes` names the first such pair.
    fn incompatible(word: []const u8) ?[]const u8 {
        if (word.len < 2 or word.len > 5) return null;
        var seen: [26]bool = @splat(false);
        for (word) |c| {
            const lower = std.ascii.toLower(c);
            if (std.mem.indexOfScalar(u8, "rbfut", lower) == null) return null;
            if (seen[lower - 'a']) return null;
            seen[lower - 'a'] = true;
        }
        const pairs = [_][2]u8{ .{ 'u', 'b' }, .{ 'u', 'r' }, .{ 'u', 'f' }, .{ 'u', 't' }, .{ 'b', 'f' }, .{ 'b', 't' }, .{ 'f', 't' } };
        const messages = [_][]const u8{
            "'u' and 'b' prefixes are incompatible", "'u' and 'r' prefixes are incompatible",
            "'u' and 'f' prefixes are incompatible", "'u' and 't' prefixes are incompatible",
            "'b' and 'f' prefixes are incompatible", "'b' and 't' prefixes are incompatible",
            "'f' and 't' prefixes are incompatible",
        };
        for (pairs, messages) |pair, message| {
            if (seen[pair[0] - 'a'] and seen[pair[1] - 'a']) return message;
        }
        assert(word.len >= 2);
        return null;
    }

    fn isPrefix(word: []const u8) bool {
        var seen: [5]bool = .{ false, false, false, false, false };
        for (word) |c| {
            const i: u32 = switch (std.ascii.toLower(c)) {
                'r' => 0,
                'b' => 1,
                'f' => 2,
                'u' => 3,
                't' => 4,
                else => return false,
            };
            if (seen[i]) return false;
            seen[i] = true;
        }
        if (seen[3] and word.len > 1) return false;
        // At most one of `b`, `f` and `t`.
        const kinds = @as(u32, @intFromBool(seen[1])) + @intFromBool(seen[2]) + @intFromBool(seen[4]);
        return kinds <= 1;
    }

    // Scan a string literal from its prefix at `start` to its closing quotes.
    fn string(l: *Lexer, start: u32) Error!Token {
        const prefix = l.src[start..l.pos];
        var raw = false;
        var kind: u8 = 0;
        for (prefix) |c| switch (std.ascii.toLower(c)) {
            'r' => raw = true,
            'f', 't' => kind = std.ascii.toLower(c),
            else => {},
        };
        const q = l.src[l.pos];
        const triple = l.peekByte(1) == q and l.peekByte(2) == q;
        const line = l.line;
        const col = l.colOf(start);
        l.pos += if (triple) 3 else 1;
        try l.stringBody(q, triple, raw, kind);
        // A string that spans lines starts where its prefix does, as CPython's token does.
        var t = l.token(.string, start);
        t.line = line;
        t.col = col;
        t.end_col = l.colOf(l.pos);
        assert(t.end_line >= t.line);
        return t;
    }

    /// Scans a string body to its closing quotes. `kind` is the `f` or `t` of a formatted
    /// string, or 0.
    fn stringBody(l: *Lexer, q: u8, triple: bool, raw: bool, kind: u8) Error!void {
        const fmt = kind != 0;
        var braces: u32 = 0;
        // Brackets open in the outermost field's expression, and whether its spec began.
        var brackets: u32 = 0;
        var spec = false;
        while (true) {
            if (l.pos >= l.src.len) return l.fail(if (triple)
                "unterminated triple-quoted string literal"
            else
                "unterminated string literal");
            const c = l.src[l.pos];
            if (braces > 0 and !spec and c == '#') {
                // A comment in a field's expression runs to the end of the line (PEP 701).
                // A single-quoted field continues on the next line, so a comment that reaches
                // the end of the source leaves its brace open.
                while (l.pos < l.src.len and l.src[l.pos] != '\n' and l.src[l.pos] != '\r') l.pos += 1;
                if (!triple and l.pos >= l.src.len) return l.fail("'{' was never closed");
                continue;
            }
            if (braces > 0 and (c == '"' or c == '\'')) {
                // A string nested in a replacement field.
                const inner_triple = l.peekByte(1) == c and l.peekByte(2) == c;
                l.pos += if (inner_triple) 3 else 1;
                l.stringBody(c, inner_triple, false, 0) catch |err| {
                    // An unterminated string that opens with the outer quotes means the field
                    // lacks its `}`, as CPython's tokenizer reports.
                    if (c == q and inner_triple == triple and std.mem.startsWith(u8, l.message, "unterminated")) {
                        l.message = if (kind == 't') "t-string: expecting '}'" else "f-string: expecting '}'";
                    }
                    return err;
                };
                continue;
            }
            if (braces > 0 and !spec and c == '\\' and l.peekByte(1) != '\n' and l.peekByte(1) != '\r') {
                // A backslash in a field's expression continues a line or fails, as in code.
                return l.fail("unexpected character after line continuation character");
            }
            if (c == q and braces == 0) {
                if (!triple) {
                    l.pos += 1;
                    return;
                }
                if (l.peekByte(1) == q and l.peekByte(2) == q) {
                    l.pos += 3;
                    return;
                }
            }
            if (fmt and !raw and braces == 0 and c == '\\' and l.peekByte(1) == 'N' and l.peekByte(2) == '{') {
                // `\N{NAME}` names a character, so its brace opens no field.
                while (l.pos < l.src.len and l.src[l.pos] != '}' and l.src[l.pos] != '\n') l.pos += 1;
                continue;
            }
            const brace = l.peekByte(1) == '{' or l.peekByte(1) == '}';
            if (c == '\\' and fmt and braces == 0 and brace) {
                // A backslash escapes no brace of an f-string, which still opens a field.
                l.pos += 1;
                continue;
            }
            if (c == '\\' and (!raw or l.pos + 1 < l.src.len)) {
                l.pos += 1;
                if (l.pos < l.src.len and (l.src[l.pos] == '\n' or l.src[l.pos] == '\r')) {
                    l.newlineChars();
                    l.line += 1;
                    l.line_start = l.pos;
                } else l.pos += 1;
                continue;
            }
            if (c == '\n' or c == '\r') {
                if (!triple and braces == 0) return l.fail("unterminated string literal");
                l.newlineChars();
                l.line += 1;
                l.line_start = l.pos;
                continue;
            }
            if (fmt) {
                if (c == '{') {
                    if (braces == 0 and l.peekByte(1) == '{') {
                        l.pos += 2;
                        continue;
                    }
                    braces += 1;
                } else if (c == '}' and braces > 0) {
                    braces -= 1;
                    if (braces == 0) {
                        brackets = 0;
                        spec = false;
                    }
                } else if (braces > 0 and (c == '(' or c == '[')) {
                    brackets += 1;
                } else if (braces > 0 and (c == ')' or c == ']')) {
                    brackets -|= 1;
                } else if (braces == 1 and brackets == 0 and c == ':') {
                    spec = true;
                }
            }
            l.pos += 1;
        }
    }

    fn number(l: *Lexer) Error!Token {
        const start = l.pos;
        const c = l.src[l.pos];
        if (c == '0' and l.pos + 1 < l.src.len and std.mem.indexOfScalar(u8, "xXoObB", l.src[l.pos + 1]) != null) {
            l.pos += 2;
            while (l.pos < l.src.len and (std.ascii.isAlphanumeric(l.src[l.pos]) or l.src[l.pos] == '_')) l.pos += 1;
            return l.token(.number, start);
        }
        l.digits();
        if (l.peekByte(0) == '.') {
            l.pos += 1;
            l.digits();
        }
        const e = l.peekByte(0);
        if (e == 'e' or e == 'E') {
            const sign = l.peekByte(1);
            const skip: u32 = if (sign == '+' or sign == '-') 2 else 1;
            if (std.ascii.isDigit(l.peekByte(skip))) {
                l.pos += skip;
                l.digits();
            }
        }
        const j = l.peekByte(0);
        if (j == 'j' or j == 'J') l.pos += 1;
        if (isNameChar(l.peekByte(0)) and !l.keywordFollows()) {
            return l.fail("invalid decimal literal");
        }
        return l.token(.number, start);
    }

    /// Whether a keyword that valid code may place after a number starts at the cursor, as
    /// in `1if x else 0`. CPython's `verify_end_of_number` accepts these with a warning.
    fn keywordFollows(l: *const Lexer) bool {
        assert(l.pos < l.src.len);
        const rest = l.src[l.pos..];
        const words = [_][]const u8{ "and", "else", "for", "if", "in", "is", "or", "not" };
        for (words) |w| if (std.mem.startsWith(u8, rest, w)) return true;
        assert(rest.len > 0);
        return false;
    }

    fn digits(l: *Lexer) void {
        while (l.pos < l.src.len and (std.ascii.isDigit(l.src[l.pos]) or l.src[l.pos] == '_')) l.pos += 1;
    }

    const three = [_][]const u8{ "**=", "//=", ">>=", "<<=", "...", "!=" };
    const two = [_][]const u8{
        "**", "//", ">>", "<<", "<=", ">=", "==", "!=", "->", "+=", "-=", "*=", "/=",
        "%=", "&=", "|=", "^=", "@=", ":=",
    };

    fn operator(l: *Lexer) Error!Token {
        const start = l.pos;
        const rest = l.src[l.pos..];
        for (three) |op| if (std.mem.startsWith(u8, rest, op)) {
            l.pos += @intCast(op.len);
            return l.token(.op, start);
        };
        for (two) |op| if (std.mem.startsWith(u8, rest, op)) {
            l.pos += 2;
            return l.token(.op, start);
        };
        const c = rest[0];
        if (std.mem.indexOfScalar(u8, "+-*/%@&|^~<>()[]{},:;.=!", c) == null) {
            return l.fail("invalid character in identifier");
        }
        switch (c) {
            '(', '[', '{' => {
                // CPython's tokenizer stops at 200 open brackets (MAXLEVEL).
                if (l.depth >= 200) return l.fail("too many nested parentheses");
                l.depth += 1;
            },
            ')', ']', '}' => {
                if (l.depth == 0) return l.fail("unmatched ')'");
                l.depth -= 1;
            },
            else => {},
        }
        l.pos += 1;
        return l.token(.op, start);
    }
};
