//! The shell grammar: tokens, the scanner of nested quotes and substitutions, and a parser
//! that turns one complete command at a time into a tree of commands. POSIX.1-2024, Shell
//! Command Language sections 2.3, 2.9 and 2.10, with the bash 5.3 forms the corpus uses:
//! `[[ ]]`, `(( ))`, `for (( ))`, `function`, `|&`, `&>`, here-strings and `;&`.
//!
//! The parser keeps words as raw source text. The expander rescans each word, so a command
//! substitution is parsed only when it runs, as bash parses it. Parsing returns after each
//! complete command, so a later syntax error lets earlier commands run, as bash does.
//! Every loop is bounded by the input length or a fixed nesting depth, with no recursion.
const std = @import("std");
const Bump = @import("bump.zig").Bump;
const name_map = @import("names.zig");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{ OutOfMemory, Syntax, Limit };

/// The deepest nesting of quotes, substitutions and compound commands.
pub const max_depth = 128;

/// A word as written, with its quotes and substitutions.
pub const Word = struct { raw: Bytes, line: u32 };

pub const RedirectOp = enum {
    read, // <
    write, // >
    append, // >>
    clobber, // >|
    read_write, // <>
    dup_in, // <&
    dup_out, // >&
    both, // &>
    both_append, // &>>
    heredoc, // << and <<-
    herestring, // <<<
};

pub const Heredoc = struct { body: Bytes = "", quoted: bool, strip: bool, delimiter: Bytes };

pub const Redirect = struct {
    op: RedirectOp,
    /// The descriptor before the operator, if written.
    fd: ?u32 = null,
    /// The variable of a `{name}>` form, which receives a descriptor of 10 or more.
    fd_var: ?Bytes = null,
    target: Word,
    heredoc: ?*Heredoc = null,
};

pub const Link = enum { end, seq, background, and_if, or_if, pipe, pipe_both };

pub const Clause = struct { cond: []const Command, body: []const Command };
pub const CaseItem = struct {
    patterns: []const Word,
    body: []const Command,
    /// `;;` ends the case, `;&` runs the next body, `;;&` tests the next patterns.
    next: enum { stop, fall, retest },
};

/// One token of a `[[ ]]` expression. Operators are `!`, `(`, `)`, `&&` and `||`.
pub const CondToken = struct { word: Word, op: bool };

pub const If = struct { clauses: []const Clause, otherwise: ?[]const Command };
pub const Loop = struct { until: bool, cond: []const Command, body: []const Command };
pub const For = struct { name: Bytes, words: ?[]const Word, body: []const Command, select: bool };
pub const ArithFor = struct { init: Bytes, cond: Bytes, step: Bytes, body: []const Command };
pub const Case = struct { word: Word, items: []const CaseItem };
pub const Function = struct { name: Bytes, body: *const Command, source: Bytes };

/// A command's kind. The compound kinds sit behind pointers, so a `Command` takes 64 bytes
/// and a line of 100,000 simple commands fits the shell's memory.
pub const Kind = union(enum) {
    simple: []const Word,
    group: []const Command,
    subshell: []const Command,
    @"if": *const If,
    loop: *const Loop,
    @"for": *const For,
    arith_for: *const ArithFor,
    case: *const Case,
    function: *const Function,
    cond: []const CondToken,
    arith: Bytes,
};

pub const Command = struct {
    kind: Kind,
    redirects: []const Redirect = &.{},
    next: Link = .end,
    /// `!` before the pipeline this command starts.
    negate: bool = false,
    /// `time` before the pipeline this command starts.
    time: bool = false,
    /// `time -p`, which reports in the POSIX format.
    time_posix: bool = false,
    /// The name of the coprocess this command runs as, after `coproc`.
    coproc: ?Bytes = null,
    line: u32,
};

/// Where and why parsing stopped: the token bash names, or the end of input.
pub const Failure = struct {
    token: Bytes = "",
    line: u32 = 0,
    eof: bool = false,
    /// At the end of input, the keyword of the innermost open construct and its line.
    opener: Bytes = "",
    opened: u32 = 0,
    /// The token closed a command substitution early, which bash names with the `)` it
    /// looked for.
    in_sub: bool = false,
    /// The token sits in a compound assignment, after which bash's parser reads on from the
    /// next line.
    goes_on: bool = false,
};

/// The bytes `wordEnd` steps over one at a time: no metacharacter, quote, escape, `$`, or
/// bracket that starts a construct.
const word_plain = blk: {
    var table: [256]bool = @splat(true);
    for (" \t\n;&|<>()\\`\"'$[") |c| table[c] = false;
    break :blk table;
};

fn isMeta(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => true,
        else => false,
    };
}

/// Whether `src[i..]` opens bash 5.3's `${ cmd; }` or `${| cmd; }`: a blank, a newline or
/// a `|` after `${`.
pub fn funsub(src: Bytes, i: u32) bool {
    assert(i < src.len);
    assert(src[i] == '$');
    if (i + 2 >= src.len or src[i + 1] != '{') return false;
    return std.mem.findScalar(u8, " \t\n|", src[i + 2]) != null;
}

