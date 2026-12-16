//! Shared inspection and execution grammar for SH-000. POSIX.1-2024, Shell Command
//! Language sections 2.2 to 2.9, defines quoting, token boundaries and redirections.
//! Keep unsupported expansions for inspection instead of evaluating them.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const mem = std.mem;

const Error = error{ OutOfMemory, Limit, Syntax, InvalidText };
const Link = enum { end, seq, and_if, or_if, pipe };
const Op = enum { read, write, append, err, err_append, merge };

pub const Word = struct {
    raw: []const u8,
    text: []const u8,
    offset: u32,
    dynamic: bool = false,
    unquoted_expansion: bool = false,
    unsupported: bool = false,
};

pub const Redirect = struct { op: Op, target: Word };

pub const Command = struct {
    words: []const Word,
    redirects: []const Redirect,
    next: Link,
    offset: u32,
    unsupported: ?u32 = null,
    function: ?[]const u8 = null,
    nested: []const Command = &.{},
    // Each nested list starts a fresh scope, even after another substitution.
    new_scope: bool = false,
};

const Kind = enum { root, substitution, backtick, body, group, subshell };
const max_depth = 32;
const max_words = 8192;

/// Raw words and literal text borrow source. Other storage, including scratch on failure,
/// belongs to the caller's arena. Check unsupported flags before dispatch.
pub fn parse(gpa: mem.Allocator, source: []const u8) Error![]const Command {
    if (source.len > 64 * 1024) return error.Limit;
    if (mem.indexOfScalar(u8, source, 0) != null or !std.unicode.utf8ValidateSlice(source))
        return error.InvalidText;
    if (source.len == 0) return &.{};

    var p: Parser = .{ .gpa = gpa, .source = source };
    var root: Frame = .{ .kind = .root };
    var stack: []Frame = &.{};
    var frame = &root;
    var depth: u32 = 0;
    // A step consumes input, closes one frame or finishes a suspended word.
    for (0..source.len * 3 + 2) |_| {
        assert(depth <= max_depth);
        assert(p.i <= source.len);
        switch (try p.step(frame)) {
            .more => {},
            .open => |kind| {
                if (depth == max_depth) return error.Limit;
                assert(depth != max_depth);
                if (stack.len == 0) stack = try gpa.alloc(Frame, max_depth);
                frame = &stack[depth];
                frame.* = .{ .kind = kind };
                depth += 1;
            },
            .close => {
                const commands = frame.commands.items;
                if (depth == 0) return commands;
                if (commands.len == 0) return error.Syntax;
                commands[0].new_scope = true;
                depth -= 1;
                frame = if (depth == 0) &root else &stack[depth - 1];
                try frame.nested.appendSlice(gpa, commands);
                if (frame.word) |*w| try w.text.appendSlice(gpa, source[w.substitution..p.i]);
            },
        }
    }
    return error.Limit;
}

const Step = union(enum) { more, open: Kind, close };

const Token = struct {
    start: u32,
    substitution: u32 = 0,
    quote: u8 = 0,
    text: std.ArrayList(u8) = .empty,
    dynamic: bool = false,
    unquoted_expansion: bool = false,
    unsupported: bool = false,
    contexts: [max_depth]Context = undefined,
    depth: u32 = 0,

    // Arithmetic and parameter expansions nest without introducing command names.
    const Context = struct { quote: u8, close: u8, quoted_default: bool = false };

    fn enter(w: *Token, close: u8) Error!void {
        assert(w.text.items.len <= max_len);
        if (w.depth == max_depth) return error.Limit;
        assert(w.depth < w.contexts.len);
        w.contexts[w.depth] = .{ .quote = w.quote, .close = close };
        w.depth += 1;
        w.quote = 0;
        w.unsupportedExpansion();
    }

    fn delimiter(w: *Token) u8 {
        assert(w.text.items.len <= max_len);
        assert(w.depth <= max_depth);
        return if (w.depth == 0) 0 else w.contexts[w.depth - 1].close;
    }

    // Single quotes in a double-quoted default word do not hide substitutions.
    fn quotedDefault(w: *Token) bool {
        assert(w.text.items.len <= max_len);
        assert(w.depth <= max_depth);
        return w.depth != 0 and w.contexts[w.depth - 1].quoted_default;
    }

    fn unsupportedExpansion(w: *Token) void {
        assert(w.text.items.len <= max_len);
        w.dynamic = true;
        w.unsupported = true;
    }
};

