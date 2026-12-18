//! Shell arithmetic: `$(( ))`, `(( ))`, `let`, array subscripts and `declare -i`. bash 5.3
//! Reference Manual, section 6.5: 64-bit integers that wrap, C operators and precedence,
//! `base#digits` constants, and variables whose values are themselves expressions.
//!
//! A precedence parser compiles an expression to stack code, with jumps for `&&`, `||` and
//! `?:` so a skipped operand has no effect. A variable whose value is not a number compiles
//! and runs as a nested expression on an explicit frame stack, never by recursion. Error
//! messages carry bash's text and its error token, the rest of the expression from the
//! token where evaluation stopped.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{ OutOfMemory, Arith, Limit };

/// The deepest chain of variables that hold expressions, as bash's `MAX_EXPR_RECURSION`.
const max_nesting = 1024;

/// Why evaluation failed, in bash's words, and the error token.
pub const Failure = struct { message: Bytes = "", token: Bytes = "", expr: Bytes = "" };

/// An array subscript: arithmetic for an indexed array, text for an associative one.
pub const Key = union(enum) { none, index: i64, text: Bytes };

/// The shell's variables, as arithmetic reads and writes them.
pub const Env = struct {
    context: *anyopaque,
    /// Returns the variable's value, or null when it is unset.
    get: *const fn (*anyopaque, Bytes, Key) Error!?Bytes,
    set: *const fn (*anyopaque, Bytes, Key, i64) Error!void,
    /// Reports whether `name` is an associative array, whose subscripts are text.
    assoc: *const fn (*anyopaque, Bytes) bool,
    /// Expands the parameters and command substitutions of a subscript read at run time.
    expand: *const fn (*anyopaque, Bytes) Error!Bytes,
};

const Op = enum(u8) {
    push, // a constant
    load, // a variable's value, evaluated
    ref, // a variable as the target of an assignment
    load_elem, // an array element: the subscript is on the stack
    expand, // a subscript with expansions: `arg` expands and evaluates as a nested expression
    ref_elem,
    unary_minus,
    unary_plus,
    not,
    bit_not,
    pre_inc,
    pre_dec,
    post_inc,
    post_dec,
    binary, // `arg` names the operator
    assign, // `arg` names the compound operator, or `=`
    jump,
    jump_false, // pops the condition
    and_test, // keeps 0 and jumps when false
    or_test, // keeps 1 and jumps when true
    to_bool,
    pop,
};

const Inst = struct {
    op: Op,
    value: i64 = 0,
    name: Bytes = "",
    /// The operator text of `binary` and `assign`.
    arg: Bytes = "",
    /// Where the instruction's operand starts in the expression, for error tokens.
    at: u32 = 0,
};

/// A value on the evaluation stack, with the variable it came from when it can be assigned.
const Slot = struct { value: i64, name: Bytes = "", key: Key = .none, ref: bool = false };

const Token = struct {
    kind: enum { number, name, op, lparen, rparen, end },
    text: Bytes,
    at: u32,
    value: i64 = 0,
};

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const operators = [_]Bytes{
    "<<=", ">>=", "**", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "*=", "/=",
    "%=",  "+=",  "-=", "&=", "^=", "|=", "+",  "-",  "*",  "/",  "%",  "<",  ">",  "&",  "^",
    "|",   "!",   "~",  "?",  ":",  "=",  ",",
};

/// Parses a constant: decimal, `0x` hexadecimal, `0` octal or `base#digits`.
fn number(text: Bytes) ?i64 {
    assert(text.len <= max_len);
    if (text.len == 0) return null;
    assert(text.len != 0);
    if (std.mem.findScalar(u8, text, '#')) |hash| {
        const base = std.fmt.parseInt(u8, text[0..hash], 10) catch return null;
        if (base < 2 or base > 64 or text[0] == '0' or hash + 1 >= text.len) return null;
        return digits(text[hash + 1 ..], base);
    }
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) return digits(
        text[2..],
        16,
    );
    if (text.len > 1 and text[0] == '0') return digits(text[1..], 8);
    return digits(text, 10);
}