pub fn isName(s: Bytes) bool {
    assert(s.len <= max_len);
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// The construct a scan sits in. `count` holds open parentheses or `case` keywords.
const Context = struct {
    kind: enum { squote, ansi, dquote, backtick, brace, paren, arith, list },
    count: u32 = 0,
    cases: u32 = 0,
    quoted: bool = false,
    /// Inside an extended pattern, where bash's parse_matched_pair reads no comments, even
    /// in a command substitution.
    bare: bool = false,
    /// In a command substitution, the newline after a here-document operator and the end
    /// of the bodies that follow it, which the scan skips.
    doc_nl: u32 = 0,
    doc_end: u32 = 0,
    /// A `${ cmd; }` or `${| cmd; }`, which only a `}` in a reserved word's place closes, as
    /// bash 5.3 parses its body as commands. `count` holds the `{` groups open inside.
    funsub: bool = false,
    /// A command substitution inside `$((...))`, whose here-documents read no body until
    /// the arithmetic falls back to a command substitution.
    in_arith: bool = false,
    /// Where the text after an arithmetic opener starts, which a fallback scans again from.
    start: u32 = 0,
};

/// Returns the length of the opener of a nested construct at `src[i]`, or zero.
fn opener(src: Bytes, i: u32, in_dquote: bool) struct { len: u32, ctx: ?Context } {
    assert(src.len <= max_len);
    const c = src[i];
    const next: u8 = if (i + 1 < src.len) src[i + 1] else 0;
    const third: u8 = if (i + 2 < src.len) src[i + 2] else 0;
    if (c == '`') return .{ .len = 1, .ctx = .{ .kind = .backtick } };
    if (c == '"' and !in_dquote) return .{ .len = 1, .ctx = .{ .kind = .dquote } };
    if (c == '\'' and !in_dquote) return .{ .len = 1, .ctx = .{ .kind = .squote } };
    if (c != '$') return .{ .len = 0, .ctx = null };
    // `$$` is one parameter, so a `{` or `(` after it opens nothing.
    if (next == '$') return .{ .len = 2, .ctx = null };
    if (next == '(' and third == '(') {
        return .{ .len = 3, .ctx = .{ .kind = .arith, .start = i + 3 } };
    }
    if (next == '(') return .{ .len = 2, .ctx = .{ .kind = .paren } };
    if (next == '{') return .{ .len = 2, .ctx = .{
        .kind = .brace,
        .quoted = in_dquote,
        .funsub = funsub(src, i),
    } };
    // Inside double quotes bash matches no brackets, so a quote there ends the string.
    if (next == '[' and !in_dquote) return .{ .len = 2, .ctx = .{ .kind = .list, .count = 0 } };
    if (next == '\'' and !in_dquote) return .{ .len = 2, .ctx = .{ .kind = .ansi } };
    if (next == '"' and !in_dquote) return .{ .len = 2, .ctx = .{ .kind = .dquote } };
    return .{ .len = 0, .ctx = null };
}

fn keywordAt(src: Bytes, i: u32, word: Bytes) bool {
    assert(src.len <= max_len);
    assert(word.len <= max_len);
    if (!std.mem.startsWith(u8, src[i..], word)) return false;
    if (i > 0 and !isMeta(src[i - 1])) return false;
    const end = i + word.len;
    return end >= src.len or isMeta(src[end]);
}

/// Scans to the end of the construct that opens at `src[start]` with a context of `first`
/// and `skip` opener bytes, and returns the index just past its closer.
pub fn close(src: Bytes, start: u32, first: Context, skip: u32) Error!u32 {
    assert(src.len <= max_len);
    assert(start <= src.len);
    return (try scan(src, start, first, skip)).end;
}

/// Where the `$((` at `src[i]` ends, and whether it stays an arithmetic expansion rather
/// than falling back to a command substitution of a subshell.
pub fn arithEnd(src: Bytes, i: u32, in_dquote: bool) Error!struct { end: u32, arith: bool } {
    assert(i + 2 < src.len);
    const o = opener(src, i, in_dquote);
    assert(o.ctx.?.kind == .arith);
    const r = try scan(src, i, o.ctx.?, o.len);
    return .{ .end = r.end, .arith = !r.fell };
}

const Scan = struct { end: u32, fell: bool };

/// The bytes `stepIn` treats as more than one step forward outside a command substitution:
/// quotes, escapes, `$`, and the brackets that open or close a construct.
const scan_special = blk: {
    var table: [256]bool = @splat(false);
    for ("\\\"'`${}[]()") |c| table[c] = true;
    break :blk table;
};

fn scan(src: Bytes, start: u32, first: Context, skip: u32) Error!Scan {
    assert(src.len <= max_len);
    assert(start <= src.len);
    // Safe builds fill a stack declared undefined, and most constructs nest a few levels, so
    // a small stack serves first and the full 5 KB one only past it.
    var small: [8]Context = undefined;
    return scanIn(src, start, first, skip, &small) catch |e| switch (e) {
        error.Limit => scanDeep(src, start, first, skip),
        else => e,
    };
}

fn scanDeep(src: Bytes, start: u32, first: Context, skip: u32) Error!Scan {
    assert(src.len <= max_len);
    assert(start <= src.len);
    var stack: [max_depth]Context = undefined;
    return scanIn(src, start, first, skip, &stack);
}

/// Scans as `close` does, on `stack`. Every slot is written before it is read.
fn scanIn(src: Bytes, start: u32, first: Context, skip: u32, stack: []Context) Error!Scan {
    assert(src.len <= max_len);
    assert(stack.len > 0);
    assert(stack.len <= max_depth);
    stack[0] = first;
    var depth: u32 = 1;
    var fell = false;
    var i = start + skip;
    while (depth > 0) {
        assert(depth <= max_depth);
        if (i >= src.len) return error.Syntax;
        assert(i < src.len);
        const top = &stack[depth - 1];
        // Outside a command substitution, whose words matter, a plain byte only advances.
        if (top.kind != .paren) {
            while (i < src.len and !scan_special[src[i]]) i += 1;
            if (i >= src.len) return error.Syntax;
        }
        const step = stepIn(src, i, top);
        switch (step) {
            .pop => |n| {
                depth -= 1;
                i += n;
            },
            .advance => |n| i += n,
            .jump => |n| {
                fell = fell or depth == 1;
                i = n;
            },
            .push => |p| {
                if (depth == stack.len) return error.Limit;
                stack[depth] = p.ctx;
                depth += 1;
                i += p.len;
            },
        }
    }
    assert(i <= src.len);
    return .{ .end = i, .fell = fell };
}

/// Returns the byte that would close the innermost construct still open at the end of
/// `src`, as bash names it in `unexpected EOF while looking for matching`.
pub fn closerAtEnd(src: Bytes, start: u32, first: Context, skip: u32) u8 {
    assert(src.len <= max_len);
    // Safe builds fill the 5 KB stack on every call. Every slot is written before it is read.
    var stack: [max_depth]Context = undefined;
    stack[0] = first;
    var depth: u32 = 1;
    var i = start + skip;
    while (depth > 0 and i < src.len) {
        assert(depth <= max_depth);
        switch (stepIn(src, i, &stack[depth - 1])) {
            .pop => |n| {
                depth -= 1;
                i += n;
            },
            .advance => |n| i += n,
            .jump => |n| i = n,
            .push => |p| {
                if (depth == max_depth) return 0;
                stack[depth] = p.ctx;
                depth += 1;
                i += p.len;
            },
        }
    }
    if (depth == 0) return 0;
    assert(depth > 0);
    return switch (stack[depth - 1].kind) {
        .squote, .ansi => '\'',
        .dquote => '"',
        .backtick => '`',
        .brace => '}',
        .paren, .arith => ')',
        .list => ']',
    };
}

const Step = union(enum) {
    pop: u32,
    advance: u32,
    push: struct { len: u32, ctx: Context },
    /// Scans again from this index, which lies before the current one.
    jump: u32,
};

fn stepIn(src: Bytes, i: u32, top: *Context) Step {
    assert(src.len <= max_len);
    const c = src[i];
    const next: u8 = if (i + 1 < src.len) src[i + 1] else 0;
    switch (top.kind) {
        .squote => return if (c == '\'') .{ .pop = 1 } else .{ .advance = 1 },
        .ansi => {
            if (c == '\\') return .{ .advance = @min(2, @as(u32, @intCast(src.len - i))) };
            return if (c == '\'') .{ .pop = 1 } else .{ .advance = 1 };
        },
        .backtick => {
            if (c == '\\') return .{ .advance = @min(2, @as(u32, @intCast(src.len - i))) };
            return if (c == '`') .{ .pop = 1 } else .{ .advance = 1 };
        },
        else => {},
    }
    if (c == '\\') return .{ .advance = @min(2, @as(u32, @intCast(src.len - i))) };
    // Quotes inside `${...}` quote again, even within double quotes, as bash 5.3 matches
    // the braces (parse_matched_pair).
    const in_dquote = top.kind == .dquote;
    if (top.kind == .dquote and c == '"') return .{ .pop = 1 };
    if (top.funsub and (c == '{' or c == '}')) return funsubBrace(src, i, top);
    if (top.kind == .brace and c == '}') return .{ .pop = 1 };
    if (top.kind == .list and c == '[') top.count += 1;
    if (top.kind == .list and c == ']') {
        if (top.count == 0) return .{ .pop = 1 };
        top.count -= 1;
    }
    const o = opener(src, i, in_dquote);
    if (o.ctx) |ctx| {
        var inner = ctx;
        if (top.kind == .brace and top.quoted and ctx.kind == .brace) inner.quoted = true;
        inner.bare = top.bare;
        inner.in_arith = top.kind == .arith or top.in_arith;
        return .{ .push = .{ .len = o.len, .ctx = inner } };
    }
    // `$$` steps over as one parameter, so a quote after it opens no `$'...'`.
    if (o.len > 0) return .{ .advance = o.len };
    if (top.kind == .paren or top.kind == .arith) return parens(src, i, top, next);
    return .{ .advance = 1 };
}

/// A brace inside a function substitution's body: a `{` group opens and a `}` closes the
/// innermost group or the substitution, each only in a reserved word's place.
fn funsubBrace(src: Bytes, i: u32, top: *Context) Step {
    assert(top.funsub);
    assert(src[i] == '{' or src[i] == '}');
    var k = i;
    while (k > 0 and (src[k - 1] == ' ' or src[k - 1] == '\t')) k -= 1;
    const before: u8 = if (k > 0) src[k - 1] else ';';
    const after: u8 = if (i + 1 < src.len) src[i + 1] else ' ';
    if (src[i] == '{') {
        const opens = std.mem.findScalar(u8, ";\n&|({", before) != null and
            std.mem.findScalar(u8, " \t\n", after) != null;
        if (opens) top.count += 1;
        return .{ .advance = 1 };
    }
    if (std.mem.findScalar(u8, ";\n&", before) == null) return .{ .advance = 1 };
    if (top.count == 0) return .{ .pop = 1 };
    top.count -= 1;
    return .{ .advance = 1 };
}

/// One byte inside `$(...)` or `$((...))`, which count nested parentheses and, in a command
/// substitution, `case` keywords whose patterns end in an unmatched `)`.
fn parens(src: Bytes, i: u32, top: *Context, next: u8) Step {
    assert(src.len <= max_len);
    const c = src[i];
    if (top.kind == .paren and top.doc_nl != 0 and i == top.doc_nl) {
        const end = top.doc_end;
        top.doc_nl = 0;
        top.doc_end = 0;
        return .{ .advance = end - i };
    }
    const triple = i + 2 < src.len and src[i + 2] == '<';
    const doc = top.kind == .paren and !top.in_arith and c == '<' and next == '<';
    if (doc and !triple) return heredoc(src, i, top);
    if (top.kind == .paren) {
        if (!top.bare and c == '#' and (i == 0 or isMeta(src[i - 1]))) {
            const nl = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
            return .{ .advance = @intCast(nl - i) };
        }
        if (keywordAt(src, i, "case")) top.cases += 1;
        if (keywordAt(src, i, "esac") and top.cases > 0) top.cases -= 1;
    }
    if (c == '(') {
        top.count += 1;
        return .{ .advance = 1 };
    }
    if (c != ')') return .{ .advance = 1 };
    if (top.count > 0) {
        top.count -= 1;
        return .{ .advance = 1 };
    }
    if (top.kind == .arith and next == ')') return .{ .pop = 2 };
    if (top.kind == .arith) {
        // A `)` that `)` does not follow makes `$((` a command substitution of a subshell, as
        // bash's parse_arith_cmd falls back to one, which bash parses again from its start.
        const from = top.start;
        top.* = .{ .kind = .paren, .count = 1, .bare = top.bare };
        return .{ .jump = from };
    }
    if (top.cases > 0) return .{ .advance = 1 };
    return .{ .pop = 1 };
}

/// Steps over a here-document operator and its delimiter inside a command substitution,
/// and finds where its body ends, so quotes in the body do not open constructs.
fn heredoc(src: Bytes, i: u32, top: *Context) Step {
    assert(src[i] == '<');
    var j = i + 2;
    const strip = j < src.len and src[j] == '-';
    if (strip) j += 1;
    while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
    assert(j <= src.len);
    const word_start = j;
    while (j < src.len and !isMeta(src[j])) {
        if (src[j] == '\'' or src[j] == '"') {
            const end = std.mem.findScalarPos(u8, src, j + 1, src[j]);
            j = @intCast(end orelse return .{ .advance = 2 });
        }
        j += 1;
    }
    if (j == word_start) return .{ .advance = 2 };
    var buf: [256]u8 = undefined;
    const delim = plainWord(&buf, src[word_start..j]) orelse return .{ .advance = j - i };
    const nl = std.mem.findScalarPos(u8, src, j, '\n') orelse return .{ .advance = j - i };
    var k: u32 = if (top.doc_end != 0) top.doc_end else @intCast(nl + 1);
    var found = false;
    while (k < src.len and !found) {
        const line_end: u32 = @intCast(std.mem.findScalarPos(u8, src, k, '\n') orelse src.len);
        var line = src[k..line_end];
        if (strip) line = std.mem.trimStart(u8, line, "\t");
        k = @min(line_end + 1, @as(u32, @intCast(src.len)));
        found = std.mem.eql(u8, line, delim);
    }
    // Without its delimiter line, the operator is not a here-document the scan can skip.
    if (!found) return .{ .advance = j - i };
    if (top.doc_nl == 0) top.doc_nl = @intCast(nl);
    top.doc_end = k;
    assert(top.doc_end > top.doc_nl);
    return .{ .advance = j - i };
}

/// A here-document that a command substitution opens, with its body after the line the
/// substitution ends on: the substitution's `)`, the newline after the operator, and the
/// end of the body's delimiter line.
const Move = struct { at: u32, nl: u32, end: u32 };

/// Finds a `$` that a backslash-newline follows outside single quotes in a word.
fn dollarBreak(word: Bytes) ?u32 {
    assert(word.len <= max_len);
    var dq = false;
    var i: u32 = 0;
    while (i + 2 < word.len) {
        assert(i < word.len);
        const c = word[i];
        if (c == '$' and word[i + 1] == '\\' and word[i + 2] == '\n') return i;
        if (c == '\\') {
            i += 2;
        } else if (c == '\'' and !dq) {
            const q = std.mem.findScalarPos(u8, word, i + 1, '\'') orelse return null;
            i = @intCast(q + 1);
        } else {
            if (c == '"') dq = !dq;
            i += 1;
        }
    }
    return null;
}

/// Finds the first here-document in the word `src[start..end]` whose command substitution
/// closes before the body, as bash reads `$(cat <<EOF)` with the body on the next lines.
fn strandedDoc(src: Bytes, start: u32, end: u32) ?Move {
    assert(start <= end);
    assert(end <= src.len);
    // The here-document's operator precedes the substitution's `)`, inside the word.
    if (std.mem.find(u8, src[start..end], "<<") == null) return null;
    // Safe builds fill the 5 KB stack on every call. Every slot is written before it is read.
    var stack: [max_depth]Context = undefined;
    var depth: u32 = 0;
    var i = start;
    while (i < src.len and (depth > 0 or i < end)) {
        if (depth == 0) {
            if (src[i] == '\\') {
                i += 2;
                continue;
            }
            const o = opener(src, i, false);
            stack[0] = o.ctx orelse {
                i += @max(o.len, 1);
                continue;
            };
            depth = 1;
            i += o.len;
            continue;
        }
        const top = &stack[depth - 1];
        switch (stepIn(src, i, top)) {
            .pop => |n| {
                if (top.kind == .paren and top.doc_nl > i) {
                    return .{ .at = i, .nl = top.doc_nl, .end = top.doc_end };
                }
                depth -= 1;
                i += n;
            },
            .advance => |n| i += n,
            .jump => |n| i = n,
            .push => |p| {
                if (depth == max_depth) return null;
                stack[depth] = p.ctx;
                depth += 1;
                i += p.len;
            },
        }
    }
    return null;
}

/// A here-document delimiter without its quotes and backslashes. Returns null when it does
/// not fit the buffer.
fn plainWord(buf: *[256]u8, raw: Bytes) ?Bytes {
    assert(raw.len <= max_len);
    var n: u32 = 0;
    var quote: u8 = 0;
    for (raw, 0..) |c, k| {
        if (quote != 0 and c == quote) {
            quote = 0;
            continue;
        }
        if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
            continue;
        }
        if (c == '\\' and quote != '\'' and (k == 0 or raw[k - 1] != '\\')) continue;
        if (n == buf.len) return null;
        assert(n != buf.len);
        buf[n] = c;
        n += 1;
    }
    assert(n <= raw.len);
    return buf[0..n];
}