const Clause = enum { condition, consequent, alternative, loop_test, loop_body };
const Control = struct { clause: Clause, start: u32 };

const Frame = struct {
    kind: Kind,
    commands: std.ArrayList(Command) = .empty,
    controls: [max_depth]Control = undefined,
    depth: u32 = 0,
    offset: ?u32 = null,
    words: std.ArrayList(Word) = .empty,
    redirects: std.ArrayList(Redirect) = .empty,
    nested: std.ArrayList(Command) = .empty,
    word: ?Token = null,
    pending: ?Op = null,
    unsupported: ?u32 = null,
    function: ?[]const u8 = null,
    compound: bool = false,

    fn deny(f: *Frame, at: u32) void {
        if (f.unsupported == null) f.unsupported = at;
    }

    fn finish(f: *Frame, p: *Parser, next: Link) Error!void {
        if (f.pending != null or f.offset == null) return error.Syntax;
        if (p.commands == 1024) return error.Limit;
        assert(p.commands != 1024);
        assert(f.word == null);
        assert(f.offset.? < p.i);
        p.commands += 1;
        try f.commands.append(p.gpa, .{
            .offset = f.offset.?,
            .words = f.words.items,
            .redirects = f.redirects.items,
            .next = next,
            .unsupported = f.unsupported,
            .function = f.function,
            .nested = f.nested.items,
        });
        // Keep the frame's control stack in place across command boundaries.
        f.offset = null;
        f.words = .empty;
        f.redirects = .empty;
        f.nested = .empty;
        f.unsupported = null;
        f.function = null;
        f.compound = false;
    }

    // Keep the calls in each clause visible to inspection without executing control flow.
    fn control(f: *Frame, raw: []const u8) Error!bool {
        const count: u32 = @intCast(f.commands.items.len);
        const condition = mem.eql(u8, raw, "if");
        const header = mem.eql(u8, raw, "for") or mem.eql(u8, raw, "select");
        if (condition or header or mem.eql(u8, raw, "while") or mem.eql(u8, raw, "until")) {
            if (f.depth == max_depth) return error.Limit;
            assert(f.depth != max_depth);
            f.controls[f.depth] = .{
                .clause = if (condition) .condition else .loop_test,
                .start = count,
            };
            f.depth += 1;
            return !header;
        }
        if (mem.eql(u8, raw, "!")) return true;
        const keywords = [_][]const u8{ "then", "elif", "else", "fi", "do", "done" };
        for (keywords) |kw| {
            if (raw.len != kw.len or raw[0] != kw[0] or !mem.eql(u8, raw, kw)) continue;
            if (f.depth == 0) return error.Syntax;
            const top = &f.controls[f.depth - 1];
            if (count == top.start or f.commands.items[count - 1].next != .seq)
                return error.Syntax;
            assert(count > top.start);
            const clause = top.clause;
            top.start = count;
            if (clause == .condition and mem.eql(u8, kw, "then")) {
                top.clause = .consequent;
            } else if (clause == .consequent and mem.eql(u8, kw, "elif")) {
                top.clause = .condition;
            } else if (clause == .consequent and mem.eql(u8, kw, "else")) {
                top.clause = .alternative;
            } else if (clause == .loop_test and mem.eql(u8, kw, "do")) {
                top.clause = .loop_body;
            } else {
                const conditional = clause == .consequent or clause == .alternative;
                const end_if = conditional and mem.eql(u8, kw, "fi");
                const end_loop = clause == .loop_body and mem.eql(u8, kw, "done");
                if (!end_if and !end_loop) return error.Syntax;
                assert(f.depth > 0);
                f.depth -= 1;
                f.compound = true;
            }
            return true;
        }
        return false;
    }
};