fn digits(text: Bytes, base: u8) ?i64 {
    assert(text.len <= max_len);
    var out: i64 = 0;
    if (text.len == 0) return null;
    assert(text.len != 0);
    for (text) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'z' => c - 'a' + 10,
            'A'...'Z' => if (base <= 36) c - 'A' + 10 else c - 'A' + 36,
            '@' => 62,
            '_' => 63,
            else => return null,
        };
        if (d >= base) return null;
        assert(d < base);
        out = out *% base +% d;
    }
    return out;
}

/// Reports whether `text` reads as a plain number, so a variable holding it needs no
/// nested evaluation.
pub fn literal(text: Bytes) ?i64 {
    assert(text.len <= max_len);
    const t = std.mem.trim(u8, text, " \t\n");
    assert(t.len <= text.len);
    if (t.len == 0) return 0;
    assert(t.len != 0);
    var body = t;
    var negative = false;
    if (body[0] == '-' or body[0] == '+') {
        negative = body[0] == '-';
        body = body[1..];
    }
    for (body) |c| if (!std.ascii.isDigit(c)) return null;
    const v = number(body) orelse return null;
    return if (negative) -%v else v;
}

const Lexer = struct {
    src: Bytes,
    i: u32 = 0,
    /// Where the token before the current one started.
    last: u32 = 0,

    fn next(l: *Lexer) Token {
        assert(l.i <= l.src.len);
        assert(l.src.len <= max_len);
        while (l.i < l.src.len and std.ascii.isWhitespace(l.src[l.i])) l.i += 1;
        const at = l.i;
        if (at >= l.src.len) return .{ .kind = .end, .text = "", .at = at };
        const c = l.src[at];
        if (std.ascii.isDigit(c)) {
            var j = at;
            while (j < l.src.len and (isNameChar(
                l.src[j],
            ) or l.src[j] == '#' or l.src[j] == '@')) j += 1;
            l.i = j;
            return .{ .kind = .number, .text = l.src[at..j], .at = at };
        }
        if (isNameStart(c)) {
            var j = at;
            while (j < l.src.len and isNameChar(l.src[j])) j += 1;
            assert(j <= l.src.len);
            l.i = j;
            return .{ .kind = .name, .text = l.src[at..j], .at = at };
        }
        if (c == '(' or c == ')') {
            l.i += 1;
            return .{
                .kind = if (c == '(') .lparen else .rparen,
                .text = l.src[at .. at + 1],
                .at = at,
            };
        }
        for (operators) |o| if (std.mem.startsWith(u8, l.src[at..], o)) {
            l.i += @intCast(o.len);
            return .{ .kind = .op, .text = o, .at = at };
        };
        l.i += 1;
        return .{ .kind = .op, .text = l.src[at .. at + 1], .at = at };
    }
};

fn precedence(op: Bytes) ?struct { prec: u8, right: bool } {
    assert(op.len <= max_len);
    const table = [_]struct { Bytes, u8, bool }{
        .{ ",", 1, false },   .{ "=", 2, true },    .{ "*=", 2, true },  .{ "/=", 2, true },
        .{ "%=", 2, true },   .{ "+=", 2, true },   .{ "-=", 2, true },  .{ "<<=", 2, true },
        .{ ">>=", 2, true },  .{ "&=", 2, true },   .{ "^=", 2, true },  .{ "|=", 2, true },
        .{ "?", 3, true },    .{ "||", 4, false },  .{ "&&", 5, false }, .{ "|", 6, false },
        .{ "^", 7, false },   .{ "&", 8, false },   .{ "==", 9, false }, .{ "!=", 9, false },
        .{ "<", 10, false },  .{ "<=", 10, false }, .{ ">", 10, false }, .{ ">=", 10, false },
        .{ "<<", 11, false }, .{ ">>", 11, false }, .{ "+", 12, false }, .{ "-", 12, false },
        .{ "*", 13, false },  .{ "/", 13, false },  .{ "%", 13, false }, .{ "**", 14, true },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], op)) return .{ .prec = e[1], .right = e[2] };
    return null;
}

const Pending = struct {
    kind: enum { binary, unary, lparen, bracket, question, colon, and_op, or_op, assign },
    text: Bytes = "",
    prec: u8 = 0,
    right: bool = false,
    /// The instruction a closing operator patches, or the array of a subscript.
    patch: u32 = 0,
    name: Bytes = "",
    at: u32 = 0,
};