/// Returns the index past the construct opening at `src[i]`: a quote, an escape or a
/// substitution, or `i + 1` for a plain byte.
pub fn skipOne(src: Bytes, i: u32, in_dquote: bool) Error!u32 {
    assert(src.len <= max_len);
    assert(i < src.len);
    if (src[i] == '\\') return @min(i + 2, @as(u32, @intCast(src.len)));
    const o = opener(src, i, in_dquote);
    const ctx = o.ctx orelse return i + @max(o.len, 1);
    if (ctx.kind == .list) return close(src, i, ctx, o.len) catch i + 1;
    return close(src, i, ctx, o.len);
}

/// Returns the index past a balanced `(...)` that opens at `src[i]`, scanning quotes and
/// substitutions inside it.
/// Where operator `text` ends when it starts at `start`, with any backslash-newline between
/// its characters removed, as bash's shell_getc joins lines before it reads a token.
fn opEnd(src: Bytes, start: u32, text: Bytes) ?u32 {
    assert(text.len > 0);
    assert(start <= src.len);
    var i = start;
    for (text, 0..) |c, k| {
        while (k > 0 and i + 1 < src.len and src[i] == '\\' and src[i + 1] == '\n') i += 2;
        if (i >= src.len or src[i] != c) return null;
        i += 1;
    }
    return i;
}

/// The most command substitutions one word's check holds at once.
const max_subs = 64;

/// Appends the texts of the command substitutions in `raw` to `out` from `n`, skipping
/// quotes, escapes and arithmetic. Returns the new count, which stops at the buffer's end.
fn subsOf(raw: Bytes, out: *[max_subs]Bytes, n0: u32) u32 {
    assert(raw.len <= max_len);
    assert(n0 <= max_subs);
    var n = n0;
    var dq = false;
    var i: u32 = 0;
    while (i < raw.len and n < max_subs) {
        const c = raw[i];
        if (c == '\\') {
            i += 2;
        } else if (c == '\'' and !dq) {
            i = @intCast(std.mem.findScalarPos(u8, raw, i + 1, '\'') orelse raw.len);
            i += 1;
        } else if (c == '"') {
            dq = !dq;
            i += 1;
        } else if (c == '$' and i + 2 < raw.len and raw[i + 1] == '(' and raw[i + 2] != '(') {
            const end = balanced(raw, i + 1) catch return n;
            out[n] = raw[i + 2 .. end - 1];
            n += 1;
            i = end;
        } else i += 1;
    }
    assert(n >= n0);
    return n;
}

pub fn balanced(src: Bytes, i: u32) Error!u32 {
    assert(src.len <= max_len);
    assert(src[i] == '(');
    var ctx: Context = .{ .kind = .paren };
    ctx.count = 0;
    return close(src, i, ctx, 1);
}

/// Returns the index past the `)` that closes the extended pattern opened at `src[i]`.
fn patternEnd(src: Bytes, i: u32) Error!u32 {
    assert(src.len <= max_len);
    assert(src[i] == '(');
    const ctx: Context = .{ .kind = .paren, .bare = true };
    return close(src, i, ctx, 1);
}

pub const Tag = enum {
    word,
    newline,
    eof,
    semi,
    amp,
    and_if,
    or_if,
    pipe,
    pipe_amp,
    dsemi,
    semi_amp,
    dsemi_amp,
    lparen,
    rparen,
    redirect,
};

pub const Token = struct {
    tag: Tag,
    text: Bytes,
    line: u32,
    start: u32 = 0,
    op: RedirectOp = .read,
    fd: ?u32 = null,
    fd_var: ?Bytes = null,
    strip: bool = false,
};

const operators = [_]struct { text: Bytes, tag: Tag, op: RedirectOp = .read, strip: bool = false }{
    .{ .text = "&>>", .tag = .redirect, .op = .both_append },
    .{ .text = "<<<", .tag = .redirect, .op = .herestring },
    .{ .text = "<<-", .tag = .redirect, .op = .heredoc, .strip = true },
    .{ .text = ";;&", .tag = .dsemi_amp },
    .{ .text = "&&", .tag = .and_if },
    .{ .text = "||", .tag = .or_if },
    .{ .text = "|&", .tag = .pipe_amp },
    .{ .text = ";;", .tag = .dsemi },
    .{ .text = ";&", .tag = .semi_amp },
    .{ .text = "&>", .tag = .redirect, .op = .both },
    .{ .text = "<<", .tag = .redirect, .op = .heredoc },
    .{ .text = ">>", .tag = .redirect, .op = .append },
    .{ .text = ">|", .tag = .redirect, .op = .clobber },
    .{ .text = "<>", .tag = .redirect, .op = .read_write },
    .{ .text = "<&", .tag = .redirect, .op = .dup_in },
    .{ .text = ">&", .tag = .redirect, .op = .dup_out },
    .{ .text = "<", .tag = .redirect, .op = .read },
    .{ .text = ">", .tag = .redirect, .op = .write },
    .{ .text = ";", .tag = .semi },
    .{ .text = "&", .tag = .amp },
    .{ .text = "|", .tag = .pipe },
    .{ .text = "(", .tag = .lparen },
    .{ .text = ")", .tag = .rparen },
};

/// Splits source into tokens and reads here-document bodies at each newline.
pub const Lexer = struct {
    src: Bytes,
    i: u32 = 0,
    line: u32 = 1,
    /// What each newline adds to `line`: 0 keeps a job's printed text on its first line.
    step: u32 = 1,
    arena: Allocator,
    /// Here-documents whose bodies start after the next newline, in order.
    pending: std.ArrayList(*Heredoc) = .empty,
    /// After a word ran to the end of input inside a quote or substitution, the byte that
    /// would close it and the line where the input ended.
    unclosed: u8 = 0,
    unclosed_line: u32 = 0,
    /// The next word may assign, so `name[` reads to its `]` with blanks inside, as bash's
    /// read_token_word does where assignment_acceptable holds.
    assign_ok: bool = false,
    /// The next word may be `NAME=(...)`: where it may assign, or as an argument of a
    /// declaration builtin, as bash's parser sets PST_ASSIGNOK.
    array_ok: bool = false,
    /// `@(...)` and the other extended patterns are words, as `shopt -s extglob` makes them.
    extglob: bool = true,

    fn blank(self: *Lexer) void {
        assert(self.i <= self.src.len);
        const n: u32 = @intCast(self.src.len);
        while (self.i < n) {
            const c = self.src[self.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.i += 1;
            } else if (c == '\\' and self.i + 1 < n and self.src[self.i + 1] == '\n') {
                self.i += 2;
                self.line += self.step;
            } else if (c == '#') {
                self.i = @intCast(std.mem.findScalarPos(u8, self.src, self.i, '\n') orelse n);
            } else break;
        }
        assert(self.i <= n);
    }

    /// Returns the next token. A newline token follows the bodies of pending here-documents.
    pub fn next(self: *Lexer) Error!Token {
        assert(self.i <= self.src.len);
        assert(self.line > 0);
        self.blank();
        const start = self.i;
        const line = self.line;
        var tok = try self.scan(start, line);
        tok.start = start;
        return tok;
    }

    fn scan(self: *Lexer, start: u32, line: u32) Error!Token {
        assert(self.i <= self.src.len);
        if (start >= self.src.len) return .{ .tag = .eof, .text = "", .line = line };
        if (self.src[start] == '\n') {
            self.i += 1;
            self.line += self.step;
            try self.bodies();
            return .{ .tag = .newline, .text = "\n", .line = line };
        }
        if (try self.redirectPrefix()) |tok| return tok;
        // Every operator starts with one of these bytes, so a word skips the table.
        const first = self.src[start];
        const operator = std.mem.findScalar(u8, "&<>;|()", first) != null;
        if (operator) for (operators) |o| {
            if (o.text[0] != first) continue;
            const end = opEnd(self.src, start, o.text) orelse continue;
            if (o.tag == .redirect and (o.op == .read or o.op == .write) and self.process()) break;
            self.countLines(start, end);
            self.i = end;
            return .{ .tag = o.tag, .text = o.text, .line = line, .op = o.op, .strip = o.strip };
        };
        var end = try self.wordEnd(start);
        var moves: u32 = 0;
        while (moves < max_depth) : (moves += 1) {
            const m = strandedDoc(self.src, start, end) orelse break;
            try self.moveDoc(m);
            end = try self.wordEnd(start);
        }
        // bash's shell_getc drops a backslash-newline before the word reads it, so `$` and
        // the `(` or `{` on the next line open one expansion.
        var joined: u32 = 0;
        while (joined < max_depth) : (joined += 1) {
            const at = start + (dollarBreak(self.src[start..end]) orelse break);
            const src = self.src;
            self.src = try std.mem.concat(self.arena, u8, &.{ src[0 .. at + 1], src[at + 3 ..] });
            end = try self.wordEnd(start);
        }
        self.countLines(start, end);
        self.line += self.step * joined;
        self.i = end;
        assert(end > start);
        return .{ .tag = .word, .text = self.src[start..end], .line = line };
    }

    /// Moves a here-document body from the lines after a command substitution into it,
    /// before its `)`, so the substitution's own parse reads the body.
    fn moveDoc(self: *Lexer, m: Move) Error!void {
        assert(m.at < m.nl);
        assert(m.nl < m.end);
        const src = self.src;
        const body = src[m.nl + 1 .. m.end];
        const nl: Bytes = if (body.len > 0 and body[body.len - 1] == '\n') "" else "\n";
        self.src = try std.mem.concat(self.arena, u8, &.{
            src[0..m.at], "\n", body, nl, src[m.at .. m.nl + 1], src[m.end..],
        });
        assert(self.src.len >= src.len);
    }

    /// `<(` and `>(` start a process substitution word.
    fn process(self: *Lexer) bool {
        assert(self.i <= self.src.len);
        assert(self.line > 0);
        const i = self.i;
        return i + 1 < self.src.len and self.src[i + 1] == '(';
    }

    fn countLines(self: *Lexer, start: u32, end: u32) void {
        assert(self.i <= self.src.len);
        assert(start <= end);
        const lines: u32 = @intCast(std.mem.countScalar(u8, self.src[start..end], '\n'));
        self.line += self.step * lines;
    }

    /// Reads `N>` or `{name}>` as one redirection token with its descriptor.
    fn redirectPrefix(self: *Lexer) Error!?Token {
        assert(self.i <= self.src.len);
        const src = self.src;
        var j = self.i;
        var fd_var: ?Bytes = null;
        if (src[j] == '{') {
            const close_at = std.mem.findScalarPos(u8, src, j, '}') orelse return null;
            if (!isName(src[j + 1 .. close_at])) return null;
            fd_var = src[j + 1 .. close_at];
            j = @intCast(close_at + 1);
        } else {
            while (j < src.len and std.ascii.isDigit(src[j])) j += 1;
            assert(j <= src.len);
            if (j == self.i) return null;
        }
        if (j >= src.len or (src[j] != '<' and src[j] != '>')) return null;
        if (j + 1 < src.len and src[j + 1] == '(') return null;
        const digits = src[self.i..j];
        // Digits past bash's int range are a word, not a descriptor (parse.y, read_token).
        const fd: ?u32 = if (fd_var != null) null else std.fmt.parseInt(u31, digits, 10) catch
            return null;
        const saved = self.i;
        self.i = j;
        var tok = try self.next();
        assert(tok.tag == .redirect);
        if (tok.op == .both or tok.op == .both_append) {
            self.i = saved;
            return null;
        }
        tok.fd_var = fd_var;
        if (fd) |n| tok.fd = n;
        tok.text = src[saved..self.i];
        return tok;
    }

    /// Returns the end of a word at `start`: unquoted metacharacters end it, except the
    /// parenthesis of an array value, an extended pattern or a process substitution.
    pub fn wordEnd(self: *Lexer, start: u32) Error!u32 {
        assert(self.i <= self.src.len);
        assert(self.line > 0);
        const src = self.src;
        var i = start;
        while (i < src.len) {
            // A byte that opens nothing and ends nothing is one step.
            while (i < src.len and word_plain[src[i]]) i += 1;
            if (i >= src.len) break;
            const c = src[i];
            const ext = self.extglob and i > start;
            if (c == '(' and ext and std.mem.findScalar(u8, "@!?*+", src[i - 1]) != null) {
                i = try patternEnd(src, i);
                continue;
            }
            if (c == '(' and self.array_ok and i > start and src[i - 1] == '=' and
                assignment(src[start..i]))
            {
                i = try balanced(src, i);
                continue;
            }
            if ((c == '<' or c == '>') and i == start and i + 1 < src.len and src[i + 1] == '(') {
                i = try balanced(src, i + 1);
                continue;
            }
            if (c == '[' and self.assign_ok and i > start and isName(src[start..i])) {
                i = try self.subscriptEnd(i);
                continue;
            }
            if (isMeta(c)) break;
            i = skipOne(src, i, false) catch |e| {
                if (e == error.Syntax) self.noteUnclosed(i);
                return e;
            };
        }
        return i;
    }

    /// Returns the index past the `]` that closes the subscript opened at `open`.
    fn subscriptEnd(self: *Lexer, open: u32) Error!u32 {
        assert(open < self.src.len);
        assert(self.src[open] == '[');
        const src = self.src;
        var depth: u32 = 0;
        var i = open;
        while (i < src.len) {
            if (src[i] == '[') depth += 1;
            if (src[i] == ']') {
                depth -= 1;
                if (depth == 0) return i + 1;
            }
            i = skipOne(src, i, false) catch |e| {
                if (e == error.Syntax) self.noteUnclosed(i);
                return e;
            };
        }
        self.unclosed = ']';
        const lines: u32 = @intCast(std.mem.countScalar(u8, src[self.i..], '\n'));
        self.unclosed_line = self.line + lines;
        return error.Syntax;
    }

    fn noteUnclosed(self: *Lexer, i: u32) void {
        assert(i < self.src.len);
        assert(self.line > 0);
        const o = opener(self.src, i, false);
        const ctx = o.ctx orelse return;
        self.unclosed = closerAtEnd(self.src, i, ctx, o.len);
        const lines: u32 = @intCast(std.mem.countScalar(u8, self.src[self.i..], '\n'));
        self.unclosed_line = self.line + lines;
    }

    fn bodies(self: *Lexer) Error!void {
        assert(self.i <= self.src.len);
        assert(self.line > 0);
        for (self.pending.items) |doc| {
            var body: std.ArrayList(u8) = .empty;
            while (self.i < self.src.len) {
                const line = try self.logicalLine(doc);
                if (std.mem.eql(u8, line, doc.delimiter)) break;
                try body.appendSlice(self.arena, line);
                assert(body.items.len >= line.len);
                if (self.i <= self.src.len and self.src[self.i - 1] == '\n')
                    try body.append(self.arena, '\n');
            }
            doc.body = body.items;
        }
        self.pending.clearRetainingCapacity();
    }

    /// Reads one line of a here-document body. An unquoted body joins a line that ends in
    /// an unescaped backslash with the next, and `<<-` strips tabs at the start of a line.
    fn logicalLine(self: *Lexer, doc: *const Heredoc) Error![]const u8 {
        assert(self.i <= self.src.len);
        var line: std.ArrayList(u8) = .empty;
        var first = true;
        while (self.i < self.src.len) {
            const nl = std.mem.findScalarPos(u8, self.src, self.i, '\n');
            const end: u32 = @intCast(nl orelse self.src.len);
            var text = self.src[self.i..end];
            if (doc.strip and first) text = std.mem.trimStart(u8, text, "\t");
            first = false;
            self.i = if (nl == null) end else end + 1;
            self.line += self.step;
            var slashes: u32 = 0;
            while (slashes < text.len and text[text.len - 1 - slashes] == '\\') slashes += 1;
            assert(slashes <= text.len);
            if (doc.quoted or slashes % 2 == 0 or nl == null) {
                try line.appendSlice(self.arena, text);
                return line.items;
            }
            try line.appendSlice(self.arena, text[0 .. text.len - 1]);
        }
        assert(self.i <= self.src.len);
        return line.items;
    }
};