const Parser = struct {
    gpa: mem.Allocator,
    source: []const u8,
    i: u32 = 0,
    commands: u32 = 0,
    words: u32 = 0,

    fn peek(p: *const Parser) u8 {
        assert(p.i <= p.source.len);
        return if (p.i == p.source.len) 0 else p.source[p.i];
    }

    fn eat(p: *Parser, bytes: []const u8) bool {
        assert(bytes.len > 0);
        if (!mem.startsWith(u8, p.source[p.i..], bytes)) return false;
        p.i += @intCast(bytes.len);
        assert(p.i <= p.source.len);
        return true;
    }

    fn blanks(p: *Parser, newline: bool) void {
        assert(p.i <= p.source.len);
        assert(p.source.len <= max_len);
        while (p.i < p.source.len) {
            switch (p.peek()) {
                ' ', '\t' => p.i += 1,
                '\n' => if (newline) {
                    p.i += 1;
                } else return,
                '\\' => if (!p.eat("\\\n")) return,
                '#' => while (p.peek() != 0 and p.peek() != '\n') {
                    p.i += 1;
                },
                else => return,
            }
        }
    }

    fn step(p: *Parser, f: *Frame) Error!Step {
        assert(p.i <= p.source.len);
        assert(p.source.len <= max_len);
        if (f.word != null) return p.scan(f);
        assert(f.word == null);
        p.blanks(f.offset == null);
        const c = p.peek();
        const brace = (f.kind == .body or f.kind == .group) and p.reserved('}');
        if (c == 0 or brace or c == ')' or (c == '`' and f.kind == .backtick)) {
            if (c == 0 and f.kind != .root) return error.Syntax;
            if (c == ')' and f.kind != .substitution and f.kind != .subshell) return error.Syntax;
            if (brace and f.offset != null) return p.startWord(f);
            if (f.depth != 0) return error.Syntax;
            if (f.offset == null and f.unsupported != null) return error.Syntax;
            if (f.offset != null) try f.finish(p, .end);
            if (f.commands.items.len != 0) {
                const last = &f.commands.items[f.commands.items.len - 1];
                if (last.next != .end and last.next != .seq) return error.Syntax;
                last.next = .end;
            }
            if (c != 0) p.i += 1;
            return .close;
        }
        const at = p.i;
        if (p.eat("&>")) {
            if (f.pending != null) return error.Syntax;
            if (f.offset == null) f.offset = at;
            f.deny(at);
            f.pending = if (p.eat(">")) .append else .write;
            return .more;
        }
        if (c == ';' or c == '\n' or c == '|' or c == '&') {
            p.i += 1;
            var next: Link = .seq;
            if (c == '|') {
                next = if (p.eat("|")) .or_if else .pipe;
                if (next == .pipe and p.eat("&")) f.deny(at);
            } else if (c == '&') {
                if (p.eat("&")) next = .and_if else f.deny(at);
            }
            try f.finish(p, next);
            return .more;
        }
        if (f.offset == null) f.offset = at;
        if (c == '(' or (f.offset.? == at and p.reserved('{'))) {
            if (f.offset.? != at) return error.Syntax;
            f.compound = true;
            f.deny(at);
            p.i += 1;
            return .{ .open = if (c == '(') .subshell else .group };
        }
        if (try p.redirect(f)) return .more;
        return p.startWord(f);
    }

    fn reserved(p: *const Parser, c: u8) bool {
        assert(std.mem.findScalar(u8, "{}", c) != null);
        if (p.peek() != c) return false;
        assert(p.i < p.source.len);
        return p.i + 1 == p.source.len or boundary(p.source[p.i + 1]);
    }

    fn redirect(p: *Parser, f: *Frame) Error!bool {
        assert(p.i <= p.source.len);
        assert(p.source.len <= max_len);
        const at = p.i;
        while (std.ascii.isDigit(p.peek())) p.i += 1;
        const fd = p.source[at..p.i];
        assert(fd.len <= p.source.len);
        const read = p.peek() == '<';
        if (!read and p.peek() != '>') {
            p.i = at;
            return false;
        }
        if (f.pending != null) return error.Syntax;
        const stderr = !read and mem.eql(u8, fd, "2");
        if (fd.len != 0 and !stderr and !mem.eql(u8, fd, if (read) "0" else "1"))
            f.deny(at);
        p.i += 1;
        if (stderr and p.eat("&1")) {
            if (!boundary(p.peek()) and !(f.kind == .backtick and p.peek() == '`'))
                return error.Syntax;
            if (p.words == max_words) return error.Limit;
            p.words += 1;
            try f.redirects.append(p.gpa, .{
                .op = .merge,
                .target = .{ .offset = at, .text = "", .raw = "" },
            });
            return true;
        }
        const append = !read and p.eat(">");
        if (p.eat("&") or (read and (p.eat("<") or p.eat(">"))) or (!read and p.eat("|")))
            f.deny(at);
        f.pending = if (read) .read else if (stderr)
            (if (append) .err_append else .err)
        else if (append) .append else .write;
        return true;
    }

    fn startWord(p: *Parser, f: *Frame) Error!Step {
        if (f.compound and f.pending == null) return error.Syntax;
        if (p.words == max_words) return error.Limit;
        assert(p.words != max_words);
        assert(f.word == null);
        assert(p.i < p.source.len);
        p.words += 1;
        const start = p.i;
        // A whole single-quoted word has no escapes or expansions. Adjacent text
        // still needs the scanner to join the quoted and unquoted fragments.
        if (p.source[start] == '\'') {
            const end = mem.findScalarPos(u8, p.source, start + 1, '\'') orelse return error.Syntax;
            if (end + 1 == p.source.len or boundary(p.source[end + 1])) {
                p.i = @intCast(end + 1);
                return p.accept(f, .{
                    .offset = start,
                    .raw = p.source[start..p.i],
                    .text = p.source[start + 1 .. end],
                });
            }
        }
        while (p.i < p.source.len) : (p.i += 1) {
            const class = word_class[p.source[p.i]];
            if (class == .boundary) break;
            if (class == .special) {
                f.word = .{ .start = start };
                try f.word.?.text.appendSlice(p.gpa, p.source[start..p.i]);
                return p.scan(f);
            }
        }
        const raw = p.source[start..p.i];
        return p.accept(f, .{ .offset = start, .raw = raw, .text = raw });
    }

    fn scan(p: *Parser, f: *Frame) Error!Step {
        assert(p.i <= p.source.len);
        assert(p.source.len <= max_len);
        const w = &f.word.?;
        while (p.i < p.source.len) {
            const c = p.peek();
            if (w.quote == 0 and w.depth == 0 and boundary(c)) break;
            if (c == '`' and f.kind == .backtick and w.quote == 0) break;
            const at = p.i;
            p.i += 1;
            if (c == w.quote) {
                w.quote = 0;
                continue;
            }
            if (w.quote == 0 and (c == '"' or (c == '\'' and !w.quotedDefault()))) {
                w.quote = c;
                continue;
            }
            if (w.quote != '\'') switch (c) {
                '\\' => {
                    if (p.peek() == 0) return error.Syntax;
                    if (p.eat("\n")) continue;
                    if (w.quote == 0 or mem.indexOfScalar(u8, "\\\"$`", p.peek()) != null)
                        p.i += 1;
                    try w.text.append(p.gpa, p.source[p.i - 1]);
                    assert(w.text.items.len > 0);
                    continue;
                },
                '$', '`' => {
                    if (c == '$' and p.eat("((")) {
                        try w.enter(')');
                        try w.enter(')');
                    } else if (c == '`' or p.eat("(")) {
                        w.unsupportedExpansion();
                        w.substitution = at;
                        return .{ .open = if (c == '`') .backtick else .substitution };
                    } else try p.dollar(w);
                },
                '(' => if (w.quote == 0 and w.delimiter() == ')') try w.enter(')'),
                '}', ')' => if (w.quote == 0 and w.delimiter() == c) {
                    w.depth -= 1;
                    w.quote = w.contexts[w.depth].quote;
                },
                '*', '?' => if (w.quote == 0) w.unsupportedExpansion(),
                '[' => if (w.quote == 0 and !boundary(p.peek())) w.unsupportedExpansion(),
                '~' => if (w.quote == 0 and (at == w.start or p.source[at - 1] == '='))
                    w.unsupportedExpansion(),
                else => {},
            };
            try w.text.appendSlice(p.gpa, p.source[at..p.i]);
        }
        if (w.quote != 0 or w.depth != 0 or w.start == p.i) return error.Syntax;
        const word: Word = .{
            .raw = p.source[w.start..p.i],
            .text = w.text.items,
            .offset = w.start,
            .dynamic = w.dynamic,
            .unquoted_expansion = w.unquoted_expansion,
            .unsupported = w.unsupported,
        };
        f.word = null;
        return p.accept(f, word);
    }

    fn dollar(p: *Parser, w: *Token) Error!void {
        assert(p.i <= p.source.len);
        assert(p.source.len <= max_len);
        const c = p.peek();
        if (c == '{') {
            p.i += 1;
            const start = p.i;
            while (nameByte(p.peek())) p.i += 1;
            if (identifier(p.source[start..p.i]) and p.eat("}")) {
                w.dynamic = true;
                if (w.quote == 0) w.unquoted_expansion = true;
                return;
            }
            if (p.i == start and p.peek() == '}') return error.Syntax;
            const quoted = w.quote == '"' or w.quotedDefault();
            try w.enter('}');
            if (quoted and mem.indexOfScalar(u8, ":-+=?", p.peek()) != null)
                w.contexts[w.depth - 1].quoted_default = true;
        } else if (c == '_' or std.ascii.isAlphabetic(c) or c == '?') {
            w.dynamic = true;
            if (w.quote == 0) w.unquoted_expansion = true;
            if (c == '?') p.i += 1;
        } else if (mem.indexOfScalar(u8, "0123456789@*#-$!", c) != null or
            (w.quote == 0 and (c == '\'' or c == '"')))
        {
            w.unsupportedExpansion();
            if (c != '\'' and c != '"') p.i += 1;
        }
    }

    fn accept(p: *Parser, f: *Frame, word: Word) Error!Step {
        const raw = word.raw;
        assert(raw.len > 0);
        assert(word.text.len <= raw.len);
        if (f.pending) |op| {
            try f.redirects.append(p.gpa, .{ .op = op, .target = word });
            assert(f.redirects.items.len > 0);
            f.pending = null;
            return .more;
        }
        if (f.words.items.len == 0) {
            p.blanks(false);
            if (p.eat("(")) {
                if (!identifier(raw) or f.redirects.items.len != 0) return error.Syntax;
                p.blanks(false);
                if (!p.eat(")")) return error.Syntax;
                p.blanks(true);
                if (!p.reserved('{')) return error.Syntax;
                p.i += 1;
                f.function = raw;
                f.compound = true;
                return .{ .open = .body };
            }
            if (mem.eql(u8, raw, "}")) return error.Syntax;
            if (try f.control(raw)) {
                f.deny(word.offset);
                if (!f.compound) {
                    f.offset = null;
                    p.blanks(true);
                }
                return .more;
            }
            for ([_][]const u8{
                "for", "in", "case", "esac", "function", "select", "time", "[[",
            }) |kw| {
                if (raw.len != kw.len or raw[0] != kw[0]) continue;
                if (mem.eql(u8, raw, kw)) f.deny(word.offset);
            }
        }
        try f.words.append(p.gpa, word);
        return .more;
    }
};

const word_class = blk: {
    var classes: [256]enum(u8) { literal, boundary, special } = @splat(.literal);
    for ("\x00 \t\n;|&()<>") |c| classes[c] = .boundary;
    for ("'\"\\$`*?[~") |c| classes[c] = .special;
    break :blk classes;
};

fn boundary(c: u8) bool {
    return word_class[c] == .boundary;
}

fn nameByte(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

fn identifier(bytes: []const u8) bool {
    assert(bytes.len <= max_len);
    if (bytes.len == 0 or std.ascii.isDigit(bytes[0])) return false;
    for (bytes) |c| if (!nameByte(c)) return false;
    return true;
}