/// Compiles one expression to stack code. Fails with `failure` set.
const Compiler = struct {
    arena: Allocator,
    env: Env,
    lex: Lexer,
    code: std.ArrayList(Inst) = .empty,
    ops: std.ArrayList(Pending) = .empty,
    failure: *Failure,

    fn fail(c: *Compiler, message: Bytes, at: u32) Error {
        assert(c.lex.i <= c.lex.src.len);
        assert(message.len <= max_len);
        c.failure.* = .{
            .message = message,
            .token = c.lex.src[@min(at, c.lex.src.len)..],
            .expr = c.lex.src,
        };
        return error.Arith;
    }

    fn emit(c: *Compiler, inst: Inst) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        if (c.code.items.len >= 1 << 16) return error.Limit;
        try c.code.append(c.arena, inst);
    }

    fn compile(c: *Compiler) Error![]const Inst {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        var operand = true;
        for (0..c.lex.src.len + 2) |_| {
            const tok = c.lex.next();
            if (operand) {
                if (try c.operandToken(tok, &operand)) continue;
                const at = if (tok.kind == .end) c.lex.last else tok.at;
                const empty = c.code.items.len == 0 and c.ops.items.len == 0;
                if (tok.kind == .end and empty) return c.code.items;
                return c.fail("arithmetic syntax error: operand expected", at);
            }
            if (tok.kind == .end) {
                try c.drain(0);
                return c.code.items;
            }
            try c.operatorToken(tok, &operand);
            c.lex.last = tok.at;
        }
        return error.Limit;
    }

    /// Handles a token where an operand belongs. Returns false when it is no operand.
    fn operandToken(c: *Compiler, tok: Token, operand: *bool) Error!bool {
        assert(c.lex.i <= c.lex.src.len);
        assert(operand.*);
        // The end keeps the operator before it, which bash names as the error token.
        if (tok.kind != .end) c.lex.last = tok.at;
        switch (tok.kind) {
            .number => {
                const v = number(tok.text) orelse {
                    // bash names the constant alone, as the text up to its end.
                    const err = c.fail(numberError(tok.text), tok.at);
                    c.failure.token = tok.text;
                    c.failure.expr = c.lex.src[0 .. tok.at + tok.text.len];
                    return err;
                };
                try c.emit(.{ .op = .push, .value = v, .at = tok.at });
                operand.* = false;
                return true;
            },
            .name => {
                operand.* = try c.name(tok);
                return true;
            },
            .lparen => {
                try c.ops.append(c.arena, .{ .kind = .lparen, .at = tok.at });
                assert(c.ops.items.len > 0);
                return true;
            },
            .op => {
                const t = tok.text;
                const unary = std.mem.eql(u8, t, "-") or std.mem.eql(u8, t, "+") or
                    std.mem.eql(u8, t, "!") or std.mem.eql(u8, t, "~") or
                    std.mem.eql(u8, t, "++") or std.mem.eql(u8, t, "--");
                if (!unary) return false;
                try c.ops.append(
                    c.arena,
                    .{ .kind = .unary, .text = t, .prec = 15, .right = true, .at = tok.at },
                );
                return true;
            },
            else => return false,
        }
    }

    /// Emits a variable, or opens its subscript and returns true, as an operand follows.
    fn name(c: *Compiler, tok: Token) Error!bool {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        const src = c.lex.src;
        if (c.lex.i >= src.len or src[c.lex.i] != '[') {
            try c.emit(.{ .op = .load, .name = tok.text, .at = tok.at });
            return false;
        }
        if (c.env.assoc(c.env.context, tok.text)) {
            const close = closeBracket(src, c.lex.i) orelse return c.fail(
                "arithmetic syntax error: invalid arithmetic operator",
                c.lex.i,
            );
            const key = std.mem.trim(u8, src[c.lex.i + 1 .. close], " \t");
            c.lex.i = close + 1;
            try c.emit(
                .{ .op = .load_elem, .name = tok.text, .arg = key, .value = 1, .at = tok.at },
            );
            return false;
        }
        // bash's array_expand_index expands a subscript before it evaluates it, which matters
        // for one read from a variable's value, such as `x='a[$i]'` in `$(( x ))`.
        if (closeBracket(src, c.lex.i)) |close| {
            const key = src[c.lex.i + 1 .. close];
            if (std.mem.findAny(u8, key, "$`") != null) {
                c.lex.i = close + 1;
                try c.emit(.{ .op = .expand, .arg = key, .at = tok.at });
                try c.emit(.{ .op = .load_elem, .name = tok.text, .at = tok.at });
                return false;
            }
        }
        c.lex.i += 1;
        try c.ops.append(c.arena, .{ .kind = .bracket, .name = tok.text, .at = tok.at });
        assert(c.ops.items.len > 0);
        // A blank subscript reads as index 0, as bash's expr_streval reads `a[ ]`.
        const blanks = std.mem.indexOfNone(u8, src[c.lex.i..], " \t") orelse 0;
        if (blanks > 0 and c.lex.i + blanks < src.len and src[c.lex.i + blanks] == ']') {
            try c.emit(.{ .op = .push, .value = 0, .at = c.lex.i });
            c.lex.i += @intCast(blanks);
            return false;
        }
        return true;
    }

    /// Handles a token where an operator belongs.
    fn operatorToken(c: *Compiler, tok: Token, operand: *bool) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(!operand.*);
        const t = tok.text;
        switch (tok.kind) {
            .number, .name, .lparen => return c.fail(
                "arithmetic syntax error in expression",
                tok.at,
            ),
            .rparen => return c.closeGroup(.lparen, tok),
            .end => unreachable,
            .op => {},
        }
        if (std.mem.eql(u8, t, "]")) return c.closeGroup(.bracket, tok);
        if (std.mem.eql(u8, t, "++") or std.mem.eql(u8, t, "--")) {
            try c.lvalue(tok);
            try c.emit(.{ .op = .load, .at = tok.at });
            return c.emit(.{ .op = if (t[0] == '+') .post_inc else .post_dec, .at = tok.at });
        }
        const rhs: u32 = c.lex.i;
        if (std.mem.eql(u8, t, ":")) {
            operand.* = true;
            return c.colon(tok, rhs);
        }
        const p = precedence(t) orelse return c.fail(
            "arithmetic syntax error: invalid arithmetic operator",
            tok.at,
        );
        try c.drain(if (p.right) p.prec + 1 else p.prec);
        operand.* = true;
        if (p.prec == 2) {
            try c.lvalue(tok);
            if (!std.mem.eql(u8, t, "=")) try c.emit(.{ .op = .load, .at = tok.at });
            return c.ops.append(
                c.arena,
                .{ .kind = .assign, .text = t, .prec = 2, .right = true, .at = rhs },
            );
        }
        if (std.mem.eql(u8, t, "&&") or std.mem.eql(u8, t, "||")) {
            const and_op = t[0] == '&';
            try c.emit(.{ .op = if (and_op) .and_test else .or_test });
            return c.ops.append(
                c.arena,
                .{
                    .kind = if (and_op) .and_op else .or_op,
                    .prec = p.prec,
                    .patch = @intCast(c.code.items.len - 1),
                },
            );
        }
        if (std.mem.eql(u8, t, "?")) {
            try c.emit(.{ .op = .jump_false });
            return c.ops.append(
                c.arena,
                .{
                    .kind = .question,
                    .prec = 3,
                    .right = true,
                    .patch = @intCast(c.code.items.len - 1),
                    .at = tok.at,
                },
            );
        }
        try c.ops.append(
            c.arena,
            .{ .kind = .binary, .text = t, .prec = p.prec, .right = p.right, .at = rhs },
        );
    }

    /// Turns the operand just compiled into an assignable reference.
    fn lvalue(c: *Compiler, tok: Token) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        const items = c.code.items;
        if (items.len == 0) return c.fail("attempted assignment to non-variable", tok.at);
        // A branch that ends here makes the operand a conditional's, not a variable, as in
        // `(c ? a : b) = 1` (bash's expcond takes no assignment).
        for (items) |inst| {
            const jumps = inst.op == .jump or inst.op == .jump_false;
            if (jumps and inst.value == items.len) {
                return c.fail("attempted assignment to non-variable", tok.at);
            }
        }
        const last = &items[items.len - 1];
        switch (last.op) {
            .load => last.op = .ref,
            .load_elem => last.op = .ref_elem,
            else => return c.fail("attempted assignment to non-variable", tok.at),
        }
        if (last.name.len == 0) return c.fail("attempted assignment to non-variable", tok.at);
    }

    fn colon(c: *Compiler, tok: Token, rhs: u32) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        _ = rhs;
        while (c.ops.items.len > 0) {
            const top = c.ops.items[c.ops.items.len - 1];
            if (top.kind == .question) break;
            if (top.kind == .lparen or top.kind == .bracket) break;
            try c.reduce();
        } else return c.fail("arithmetic syntax error in expression", tok.at);
        const top = &c.ops.items[c.ops.items.len - 1];
        if (top.kind != .question) return c.fail("arithmetic syntax error in expression", tok.at);
        try c.emit(.{ .op = .jump });
        c.code.items[top.patch].value = @intCast(c.code.items.len);
        top.kind = .colon;
        top.patch = @intCast(c.code.items.len - 1);
    }

    fn closeGroup(c: *Compiler, kind: @FieldType(Pending, "kind"), tok: Token) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        while (c.ops.items.len > 0) {
            const top = c.ops.items[c.ops.items.len - 1];
            if (top.kind == .lparen or top.kind == .bracket) break;
            try c.reduce();
        }
        if (c.ops.items.len == 0 or c.ops.items[c.ops.items.len - 1].kind != kind) {
            return c.fail("arithmetic syntax error: invalid arithmetic operator", tok.at);
        }
        const open = c.ops.pop().?;
        if (kind == .bracket) try c.emit(.{ .op = .load_elem, .name = open.name, .at = open.at });
    }

    /// Reduces pending operators that bind at least as tightly as `prec`.
    fn drain(c: *Compiler, prec: u8) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        while (c.ops.items.len > 0) {
            const top = c.ops.items[c.ops.items.len - 1];
            if (top.kind == .lparen) {
                // bash names the last token of the expression, where it found no `)`.
                if (prec == 0) return c.fail("missing `)'", c.lex.last);
                assert(prec != 0);
                return;
            }
            if (top.kind == .bracket) {
                if (prec == 0) return c.fail(
                    "arithmetic syntax error: invalid arithmetic operator",
                    top.at,
                );
                return;
            }
            // The operand between `?` and `:` is a whole expression, assignments and commas
            // too, as bash's expcond reads it with EXP_HIGHEST.
            if (top.kind == .question) {
                if (prec == 0) return c.fail("`:' expected for conditional expression", c.lex.last);
                return;
            }
            if (top.prec < prec) return;
            try c.reduce();
        }
    }

    fn reduce(c: *Compiler) Error!void {
        assert(c.lex.i <= c.lex.src.len);
        assert(c.lex.src.len <= max_len);
        const top = c.ops.pop().?;
        const here: i64 = @intCast(c.code.items.len);
        switch (top.kind) {
            .binary => try c.emit(.{ .op = .binary, .arg = top.text, .at = top.at }),
            .assign => try c.emit(.{ .op = .assign, .arg = top.text, .at = top.at }),
            .unary => {
                const t = top.text;
                if (std.mem.eql(u8, t, "++") or std.mem.eql(u8, t, "--")) {
                    try c.lvalue(.{ .kind = .op, .text = t, .at = top.at });
                    try c.emit(.{ .op = .load, .at = top.at });
                    return c.emit(.{ .op = if (t[0] == '+') .pre_inc else .pre_dec, .at = top.at });
                }
                const op: Op = switch (t[0]) {
                    '-' => .unary_minus,
                    '+' => .unary_plus,
                    '!' => .not,
                    else => .bit_not,
                };
                try c.emit(.{ .op = op, .at = top.at });
            },
            .and_op, .or_op => {
                try c.emit(.{ .op = .to_bool });
                c.code.items[top.patch].value = here + 1;
            },
            .colon => c.code.items[top.patch].value = here,
            .question => return c.fail("`:' expected for conditional expression", top.at),
            .lparen, .bracket => unreachable,
        }
    }
};