/// Whether a word may hold an array value, as bash's parser allows: before the command
/// name, or after an assignment builtin, `eval` or `let` named as written (PST_ASSIGNOK).
fn compoundAllowed(before: []const Word, text: Bytes) bool {
    assert(text.len <= max_len);
    assert(before.len <= max_len);
    const open = std.mem.find(u8, text, "=(") orelse return true;
    if (!assignment(text[0 .. open + 1])) return true;
    for (before) |w| {
        const eq = std.mem.findScalar(u8, w.raw, '=') orelse w.raw.len;
        if (eq < w.raw.len and assignment(w.raw[0 .. eq + 1])) continue;
        return declaration_builtins.has(w.raw);
    }
    return true;
}

/// Whether the next word of a simple command is its command name for alias expansion: every
/// word so far assigns, and no redirection followed one, as bash's parser decides.
fn commandPosition(b: *const Block) bool {
    assert(b.building);
    assert(b.words.items.len <= max_len);
    if (b.redirect_after_word) return false;
    for (b.words.items) |w| {
        const eq = std.mem.findScalar(u8, w.raw, '=') orelse return false;
        if (!assignment(w.raw[0 .. eq + 1])) return false;
    }
    return true;
}

/// The fewest commands of a root list that `takeList` returns in its own buffer.
const give_min = 1024;

/// The builtins whose arguments bash's parser reads as assignments (PST_ASSIGNOK).
const declaration_builtins = name_map.Map(void, .{
    .{"alias"}, .{"declare"}, .{"eval"},     .{"export"},
    .{"let"},   .{"local"},   .{"readonly"}, .{"typeset"},
});

/// Whether the command that `b` builds names a declaration builtin first, whose arguments
/// may assign arrays.
fn declares(b: *const Block) bool {
    assert(b.words.items.len <= max_len);
    if (!b.building) return false;
    for (b.words.items) |w| {
        const eq = std.mem.findScalar(u8, w.raw, '=');
        if (eq) |k| if (assignment(w.raw[0 .. k + 1])) continue;
        return declaration_builtins.has(w.raw);
    }
    return false;
}

/// Reports whether `prefix` is `NAME=`, `NAME+=` or `NAME[...]=`.
/// Returns where an unquoted operator stands in the value of the compound assignment
/// `word`, which bash's parse_compound_assignment refuses, or null.
fn arrayOperator(word: Bytes, extglob: bool) ?u32 {
    assert(word.len <= max_len);
    const eq = std.mem.find(u8, word, "=(") orelse return null;
    if (!assignment(word[0 .. eq + 1]) or word[word.len - 1] != ')') return null;
    const end: u32 = @intCast(word.len - 1);
    var i: u32 = @intCast(eq + 2);
    while (i < end) {
        const c = word[i];
        const prev: u8 = word[i - 1];
        const blank = prev == ' ' or prev == '\t' or prev == '\n' or prev == '(';
        if (c == ' ' or c == '\t' or c == '\n') {
            i += 1;
        } else if (c == '#' and blank) {
            i = @intCast(std.mem.findScalarPos(u8, word, i, '\n') orelse end);
        } else if ((c == '<' or c == '>') and word[i + 1] == '(') {
            i = balanced(word, i + 1) catch return null;
        } else if (c == '(' and extglob and std.mem.findScalar(u8, "@!?*+", prev) != null) {
            i = balanced(word, i) catch return null;
        } else if (std.mem.findScalar(u8, "&;|<>()", c) != null) {
            return i;
        } else i = skipOne(word, i, false) catch return null;
    }
    assert(i >= end);
    return null;
}

pub fn assignment(prefix: Bytes) bool {
    assert(prefix.len <= max_len);
    if (prefix.len < 2 or prefix[prefix.len - 1] != '=') return false;
    var name = prefix[0 .. prefix.len - 1];
    if (name.len > 0 and name[name.len - 1] == '+') name = name[0 .. name.len - 1];
    if (name.len > 0 and name[name.len - 1] == ']') {
        const open = std.mem.findScalar(u8, name, '[') orelse return false;
        name = name[0..open];
    }
    return isName(name);
}

const BlockKind = enum {
    root,
    group,
    subshell,
    if_cond,
    if_body,
    else_body,
    loop_cond,
    loop_body,
    for_body,
    case_items,
    case_body,
    function,
};

/// One open construct of the parser, with the list it collects and its own clauses.
const Block = struct {
    kind: BlockKind,
    line: u32,
    /// The keyword or operator that opened the block, for errors at the end of input.
    opener: Bytes = "",
    list: std.ArrayList(Command) = .empty,
    /// A complete command that still accepts redirections and then a link.
    pending: ?Command = null,
    redirects: std.ArrayList(Redirect) = .empty,
    /// The words of a simple command under construction.
    words: std.ArrayList(Word) = .empty,
    building: bool = false,
    /// A redirection followed a word, so no later word is in command position.
    redirect_after_word: bool = false,
    /// A link operator waits for its right-hand command.
    need: bool = false,
    negate: bool = false,
    /// A `!` started the pipeline, even when a second one cancelled its negation.
    bang: bool = false,
    time: bool = false,
    time_posix: bool = false,
    coproc: ?Bytes = null,
    clauses: std.ArrayList(Clause) = .empty,
    cond: []const Command = &.{},
    until: bool = false,
    name: Bytes = "",
    for_words: ?[]const Word = null,
    arith: [3]Bytes = .{ "", "", "" },
    arith_for: bool = false,
    /// A `for` body in braces, which bash takes in place of `do` and `done`.
    brace: bool = false,
    select: bool = false,
    word: Word = .{ .raw = "", .line = 0 },
    items: std.ArrayList(CaseItem) = .empty,
    patterns: std.ArrayList(Word) = .empty,
    start: u32 = 0,
};

const Active = struct { name: Bytes, end: u32 };