/// The message for a constant `number` rejects, as bash's strlong reports it.
fn numberError(text: Bytes) Bytes {
    assert(text.len > 0);
    assert(text.len <= max_len);
    const hash = std.mem.findScalar(u8, text, '#') orelse return "value too great for base";
    if (hash + 1 == text.len) return "invalid integer constant";
    // A base with a leading zero reads in octal, so `08#1` has a digit too great for base 8.
    const octal = hash > 1 and text[0] == '0';
    const base = std.fmt.parseInt(u32, text[0..hash], if (octal) 8 else 10) catch
        return if (octal) "value too great for base" else "invalid arithmetic base";
    if (base == 0) return "invalid number";
    if (base < 2 or base > 64) return "invalid arithmetic base";
    return "value too great for base";
}

fn closeBracket(src: Bytes, open: u32) ?u32 {
    assert(src.len <= max_len);
    assert(src[open] == '[');
    var depth: u32 = 0;
    var i = open;
    while (i < src.len) : (i += 1) {
        if (src[i] == '[') depth += 1;
        if (src[i] == ']') {
            depth -= 1;
            if (depth == 0) return i;
            assert(depth != 0);
        }
    }
    return null;
}

const Frame = struct { code: []const Inst, pc: u32 = 0, base: u32, expr: Bytes };