/// Parses one complete command at a time from a source that stays alive with the tree.
pub const Parser = struct {
    lex: Lexer,
    arena: Allocator,
    blocks: std.ArrayList(Block) = .empty,
    peeked: ?Token = null,
    failure: Failure = .{},
    /// `shopt -s extglob` before this command: `@(...)` and friends are words.
    extglob: bool = true,
    /// The aliases to expand in command position, when `expand_aliases` is on.
    aliases: ?*const std.StringHashMapUnmanaged([]u8) = null,
    /// Aliases being expanded, with where their text ends, so none expands inside itself.
    active: std.ArrayList(Active) = .empty,
    /// The last alias ended in a blank, so the next word is checked too.
    alias_next: bool = false,
    /// Where the value of that alias ends, so only a word from there on is checked.
    alias_after: u32 = 0,
    /// A parser of a command substitution's text, which leaves nested ones to its caller.
    nested: bool = false,
    /// Where the open blocks grow their command lists, reset before each complete command.
    /// A closed list moves to `arena` at its exact size, so a long line of commands leaves
    /// no outgrown copies there. Without it the lists grow in `arena`.
    scratch: ?*Bump = null,
    /// Where the root block grows its list, which the next root block takes over, so a
    /// line of 100,000 commands grows one buffer instead of arena nodes. `release` frees it.
    gpa: ?Allocator = null,
    /// The root list's buffer in `gpa` between calls to `next`. The parser owns it here, so
    /// an owner that resets `arena`, and with it `blocks`, keeps it.
    root: std.ArrayList(Command) = .empty,
    /// Root buffers in `gpa` that `takeList` returned whole instead of copying, which
    /// `dropGiven` frees with the arena that holds the rest of their commands.
    given: std.ArrayList([]Command) = .empty,

    pub fn init(arena: Allocator, src: Bytes) Parser {
        assert(src.len <= max_len);
        return .{ .lex = .{ .src = src, .arena = arena }, .arena = arena };
    }

    fn take(p: *Parser) Error!Token {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        if (p.peeked) |t| {
            p.peeked = null;
            return t;
        }
        return p.lex.next();
    }

    fn peek(p: *Parser) Error!Token {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        if (p.peeked == null) p.peeked = try p.lex.next();
        return p.peeked.?;
    }

    fn top(p: *Parser) *Block {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.blocks.items.len > 0);
        return &p.blocks.items[p.blocks.items.len - 1];
    }

    fn fail(p: *Parser, tok: Token) Error {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        p.failure = .{ .token = tok.text, .line = tok.line, .eof = tok.tag == .eof };
        if (tok.tag == .newline) p.failure.token = "newline";
        if (tok.tag == .eof and p.blocks.items.len > 1) {
            const b = p.top();
            p.failure.opener = b.opener;
            p.failure.opened = b.line;
        }
        return error.Syntax;
    }

    /// Fails on the operator at `at` in the compound assignment `tok`.
    fn failArray(p: *Parser, tok: Token, at: u32) Error {
        assert(at < tok.text.len);
        assert(tok.line > 0);
        const rest = tok.text[at..];
        var len: u32 = 1;
        for (operators) |o| {
            const n: u32 = @intCast(o.text.len);
            if (std.mem.startsWith(u8, rest, o.text)) len = @max(len, n);
        }
        const line = tok.line + @as(u32, @intCast(std.mem.countScalar(u8, tok.text[0..at], '\n')));
        const e = p.fail(.{ .tag = .word, .text = rest[0..len], .line = line });
        p.failure.goes_on = true;
        return e;
    }

    /// The commands of block `b` in `arena`, which leaves the block's list empty.
    fn takeList(p: *Parser, b: *Block) Error![]const Command {
        assert(b.list.items.len <= max_len);
        if (p.scratch == null and p.gpa == null) return b.list.toOwnedSlice(p.arena);
        // A long root list leaves its buffer to the program instead of a copy of it.
        if (b.kind == .root and p.gpa != null and b.list.items.len >= give_min) {
            try p.given.append(p.arena, b.list.allocatedSlice());
            const whole = b.list.items;
            b.list = .empty;
            return whole;
        }
        const out = try copy(Command, p.arena, b.list.items);
        // The root block keeps its buffer, which `next` returns to `root`. Setting the length
        // skips the fill of every cleared command in safe builds.
        if (b.kind == .root and p.gpa != null) b.list.items.len = 0 else b.list = .empty;
        assert(out.len <= max_len);
        return out;
    }

    /// A copy of `items` in `arena`. Safe builds would fill the copy with 0xaa before the
    /// copy overwrites it, once per command for the root list.
    fn copy(comptime T: type, arena: Allocator, items: []const T) Error![]T {
        assert(items.len <= max_len);
        if (items.len == 0) return &.{};
        const raw = arena.rawAlloc(items.len * @sizeOf(T), .of(T), @returnAddress()) orelse
            return error.OutOfMemory;
        const out = @as([*]T, @ptrCast(@alignCast(raw)))[0..items.len];
        @memcpy(out, items);
        assert(out.len == items.len);
        return out;
    }

    /// Frees the root buffers that `takeList` returned whole. Their commands die with the
    /// arena, so its owner calls this before it resets the arena.
    pub fn dropGiven(p: *Parser) void {
        assert(p.given.items.len <= max_len);
        const gpa = p.gpa orelse return;
        for (p.given.items) |g| {
            gpa.rawFree(std.mem.sliceAsBytes(g), .of(Command), @returnAddress());
        }
        p.given = .empty;
        assert(p.given.items.len == 0);
    }

    /// Frees the root list's buffer in `gpa`.
    pub fn release(p: *Parser) void {
        assert(p.blocks.items.len <= max_len);
        const gpa = p.gpa orelse return;
        // A raw free skips the fill of the whole buffer in safe builds.
        const buf = p.root.allocatedSlice();
        if (buf.len > 0) gpa.rawFree(std.mem.sliceAsBytes(buf), .of(Command), @returnAddress());
        p.root = .empty;
        p.dropGiven();
        assert(p.root.capacity == 0);
    }

    /// Where the open blocks grow their lists: `scratch` when the parser has one.
    fn lists(p: *Parser) Allocator {
        assert(p.lex.i <= p.lex.src.len);
        return if (p.scratch) |sc| sc.allocator() else p.arena;
    }

    /// The words of block `b`'s simple command in `arena`. The block keeps its list's
    /// capacity in `scratch` for the next command.
    fn takeWords(p: *Parser, b: *Block) Error![]const Word {
        assert(b.words.items.len <= max_len);
        if (p.scratch == null) return b.words.toOwnedSlice(p.arena);
        const out = try copy(Word, p.arena, b.words.items);
        b.words.items.len = 0;
        assert(out.len <= max_len);
        return out;
    }

    /// Returns the next complete command list, or null at the end of input. On a syntax
    /// error, `failure` names the token.
    pub fn next(p: *Parser) Error!?[]const Command {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        // No block outlives a complete command, so its lists' memory is free again.
        if (p.scratch) |sc| sc.reset();
        var root = p.root;
        root.items.len = 0;
        p.root = .empty;
        p.blocks.clearRetainingCapacity();
        p.blocks.append(p.arena, .{ .kind = .root, .line = p.lex.line, .list = root }) catch |e| {
            p.root = root;
            return e;
        };
        // Every exit returns the root block's buffer, which may have grown, to `root`.
        defer if (p.gpa != null) {
            p.root = p.blocks.items[0].list;
            p.blocks.items[0].list = .empty;
        };
        const bound = p.lex.src.len * 4 + 16;
        for (0..bound) |_| {
            const b = p.top();
            p.lex.assign_ok = !b.building or commandPosition(b);
            p.lex.array_ok = p.lex.assign_ok or declares(b);
            p.lex.extglob = p.extglob;
            // The lexer's token goes to `handle` as its argument, without the copy that a
            // binding shared with the peeked path takes.
            const done = if (p.peeked) |t| blk: {
                p.peeked = null;
                break :blk try p.handle(t);
            } else try p.handle(try p.lex.next());
            if (done) |list| return list;
        }
        return error.Limit;
    }

    /// Checks and feeds one token of a complete command.
    fn handle(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        p.lex.assign_ok = false;
        p.lex.array_ok = false;
        if (tok.tag == .word and !p.nested) try p.checkSubs(tok);
        return p.feed(tok);
    }

    /// Parses each command substitution in a word, as bash's parse_comsub does when it
    /// reads the word. A substitution that ends early fails on its `)`, and one with a bad
    /// token names it "while looking for matching `)'".
    fn checkSubs(p: *Parser, tok: Token) Error!void {
        assert(tok.tag == .word);
        assert(!p.nested);
        // Only `$(` opens a substitution that `subsOf` reports.
        const text = tok.text;
        const has_sub = for (text[0..text.len -| 1], 1..) |c, k| {
            if (c == '$' and text[k] == '(') break true;
        } else false;
        if (!has_sub) return;
        // Safe builds fill the 1 KB buffer, only for a word with a substitution. Slots are read
        // only below `n`.
        var todo: [max_subs]Bytes = undefined;
        var n: u32 = subsOf(tok.text, &todo, 0);
        for (0..max_subs) |_| {
            if (n == 0) return;
            n -= 1;
            const inner = todo[n];
            // A here-document body may follow the substitution's line, out of this text. An
            // operator without a delimiter fails on the `)` after it.
            if (std.mem.find(u8, inner, "<<")) |at| {
                const rest = std.mem.trim(u8, inner[at + 2 ..], " \t-");
                if (rest.len > 0) continue;
            }
            var sub = Parser.init(p.arena, inner);
            sub.nested = true;
            sub.extglob = p.extglob;
            sub.aliases = p.aliases;
            for (0..inner.len + 2) |_| {
                const cmds = sub.next() catch |e| {
                    if (e != error.Syntax) return e;
                    p.failure = .{ .token = ")", .line = tok.line, .in_sub = !sub.failure.eof };
                    if (!sub.failure.eof) p.failure.token = sub.failure.token;
                    return error.Syntax;
                };
                if (cmds == null) break;
            }
            n = subsOf(inner, &todo, n);
        }
    }

    const Done = ?[]const Command;

    /// Feeds one token. Returns the finished list at a top-level newline or the end.
    fn feed(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        const b = p.top();
        if (b.building) {
            if (try p.simple(b, tok)) return null;
            try p.finishSimple(b);
        }
        if (p.top().pending != null) return p.after(tok);
        return p.start(tok);
    }

    /// Extends a simple command. Returns false when the token ends it.
    fn simple(p: *Parser, b: *Block, tok: Token) Error!bool {
        assert(p.lex.i <= p.lex.src.len);
        assert(b.building);
        switch (tok.tag) {
            .word => {
                // Only the word after the value of an alias that ends in a blank expands.
                if (p.alias_next and tok.start >= p.alias_after) {
                    p.alias_next = false;
                    if (try p.expandAlias(tok)) return true;
                }
                if (commandPosition(b) and try p.expandAlias(tok)) return true;
                if (!compoundAllowed(b.words.items, tok.text)) {
                    return p.fail(.{ .tag = .lparen, .text = "(", .line = tok.line });
                }
                if (arrayOperator(tok.text, p.extglob)) |at| return p.failArray(tok, at);
                try b.words.append(p.lists(), .{ .raw = tok.text, .line = tok.line });
                assert(b.words.items.len > 0);
                return true;
            },
            .redirect => {
                if (b.words.items.len > 0) b.redirect_after_word = true;
                try p.redirect(b, tok);
                return true;
            },
            .lparen => {
                if (b.words.items.len != 1 or b.redirects.items.len != 0) {
                    return p.fail(try p.peek());
                }
                const close_tok = try p.take();
                if (close_tok.tag != .rparen) return p.fail(close_tok);
                const name = b.words.items[0].raw;
                b.building = false;
                b.words.clearRetainingCapacity();
                try p.openFunction(name, tok.line);
                return true;
            },
            else => return false,
        }
    }

    fn redirect(p: *Parser, b: *Block, tok: Token) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(tok.tag == .redirect);
        const target = try p.take();
        if (target.tag != .word) return p.fail(target);
        var r: Redirect = .{
            .op = tok.op,
            .fd = tok.fd,
            .fd_var = tok.fd_var,
            .target = .{ .raw = target.text, .line = target.line },
        };
        if (tok.op == .heredoc) {
            const doc = try p.arena.create(Heredoc);
            const quoted = std.mem.findAny(u8, target.text, "'\"\\") != null;
            doc.* = .{
                .quoted = quoted,
                .strip = tok.strip,
                .delimiter = try unquote(p.arena, target.text),
            };
            try p.lex.pending.append(p.arena, doc);
            assert(p.lex.pending.items.len > 0);
            r.heredoc = doc;
        }
        try b.redirects.append(p.arena, r);
    }

    fn finishSimple(p: *Parser, b: *Block) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(b.building);
        b.building = false;
        b.redirect_after_word = false;
        const line = blk: {
            // bash makes the command at the line its first word ends on, past any newline
            // or here-document inside the word.
            if (b.words.items.len > 0) {
                const first = b.words.items[0];
                const inside: u32 = @intCast(std.mem.countScalar(u8, first.raw, '\n'));
                break :blk first.line + inside;
            }
            assert(b.words.items.len <= 0);
            if (b.redirects.items.len > 0) break :blk b.redirects.items[0].target.line;
            break :blk p.lex.line;
        };
        b.pending = .{
            .kind = .{ .simple = try p.takeWords(b) },
            .line = line,
            .negate = b.negate,
            .time = b.time,
            .time_posix = b.time_posix,
            .coproc = b.coproc,
        };
        b.negate = false;
        b.bang = false;
        b.time = false;
        b.time_posix = false;
        b.coproc = null;
    }

    /// Moves the pending command into the list with `link`.
    fn commit(p: *Parser, b: *Block, link: Link) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        var cmd = b.pending.?;
        b.pending = null;
        cmd.next = link;
        if (b.redirects.items.len > 0) {
            cmd.redirects = try std.mem.concat(
                p.arena,
                Redirect,
                &.{ cmd.redirects, b.redirects.items },
            );
        }
        b.redirects.clearRetainingCapacity();
        assert(b.redirects.items.len == 0);
        const into = if (b.kind == .root) p.gpa orelse p.lists() else p.lists();
        try b.list.append(into, cmd);
        b.need = link == .pipe or link == .pipe_both or link == .and_if or link == .or_if;
    }

    /// Handles a token after a complete command: redirections, links and separators.
    fn after(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        const b = p.top();
        assert(b.pending != null);
        if (tok.tag == .redirect) {
            try p.redirect(b, tok);
            return null;
        }
        if (b.kind == .function) {
            try p.closeFunction(tok.start);
            return p.after(tok);
        }
        switch (tok.tag) {
            .pipe => try p.commit(b, .pipe),
            .pipe_amp => try p.commit(b, .pipe_both),
            .and_if => try p.commit(b, .and_if),
            .or_if => try p.commit(b, .or_if),
            .semi => try p.commit(b, .seq),
            .amp => try p.commit(b, .background),
            .newline => {
                try p.commit(b, .seq);
                if (b.kind == .root) return try p.takeList(b);
            },
            // A closing reserved word may follow a compound command at once, as in
            // `if { true; } then`.
            .word => if (!isCloser(tok.text)) return p.fail(tok) else {
                try p.commit(b, .end);
                return p.start(tok);
            },
            // A command does not follow another without a separator, as in `(a)(b)`.
            .lparen => return p.fail(tok),
            else => {
                try p.commit(b, .end);
                return p.start(tok);
            },
        }
        return null;
    }

    fn reserved(tok: Token, word: Bytes) bool {
        assert(word.len <= max_len);
        return tok.tag == .word and std.mem.eql(u8, tok.text, word);
    }

    /// Handles a token where a command may start.
    fn start(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        const b = p.top();
        assert(b.pending == null);
        // `time` or `!` with no pipeline runs a null command, as bash's parser allows.
        const ends = switch (tok.tag) {
            .newline, .eof, .semi, .amp, .and_if, .or_if => true,
            else => false,
        };
        const lone = b.bang and tok.tag != .and_if and tok.tag != .or_if;
        if ((b.time or lone) and ends and !b.building) {
            b.building = true;
            try p.finishSimple(b);
            return p.after(tok);
        }
        switch (tok.tag) {
            .newline => {
                if (b.kind == .root and !b.need) return try p.takeList(b);
                return null;
            },
            .eof => {
                if (b.kind == .root and !b.need) {
                    if (b.list.items.len == 0) return @as(Done, null);
                    assert(b.list.items.len != 0);
                    return try p.takeList(b);
                }
                return p.fail(tok);
            },
            .word => return p.startWord(b, tok),
            .redirect => {
                b.building = true;
                try p.redirect(b, tok);
                return null;
            },
            .lparen => return p.openParen(b, tok),
            .rparen => return p.closeBlock(b, tok),
            .dsemi, .semi_amp, .dsemi_amp => return p.endItem(b, tok),
            else => return p.fail(tok),
        }
    }

    fn push(p: *Parser, kind: BlockKind, tok: Token) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        if (p.blocks.items.len >= max_depth) return error.Limit;
        try p.blocks.append(
            p.arena,
            .{ .kind = kind, .line = tok.line, .opener = tok.text, .start = tok.start },
        );
    }

    /// A word at the start of a command: a reserved word or the first word of a simple one.
    fn startWord(p: *Parser, b: *Block, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(tok.tag == .word);
        if (b.kind != .case_items and try p.expandAlias(tok)) return null;
        const t = tok.text;
        if (b.kind == .case_items) return p.casePattern(b, tok);
        // Most command words are no reserved word, so one lookup skips the checks below.
        if (!command_words.has(t)) {
            if (b.kind == .function and b.list.items.len == 0) return p.fail(tok);
            if (arrayOperator(t, p.extglob)) |at| return p.failArray(tok, at);
            b.building = true;
            try b.words.append(p.lists(), .{ .raw = t, .line = tok.line });
            return null;
        }
        if (std.mem.eql(u8, t, "!")) {
            // bash's grammar inverts the status once for each `!`.
            b.negate = !b.negate;
            b.bang = true;
            return null;
        }
        if (std.mem.eql(u8, t, "time")) {
            b.time = true;
            return null;
        }
        if (std.mem.eql(u8, t, "-p") and b.time and !b.time_posix and !b.building) {
            b.time_posix = true;
            return null;
        }
        if (std.mem.eql(u8, t, "coproc") and b.coproc == null) {
            b.coproc = try p.coprocName();
            return null;
        }
        if (isCloser(t)) return p.closeBlock(b, tok);
        if (b.kind == .function and b.list.items.len == 0 and !opens(t)) return p.fail(tok);
        if (std.mem.eql(u8, t, "{") or std.mem.eql(u8, t, "if")) {
            try p.push(if (t[0] == '{') .group else .if_cond, tok);
            return null;
        }
        if (std.mem.eql(u8, t, "while") or std.mem.eql(u8, t, "until")) {
            try p.push(.loop_cond, tok);
            p.top().until = t[0] == 'u';
            return null;
        }
        if (std.mem.eql(u8, t, "for") or std.mem.eql(u8, t, "select")) return p.openFor(tok);
        if (std.mem.eql(u8, t, "case")) return p.openCase(tok);
        if (std.mem.eql(u8, t, "function")) return p.openKeywordFunction(tok);
        if (std.mem.eql(u8, t, "[[")) return p.openCond(b, tok);
        if (arrayOperator(t, p.extglob)) |at| return p.failArray(tok, at);
        b.building = true;
        try b.words.append(p.lists(), .{ .raw = t, .line = tok.line });
        assert(b.words.items.len > 0);
        return null;
    }

    /// Reads the name after `coproc`: a name followed by a compound command. Otherwise the
    /// coprocess is `COPROC` and the tokens stay for the command.
    fn coprocName(p: *Parser) Error!Bytes {
        assert(p.lex.i <= p.lex.src.len);
        const save_i = p.lex.i;
        const save_line = p.lex.line;
        const save_peek = p.peeked;
        const first = try p.take();
        // Any word names the coprocess, and running it checks the name, as bash's grammar
        // takes `coproc WORD compound_command`.
        if (first.tag == .word and !opens(first.text) and !isCloser(first.text)) {
            const after_i = p.lex.i;
            const after_line = p.lex.line;
            const second = try p.take();
            const compound = second.tag == .lparen or (second.tag == .word and opens(second.text));
            if (compound and p.lex.pending.items.len == 0) {
                p.lex.i = after_i;
                p.lex.line = after_line;
                p.peeked = null;
                return first.text;
            }
        }
        p.lex.i = save_i;
        p.lex.line = save_line;
        p.peeked = save_peek;
        assert(p.lex.i <= p.lex.src.len);
        return "COPROC";
    }

    /// Replaces an alias name in command position with its value in the source, so the
    /// following tokens read the value. Returns false when the word is no alias.
    fn expandAlias(p: *Parser, tok: Token) Error!bool {
        assert(p.lex.i <= p.lex.src.len);
        const map = p.aliases orelse return false;
        const value = map.get(tok.text) orelse return false;
        for (p.active.items) |a| {
            if (tok.start < a.end and std.mem.eql(u8, a.name, tok.text)) return false;
        }
        if (p.active.items.len >= 64) return false;
        assert(p.active.items.len < 64);
        const src = p.lex.src;
        const end = tok.start + @as(u32, @intCast(tok.text.len));
        const new = try std.mem.concat(p.arena, u8, &.{ src[0..tok.start], value, src[end..] });
        const grow: i64 = @as(i64, @intCast(value.len)) - @as(i64, @intCast(tok.text.len));
        for (p.active.items) |*a| {
            if (a.end > tok.start) a.end = @intCast(@as(i64, a.end) + grow);
        }
        const value_end = tok.start + @as(u32, @intCast(value.len));
        try p.active.append(p.arena, .{ .name = tok.text, .end = value_end });
        p.lex.src = new;
        p.lex.i = tok.start;
        p.peeked = null;
        const last: u8 = if (value.len > 0) value[value.len - 1] else 0;
        if (p.alias_next and tok.start < p.alias_after) {
            // An alias inside the value of one that ends in a blank leaves that one pending.
            p.alias_after = @intCast(@as(i64, p.alias_after) + grow);
        } else {
            p.alias_next = last == ' ' or last == '\t';
            p.alias_after = value_end;
        }
        assert(new.len <= std.math.maxInt(u32));
        return true;
    }

    /// The words `startWord` treats apart from a simple command's first word.
    const command_words = name_map.Map(void, .{
        .{"!"},     .{"time"},  .{"-p"},  .{"coproc"}, .{"}"},    .{"then"},     .{"elif"},
        .{"else"},  .{"fi"},    .{"do"},  .{"done"},   .{"esac"}, .{"{"},        .{"if"},
        .{"while"}, .{"until"}, .{"for"}, .{"select"}, .{"case"}, .{"function"}, .{"[["},
    });

    fn opens(t: Bytes) bool {
        assert(t.len <= max_len);
        for ([_]Bytes{ "{", "if", "while", "until", "for", "select", "case", "[[" }) |w| {
            if (std.mem.eql(u8, t, w)) return true;
        }
        return false;
    }

    /// Closes the innermost block at a closing keyword or `)`.
    fn closeBlock(p: *Parser, b: *Block, tok: Token) Error!?Done {
        if (b.need) return p.fail(tok);
        const t = tok.text;
        const empty = b.list.items.len == 0;
        const list = try p.takeList(b);
        const k = b.kind;
        if (tok.tag == .rparen and k == .subshell and !empty) return p.emit(
            .{ .subshell = list },
            b.line,
        );
        if (std.mem.eql(u8, t, "}") and k == .group and !empty) return p.emit(
            .{ .group = list },
            b.line,
        );
        if (std.mem.eql(u8, t, "then") and k == .if_cond and !empty) {
            b.cond = list;
            b.kind = .if_body;
            return null;
        }
        if ((std.mem.eql(
            u8,
            t,
            "elif",
        ) or std.mem.eql(u8, t, "else") or std.mem.eql(u8, t, "fi")) and k == .if_body and !empty) {
            try b.clauses.append(p.arena, .{ .cond = b.cond, .body = list });
            assert(b.clauses.items.len > 0);
            if (t[0] == 'f') return p.emit(
                .{ .@"if" = try p.box(If, .{ .clauses = b.clauses.items, .otherwise = null }) },
                b.line,
            );
            b.kind = if (t[2] == 'i') .if_cond else .else_body;
            return null;
        }
        if (std.mem.eql(u8, t, "fi") and k == .else_body and !empty) {
            const fields: If = .{ .clauses = b.clauses.items, .otherwise = list };
            const kind: Kind = .{ .@"if" = try p.box(If, fields) };
            return p.emit(kind, b.line);
        }
        if (std.mem.eql(u8, t, "do") and k == .loop_cond and !empty) {
            b.cond = list;
            b.kind = .loop_body;
            return null;
        }
        if (std.mem.eql(u8, t, "done") and k == .loop_body and !empty) {
            const fields: Loop = .{ .until = b.until, .cond = b.cond, .body = list };
            const kind: Kind = .{ .loop = try p.box(Loop, fields) };
            return p.emit(kind, b.line);
        }
        const end: Bytes = if (b.brace) "}" else "done";
        if (std.mem.eql(u8, t, end) and k == .for_body and !empty) return p.emitFor(b, list);
        if (std.mem.eql(u8, t, "esac") and k == .case_body) {
            // The last item, without `;;`, belongs to the case's list of items.
            const blocks = p.blocks.items;
            assert(blocks.len >= 2);
            const items = &blocks[blocks.len - 2];
            assert(items.kind == .case_items);
            try items.items.append(
                p.arena,
                .{ .patterns = b.patterns.items, .body = list, .next = .stop },
            );
            return p.closeCase();
        }
        if (std.mem.eql(u8, t, "esac") and k == .case_items) return p.closeCase();
        return p.fail(tok);
    }

    fn isCloser(t: Bytes) bool {
        assert(t.len <= max_len);
        for ([_]Bytes{ "}", "then", "elif", "else", "fi", "do", "done", "esac" }) |w| {
            if (std.mem.eql(u8, t, w)) return true;
        }
        return false;
    }

    fn emitFor(p: *Parser, b: *Block, list: []const Command) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(list.len <= max_len);
        if (b.arith_for) {
            return p.emit(
                .{
                    .arith_for = try p.box(ArithFor, .{
                        .init = b.arith[0],
                        .cond = b.arith[1],
                        .step = b.arith[2],
                        .body = list,
                    }),
                },
                b.line,
            );
        }
        return p.emit(
            .{
                .@"for" = try p.box(For, .{
                    .name = b.name,
                    .words = b.for_words,
                    .body = list,
                    .select = b.select,
                }),
            },
            b.line,
        );
    }

    /// Pops the innermost block and leaves `kind` pending in its parent.
    /// A compound kind's fields in `arena`.
    fn box(p: *Parser, comptime T: type, value: T) Error!*const T {
        assert(p.blocks.items.len > 1);
        const out = try p.arena.create(T);
        out.* = value;
        return out;
    }

    fn emit(p: *Parser, kind: Kind, line: u32) Error!?Done {
        assert(p.blocks.items.len > 1);
        _ = p.blocks.pop();
        const parent = p.top();
        assert(parent.pending == null);
        parent.pending = .{
            .kind = kind,
            .line = line,
            .negate = parent.negate,
            .time = parent.time,
            .time_posix = parent.time_posix,
            .coproc = parent.coproc,
        };
        parent.negate = false;
        parent.bang = false;
        parent.time = false;
        parent.time_posix = false;
        parent.coproc = null;
        return null;
    }

    fn closeCase(p: *Parser) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        var b = p.top();
        if (b.kind == .case_body) {
            _ = p.blocks.pop();
            b = p.top();
        }
        assert(b.kind == .case_items);
        const fields: Case = .{ .word = b.word, .items = b.items.items };
        return p.emit(.{ .case = try p.box(Case, fields) }, b.line);
    }

    fn endItem(p: *Parser, b: *Block, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        if (b.kind != .case_body or b.need) return p.fail(tok);
        const link: @FieldType(CaseItem, "next") = switch (tok.tag) {
            .dsemi => .stop,
            .semi_amp => .fall,
            else => .retest,
        };
        const body = try p.takeList(b);
        const patterns = b.patterns.items;
        _ = p.blocks.pop();
        const items = p.top();
        assert(items.kind == .case_items);
        try items.items.append(p.arena, .{ .patterns = patterns, .body = body, .next = link });
        return null;
    }

    fn casePattern(p: *Parser, b: *Block, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(b.kind == .case_items);
        if (std.mem.eql(u8, tok.text, "esac")) return p.closeCase();
        var patterns: std.ArrayList(Word) = .empty;
        try patterns.append(p.arena, .{ .raw = tok.text, .line = tok.line });
        assert(patterns.items.len > 0);
        for (0..p.lex.src.len + 1) |_| {
            const t = try p.take();
            if (t.tag == .rparen) break;
            if (t.tag != .pipe) return p.fail(t);
            const w = try p.take();
            if (w.tag != .word) return p.fail(w);
            try patterns.append(p.arena, .{ .raw = w.text, .line = w.line });
        }
        try p.push(.case_body, tok);
        p.top().patterns = patterns;
        return null;
    }

    fn openCase(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        const word = try p.take();
        if (word.tag != .word) return p.fail(word);
        var t = try p.take();
        while (t.tag == .newline) t = try p.take();
        if (!reserved(t, "in")) return p.fail(t);
        try p.push(.case_items, tok);
        p.top().word = .{ .raw = word.text, .line = word.line };
        return null;
    }

    fn openParen(p: *Parser, b: *Block, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        if (b.kind == .case_items) return null;
        const src = p.lex.src;
        // A backslash-newline may stand between the two parentheses, and inside.
        if (opEnd(src, tok.start, "((")) |past| {
            const second = past - 1;
            // One that closes with `) )` instead of `))` is a nested subshell, as bash's
            // parse_arith_cmd falls back to one.
            const arith: Context = .{ .kind = .arith, .start = second + 1 };
            const end = close(src, second - 1, arith, 2) catch past;
            if (end > past and src[end - 2] == ')') {
                p.lex.countLines(p.lex.i, end);
                p.lex.i = end;
                const raw = src[second + 1 .. end - 2];
                const text = try std.mem.replaceOwned(u8, p.arena, raw, "\\\n", "");
                b.pending = .{
                    .kind = .{ .arith = text },
                    .line = tok.line,
                    .negate = b.negate,
                    .time = b.time,
                    .time_posix = b.time_posix,
                    .coproc = b.coproc,
                };
                b.negate = false;
                b.bang = false;
                b.time = false;
                b.time_posix = false;
                b.coproc = null;
                return null;
            }
        }
        try p.push(.subshell, tok);
        return null;
    }

    /// Takes the next token of a `for` clause. A word after the value of an alias that ends
    /// in a blank expands, as bash's alias expansion checks every such word.
    fn takeAliased(p: *Parser) Error!Token {
        assert(p.lex.i <= p.lex.src.len);
        var tok = try p.take();
        // The first word of an alias's value stands where the alias did, so it expands too.
        var again = false;
        var n: u32 = 0;
        while (n < 64) : (n += 1) {
            const blank = p.alias_next and tok.start >= p.alias_after;
            if (tok.tag != .word or !(blank or again)) return tok;
            if (blank) p.alias_next = false;
            if (!try p.expandAlias(tok)) return tok;
            again = true;
            tok = try p.take();
        }
        assert(n == 64);
        return tok;
    }

    /// Reads `for NAME [in WORDS]` or `for ((A; B; C))` up to `do`, then opens the body.
    fn openFor(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        const name = try p.takeAliased();
        var b: Block = .{
            .kind = .for_body,
            .line = tok.line,
            .opener = tok.text,
            .select = tok.text[0] == 's',
        };
        if (name.tag == .lparen and !b.select) {
            const src = p.lex.src;
            const arith: Context = .{ .kind = .arith, .start = name.start + 2 };
            const end = close(src, name.start, arith, 2) catch return p.fail(name);
            p.lex.countLines(p.lex.i, end);
            p.lex.i = end;
            b.arith_for = true;
            var parts = std.mem.splitScalar(u8, src[name.start + 2 .. end - 2], ';');
            for (&b.arith) |*part| part.* = parts.next() orelse return p.fail(name);
            if (parts.next() != null) return p.fail(name);
        } else {
            // bash's execute_for_command checks the name when the loop runs, not here.
            if (name.tag != .word) return p.fail(name);
            b.name = name.text;
        }
        var t = try p.takeAliased();
        while (t.tag == .newline) t = try p.take();
        if (!b.arith_for and reserved(t, "in")) {
            var words: std.ArrayList(Word) = .empty;
            t = try p.takeAliased();
            while (t.tag == .word) : (t = try p.takeAliased()) {
                try words.append(p.arena, .{ .raw = t.text, .line = t.line });
                assert(words.items.len > 0);
            }
            if (t.tag != .semi and t.tag != .newline) return p.fail(t);
            b.for_words = words.items;
            t = try p.take();
        } else if (t.tag == .semi) t = try p.take();
        while (t.tag == .newline) t = try p.take();
        b.brace = reserved(t, "{");
        if (!b.brace and !reserved(t, "do")) return p.fail(t);
        if (p.blocks.items.len >= max_depth) return error.Limit;
        try p.blocks.append(p.arena, b);
        return null;
    }

    fn openKeywordFunction(p: *Parser, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        const name = try p.take();
        if (name.tag != .word) return p.fail(name);
        if ((try p.peek()).tag == .lparen) {
            _ = try p.take();
            const r = try p.take();
            if (r.tag != .rparen) return p.fail(r);
        }
        try p.openFunction(name.text, tok.line);
        return null;
    }

    fn openFunction(p: *Parser, name: Bytes, line: u32) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(name.len <= max_len);
        if (p.blocks.items.len >= max_depth) return error.Limit;
        const begin_at = if (p.peeked) |t| t.start else p.lex.i;
        try p.blocks.append(
            p.arena,
            .{ .kind = .function, .line = line, .name = name, .start = begin_at },
        );
    }

    /// Ends a function definition after its body and the body's redirections, before the
    /// token at `end`, which may be a case item's `;;`.
    fn closeFunction(p: *Parser, end: u32) Error!void {
        assert(p.lex.i <= p.lex.src.len);
        assert(end <= p.lex.i);
        const b = p.top();
        assert(b.kind == .function);
        try p.commit(b, .end);
        const body = try p.arena.create(Command);
        body.* = b.list.items[0];
        assert(end >= b.start);
        const source = std.mem.trim(u8, p.lex.src[b.start..end], " \t\n");
        _ = try p.emit(
            .{ .function = try p.box(
                Function,
                .{ .name = b.name, .body = body, .source = source },
            ) },
            b.line,
        );
    }

    /// Reads the tokens of `[[ ... ]]` up to the closing `]]`.
    fn openCond(p: *Parser, b: *Block, tok: Token) Error!?Done {
        assert(p.lex.i <= p.lex.src.len);
        assert(p.lex.line > 0);
        var out: std.ArrayList(CondToken) = .empty;
        var breaks: std.ArrayList(bool) = .empty;
        const lex = &p.lex;
        const src = lex.src;
        var regex = false;
        for (0..src.len + 1) |_| {
            lex.blank();
            const before = lex.i;
            while (lex.i < src.len and src[lex.i] == '\n') : (lex.line += lex.step) lex.i += 1;
            const newline = lex.i > before;
            lex.blank();
            const i = lex.i;
            if (i >= src.len) return p.fail(.{ .tag = .eof, .text = "", .line = lex.line });
            if (keywordAt(src, i, "]]")) {
                if (badCond(out.items, breaks.items, newline)) |at| {
                    const text = if (at < out.items.len) out.items[at].word.raw else "]]";
                    return p.fail(.{ .tag = .word, .text = text, .line = lex.line });
                }
                lex.i += 2;
                b.pending = .{
                    .kind = .{ .cond = out.items },
                    .line = tok.line,
                    .negate = b.negate,
                    .time = b.time,
                    .time_posix = b.time_posix,
                    .coproc = b.coproc,
                };
                b.negate = false;
                b.bang = false;
                b.time = false;
                b.time_posix = false;
                b.coproc = null;
                return null;
            }
            // The right side of `==`, `=` or `!=` is a pattern, whose `!(` is a word.
            const n = out.items.len;
            const last: Bytes = if (n > 0) out.items[n - 1].word.raw else "";
            const pattern = std.mem.eql(u8, last, "==") or std.mem.eql(u8, last, "=") or
                std.mem.eql(u8, last, "!=");
            const end = try condEnd(src, i, regex, lex.extglob or pattern);
            if (regex and std.mem.findScalar(u8, ";&<>", src[i]) != null) {
                return p.fail(.{ .tag = .word, .text = src[i..end], .line = lex.line });
            }
            const op = for ([_]Bytes{ "&&", "||", "(", ")", "!" }) |o| {
                if (std.mem.eql(u8, src[i..end], o)) break true;
            } else false;
            const word: Word = .{ .raw = src[i..end], .line = lex.line };
            lex.countLines(i, end);
            lex.i = end;
            regex = !op and std.mem.eql(u8, word.raw, "=~");
            try out.append(p.arena, .{ .word = word, .op = op });
            assert(out.items.len > 0);
            try breaks.append(p.arena, newline);
        }
        return error.Limit;
    }
};

const cond_unary = std.StaticStringMap(void).initComptime(.{
    .{"-a"}, .{"-b"}, .{"-c"}, .{"-d"}, .{"-e"}, .{"-f"}, .{"-g"}, .{"-h"}, .{"-k"}, .{"-p"},
    .{"-r"}, .{"-s"}, .{"-t"}, .{"-u"}, .{"-w"}, .{"-x"}, .{"-G"}, .{"-L"}, .{"-N"}, .{"-O"},
    .{"-S"}, .{"-z"}, .{"-n"}, .{"-o"}, .{"-v"}, .{"-R"},
});

const cond_binary = std.StaticStringMap(void).initComptime(.{
    .{"=="},  .{"="},   .{"!="},  .{"<"},   .{">"},   .{"=~"},  .{"-eq"}, .{"-ne"},
    .{"-lt"}, .{"-le"}, .{"-gt"}, .{"-ge"}, .{"-nt"}, .{"-ot"}, .{"-ef"},
});

/// Checks the grammar of `[[ ]]` as bash's parser does. Returns the index of the token
/// where it fails, the token count when it fails at `]]`, or null when it holds. A newline
/// may come only where an expression starts.
fn badCond(tokens: []const CondToken, breaks: []const bool, closing_break: bool) ?u32 {
    assert(tokens.len <= max_len);
    assert(tokens.len == breaks.len);
    const State = enum { start, word, term };
    var state: State = .start;
    var depth: u32 = 0;
    var k: u32 = 0;
    while (k < tokens.len) : (k += 1) {
        const t = tokens[k];
        const raw = t.word.raw;
        if (breaks[k] and state == .word) return k;
        switch (state) {
            .start => {
                if (t.op and std.mem.eql(u8, raw, "!")) continue;
                if (t.op and std.mem.eql(u8, raw, "(")) {
                    depth += 1;
                    continue;
                }
                if (t.op) return k;
                if (!cond_unary.has(raw)) {
                    state = .word;
                    continue;
                }
                if (k + 1 >= tokens.len) return @intCast(tokens.len);
                // A unary operator takes the next word as its operand, even `==`.
                const next = tokens[k + 1];
                const bang = next.op and std.mem.eql(u8, next.word.raw, "!");
                const angle = std.mem.eql(u8, next.word.raw, "<") or
                    std.mem.eql(u8, next.word.raw, ">");
                if ((next.op and !bang) or angle or breaks[k + 1]) return k + 1;
                k += 1;
                state = .term;
            },
            .word, .term => {
                if (state == .word and !t.op and cond_binary.has(raw)) {
                    if (k + 1 >= tokens.len) return k + 1;
                    const right = tokens[k + 1];
                    if (right.op and !std.mem.eql(u8, right.word.raw, "!")) return k + 1;
                    k += 1;
                    state = .term;
                    continue;
                }
                if (!t.op) return k;
                if (std.mem.eql(u8, raw, ")")) {
                    if (depth == 0) return k;
                    assert(depth != 0);
                    depth -= 1;
                    state = .term;
                    continue;
                }
                if (std.mem.eql(u8, raw, "!") or std.mem.eql(u8, raw, "(")) return k;
                state = .start;
            },
        }
    }
    const open = state == .start or depth > 0 or (closing_break and state == .word);
    if (open) return @intCast(tokens.len);
    return null;
}