/// Compiled code by expression text, so a loop that evaluates one expression compiles it
/// once. Each entry owns a copy of its text in `gpa`, and its code's operands point into
/// that copy. Only text without a subscript enters, since a subscript compiles by whether
/// its array is associative. While an evaluation runs, `busy` keeps nested ones from
/// replacing an entry whose code a frame still runs.
pub const Cache = struct {
    /// Set by the owner before the first evaluation that may store an entry.
    gpa: Allocator = undefined,
    entries: [cache_slots]Entry = @splat(.{}),
    busy: u32 = 0,

    const cache_slots = 64;
    const Entry = struct { text: []u8 = &.{}, code: []Inst = &.{} };

    /// Frees every entry.
    pub fn deinit(c: *Cache) void {
        assert(c.busy == 0);
        for (&c.entries) |*e| c.drop(e);
        assert(c.entries[0].text.len == 0);
    }

    fn drop(c: *Cache, e: *Entry) void {
        assert(e.text.len <= max_len);
        if (e.code.len == 0) return;
        c.gpa.free(e.text);
        c.gpa.free(e.code);
        e.* = .{};
    }

    fn slot(text: Bytes) u32 {
        assert(text.len <= max_len);
        return @intCast(std.hash.Wyhash.hash(0, text) % cache_slots);
    }

    fn find(c: *const Cache, text: Bytes) ?[]const Inst {
        assert(text.len <= max_len);
        const e = &c.entries[slot(text)];
        if (e.code.len == 0 or !std.mem.eql(u8, e.text, text)) return null;
        return e.code;
    }

    /// Stores a copy of `code`, compiled from `text`, unless an evaluation runs or the
    /// text holds a subscript. Operands inside `text` move into the copy of the text.
    fn put(c: *Cache, text: Bytes, code: []const Inst) void {
        assert(text.len <= max_len);
        if (c.busy != 0 or code.len == 0 or std.mem.findScalar(u8, text, '[') != null) return;
        const own_text = c.gpa.dupe(u8, text) catch return;
        const own_code = c.gpa.dupe(Inst, code) catch {
            c.gpa.free(own_text);
            return;
        };
        for (own_code) |*inst| {
            inst.name = rebase(inst.name, text, own_text);
            inst.arg = rebase(inst.arg, text, own_text);
        }
        const e = &c.entries[slot(text)];
        c.drop(e);
        e.* = .{ .text = own_text, .code = own_code };
    }

    fn rebase(part: Bytes, from: Bytes, to: []const u8) Bytes {
        assert(from.len == to.len);
        const start = @intFromPtr(part.ptr);
        const base = @intFromPtr(from.ptr);
        if (part.len == 0 or start < base or start + part.len > base + from.len) return part;
        const at = start - base;
        return to[at..][0..part.len];
    }
};