/// Returns the end of one token inside `[[ ]]`. After `=~`, parentheses and `|` belong to
/// the regular expression until a blank at depth zero.
fn condEnd(src: Bytes, start: u32, regex: bool, extglob: bool) Error!u32 {
    assert(src.len <= max_len);
    // Without extglob, `!(` at a token's start reads as negation before a group, where the
    // other extended patterns stay words, as bash 5.3's cond lexer reads them.
    const bang = start + 1 < src.len and src[start] == '!' and src[start + 1] == '(';
    if (!regex and !extglob and bang) return start + 1;
    if (std.mem.startsWith(
        u8,
        src[start..],
        "&&",
    ) or std.mem.startsWith(u8, src[start..], "||")) return start + 2;
    const c = src[start];
    if (!regex and (c == '(' or c == ')' or c == '<' or c == '>' or c == ';')) return start + 1;
    var i = start;
    var depth: u32 = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == ' ' or ch == '\t' or ch == '\n') {
            if (depth == 0) break;
            assert(depth != 0);
            assert(depth != 0);
            i += 1;
            continue;
        }
        if (regex) {
            // Outside a group, `;`, `&`, `<` and `>` stay operators, which end the regex.
            if (depth == 0 and std.mem.findScalar(u8, ";&<>", ch) != null) {
                if (i > start) break;
                const angles = std.mem.startsWith(u8, src[i..], "<>");
                return start + @as(u32, if (angles) 2 else 1);
            }
            if (ch == '(') depth += 1;
            if (ch == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
            if (ch == '(' or ch == ')' or ch == '|' or ch == '<' or ch == '>') {
                i += 1;
                continue;
            }
        } else if (ch == '(' and i > start and isGlobOp(src[i - 1])) {
            // An extended glob's group belongs to the word.
            i = try balanced(src, i);
            continue;
        } else if (isMeta(ch)) break;
        i = try skipOne(src, i, false);
    }
    return if (i == start) start + 1 else i;
}

fn isGlobOp(c: u8) bool {
    return std.mem.findScalar(u8, "@!*+?", c) != null;
}

/// Removes quotes and backslashes from a here-document delimiter.
pub fn unquote(arena: Allocator, raw: Bytes) Error!Bytes {
    assert(raw.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (quote != 0 and c == quote) {
            quote = 0;
        } else if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
        } else if (c == '\\' and quote != '\'' and i + 1 < raw.len and
            (quote == 0 or std.mem.findScalar(u8, "$`\"\\\n", raw[i + 1]) != null))
        {
            i += 1;
            try out.append(arena, raw[i]);
            assert(out.items.len > 0);
            assert(out.items.len > 0);
        } else if (quote == 0 and c == '$' and i + 1 < raw.len and raw[i + 1] == '\'') {
            i = try ansiQuoted(arena, raw, i + 2, &out);
        } else if (quote == 0 and c == '$' and i + 1 < raw.len and raw[i + 1] == '"') {
            continue;
        } else try out.append(arena, c);
    }
    return out.items;
}

/// Decodes the `$'...'` text that starts at `start` into `out`, as bash decodes a quoted
/// here-document delimiter. Returns the offset of the closing quote.
fn ansiQuoted(arena: Allocator, raw: Bytes, start: u32, out: *std.ArrayList(u8)) Error!u32 {
    assert(start <= raw.len);
    assert(raw.len <= max_len);
    var i = start;
    while (i < raw.len and raw[i] != '\'') : (i += 1) {
        if (raw[i] != '\\' or i + 1 >= raw.len) {
            try out.append(arena, raw[i]);
            continue;
        }
        i += 1;
        const e = raw[i];
        const simple: ?u8 = switch (e) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'a' => 7,
            'b' => 8,
            'e', 'E' => 27,
            'f' => 12,
            'v' => 11,
            '\\', '\'', '"', '?' => e,
            else => null,
        };
        if (simple) |b| {
            try out.append(arena, b);
            continue;
        }
        const hex = e == 'x';
        const base: u8 = if (hex) 16 else 8;
        const first = if (hex) i + 1 else i;
        var end = first;
        while (end < raw.len and end < first + @as(u32, if (hex) 2 else 3) and
            std.fmt.charToDigit(raw[end], base) != error.InvalidCharacter) end += 1;
        if (end == first) {
            try out.appendSlice(arena, &.{ '\\', e });
            continue;
        }
        const v = std.fmt.parseInt(u32, raw[first..end], base) catch unreachable;
        try out.append(arena, @truncate(v));
        i = end - 1;
    }
    return i;
}