/// Evaluates arithmetic on the shell's variables. `arena` holds compiled code until the
/// caller releases it.
pub const Machine = struct {
    arena: Allocator,
    env: Env,
    failure: Failure = .{},
    stack: std.ArrayList(Slot) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    cache: ?*Cache = null,

    fn compile(m: *Machine, expr: Bytes) Error![]const Inst {
        assert(m.stack.items.len <= max_len);
        assert(expr.len <= max_len);
        if (m.cache) |cache| if (cache.find(expr)) |code| return code;
        var c: Compiler = .{
            .arena = m.arena,
            .env = m.env,
            .lex = .{ .src = expr },
            .failure = &m.failure,
        };
        const code = try c.compile();
        if (m.cache) |cache| cache.put(expr, code);
        return code;
    }

    fn fail(m: *Machine, message: Bytes, f: Frame, at: u32) Error {
        assert(m.stack.items.len <= max_len);
        assert(message.len <= max_len);
        m.failure = .{
            .message = message,
            .token = f.expr[@min(at, f.expr.len)..],
            .expr = f.expr,
        };
        return error.Arith;
    }

    /// Evaluates `expr`. An empty expression is zero.
    pub fn eval(m: *Machine, expr: Bytes) Error!i64 {
        assert(m.stack.items.len <= max_len);
        assert(expr.len <= max_len);
        m.stack.clearRetainingCapacity();
        assert(m.stack.items.len == 0);
        m.frames.clearRetainingCapacity();
        try m.frames.append(m.arena, .{ .code = try m.compile(expr), .base = 0, .expr = expr });
        if (m.cache) |cache| cache.busy += 1;
        defer if (m.cache) |cache| {
            cache.busy -= 1;
        };
        for (0..1 << 24) |_| {
            const f = &m.frames.items[m.frames.items.len - 1];
            if (f.pc >= f.code.len) {
                const stack = m.stack.items;
                const value: i64 = if (stack.len > f.base) stack[stack.len - 1].value else 0;
                m.stack.shrinkRetainingCapacity(f.base);
                _ = m.frames.pop();
                if (m.frames.items.len == 0) return value;
                try m.stack.append(m.arena, .{ .value = value });
                continue;
            }
            const inst = f.code[f.pc];
            f.pc += 1;
            try m.step(f.*, inst);
        }
        return error.Limit;
    }

    fn pop(m: *Machine) Slot {
        assert(m.stack.items.len <= max_len);
        assert(m.stack.items.len > 0);
        return m.stack.pop().?;
    }

    fn push(m: *Machine, v: i64) Error!void {
        assert(m.stack.items.len <= max_len);
        assert(m.frames.items.len <= max_len);
        try m.stack.append(m.arena, .{ .value = v });
    }

    /// Pushes the value of a variable, compiling it as a nested expression when needed.
    fn load(m: *Machine, f: Frame, name: Bytes, key: Key, at: u32) Error!void {
        assert(m.stack.items.len <= max_len);
        assert(name.len <= max_len);
        const text = try m.env.get(m.env.context, name, key) orelse return m.push(0);
        return m.nest(f, text, at);
    }

    /// Pushes the value of `text`, compiling it as a nested expression when needed.
    fn nest(m: *Machine, f: Frame, text: Bytes, at: u32) Error!void {
        assert(m.stack.items.len <= max_len);
        assert(text.len <= max_len);
        if (literal(text)) |v| return m.push(v);
        if (m.frames.items.len >= max_nesting) return m.fail(
            "expression recursion level exceeded",
            f,
            at,
        );
        const code = try m.compile(text);
        try m.frames.append(
            m.arena,
            .{ .code = code, .base = @intCast(m.stack.items.len), .expr = text },
        );
    }

    fn step(m: *Machine, f: Frame, inst: Inst) Error!void {
        assert(m.stack.items.len <= max_len);
        switch (inst.op) {
            .push => try m.push(inst.value),
            .load => {
                if (inst.name.len > 0) return m.load(f, inst.name, .none, inst.at);
                assert(inst.name.len <= 0);
                const target = m.stack.items[m.stack.items.len - 1];
                assert(target.ref);
                try m.load(f, target.name, target.key, inst.at);
            },
            .ref => try m.stack.append(m.arena, .{ .value = 0, .name = inst.name, .ref = true }),
            .expand => try m.nest(f, try m.env.expand(m.env.context, inst.arg), inst.at),
            .load_elem, .ref_elem => {
                const key: Key = if (inst.value == 1) .{ .text = inst.arg } else .{
                    .index = m.pop().value,
                };
                if (inst.op == .ref_elem) return m.stack.append(
                    m.arena,
                    .{ .value = 0, .name = inst.name, .key = key, .ref = true },
                );
                try m.load(f, inst.name, key, inst.at);
            },
            .unary_minus => try m.push(-%m.pop().value),
            .unary_plus => try m.push(m.pop().value),
            .not => try m.push(@intFromBool(m.pop().value == 0)),
            .bit_not => try m.push(~m.pop().value),
            .pre_inc, .pre_dec, .post_inc, .post_dec => {
                const current = m.pop().value;
                const target = m.pop();
                const delta: i64 = if (inst.op == .pre_inc or inst.op == .post_inc) 1 else -1;
                try m.env.set(m.env.context, target.name, target.key, current +% delta);
                const post = inst.op == .post_inc or inst.op == .post_dec;
                try m.push(if (post) current else current +% delta);
            },
            .binary => {
                const b = m.pop().value;
                const a = m.pop().value;
                try m.push(try m.binary(f, inst, a, b));
            },
            .assign => try m.assign(f, inst),
            .jump => m.frames.items[m.frames.items.len - 1].pc = @intCast(inst.value),
            .jump_false => if (m.pop().value == 0) {
                m.frames.items[m.frames.items.len - 1].pc = @intCast(inst.value);
            },
            .and_test, .or_test => {
                const v = m.stack.items[m.stack.items.len - 1].value;
                const jump = if (inst.op == .and_test) v == 0 else v != 0;
                if (!jump) {
                    _ = m.pop();
                    return;
                }
                m.stack.items[m.stack.items.len - 1] = .{ .value = @intFromBool(v != 0) };
                m.frames.items[m.frames.items.len - 1].pc = @intCast(inst.value);
            },
            .to_bool => try m.push(@intFromBool(m.pop().value != 0)),
            .pop => _ = m.pop(),
        }
    }

    fn assign(m: *Machine, f: Frame, inst: Inst) Error!void {
        assert(m.stack.items.len <= max_len);
        var value = m.pop().value;
        if (!std.mem.eql(u8, inst.arg, "=")) {
            const current = m.pop().value;
            const op = inst.arg[0 .. inst.arg.len - 1];
            value = try m.binary(f, .{ .op = .binary, .arg = op, .at = inst.at }, current, value);
        }
        const target = m.pop();
        assert(target.ref);
        try m.env.set(m.env.context, target.name, target.key, value);
        try m.push(value);
    }

    fn binary(m: *Machine, f: Frame, inst: Inst, a: i64, b: i64) Error!i64 {
        assert(m.stack.items.len <= max_len);
        assert(m.frames.items.len <= max_len);
        const op = inst.arg;
        if (op.len == 1) switch (op[0]) {
            '+' => return a +% b,
            '-' => return a -% b,
            '*' => return a *% b,
            '/', '%' => {
                if (b == 0) {
                    // bash names the divisor from its first token on.
                    var at = inst.at;
                    while (at < f.expr.len and std.ascii.isWhitespace(f.expr[at])) at += 1;
                    return m.fail("division by 0", f, at);
                }
                assert(b != 0);
                if (a == std.math.minInt(i64) and b == -1) return if (op[0] == '/') a else 0;
                return if (op[0] == '/') @divTrunc(a, b) else @rem(a, b);
            },
            '<' => return @intFromBool(a < b),
            '>' => return @intFromBool(a > b),
            '&' => return a & b,
            '|' => return a | b,
            '^' => return a ^ b,
            ',' => return b,
            else => unreachable,
        };
        if (std.mem.eql(u8, op, "**")) {
            if (b < 0) return m.fail("exponent less than 0", f, inst.at);
            var r: i64 = 1;
            var base = a;
            var e: u64 = @intCast(b);
            while (e > 0) : (e >>= 1) {
                if (e & 1 == 1) r *%= base;
                base *%= base;
            }
            return r;
        }
        if (std.mem.eql(u8, op, "<<")) return a << @intCast(@as(u64, @bitCast(b)) & 63);
        if (std.mem.eql(u8, op, ">>")) return a >> @intCast(@as(u64, @bitCast(b)) & 63);
        if (std.mem.eql(u8, op, "<=")) return @intFromBool(a <= b);
        if (std.mem.eql(u8, op, ">=")) return @intFromBool(a >= b);
        if (std.mem.eql(u8, op, "==")) return @intFromBool(a == b);
        if (std.mem.eql(u8, op, "!=")) return @intFromBool(a != b);
        unreachable;
    }
};
