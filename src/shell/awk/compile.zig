//! Compiles awk tokens into the stack code of `code.zig`, following the grammar of
//! POSIX.1-2024 awk ("Grammar") with gawk 5.3's precedence for `getline`.
//!
//! Expressions compile by operator precedence with an explicit operator stack, so a nested
//! expression costs a stack entry, not a native call. Statements compile with a second
//! explicit stack of open constructs (blocks, `if`, loops), whose jumps resolve when
//! their body ends. Both loops are bounded by the token count.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const lex = @import("lex.zig");
const code = @import("code.zig");
const Tag = lex.Tag;
const Op = code.Op;

pub const Error = error{ OutOfMemory, Syntax, DivZero, ModZero };

const prec = struct {
    const assign: u8 = 1;
    const tern: u8 = 2;
    const or_: u8 = 3;
    const and_: u8 = 4;
    const in_: u8 = 5;
    const match: u8 = 6;
    const rel: u8 = 7;
    const pipe_get: u8 = 8;
    const concat: u8 = 9;
    const add: u8 = 10;
    const mul: u8 = 11;
    const unary: u8 = 12;
    const pow: u8 = 13;
    const incr: u8 = 14;
    const getline: u8 = 15;
    const dollar: u8 = 16;
};

const Kind = enum(u8) {
    binary,
    prefix,
    assign,
    and_,
    or_,
    question,
    colon,
    group,
    subscript,
    call,
    builtin,
};

/// An entry of the operator stack. Markers (`group` and after) hold an open bracket.
const Entry = struct {
    kind: Kind,
    prec: u8 = 0,
    op: Op = .pop,
    a: u32 = 0,
    b: u32 = 0,
    count: u32 = 0,
    fix: u32 = 0,
    start: bool = false,

    fn marker(e: Entry) bool {
        return @backingInt(e.kind) >= @backingInt(Kind.group);
    }
};

/// A construct whose body is still open, for the statement compiler.
const Open = struct {
    kind: enum(u8) { block, if_, else_, while_, do_, for_, forin },
    /// The jump to patch when the construct ends, and where a loop starts again.
    fix: u32 = 0,
    again: u32 = 0,
    /// The first break and continue jumps of a loop, in `pending`.
    breaks: u32 = 0,
};

pub const Compiler = struct {
    a: Allocator,
    toks: []const lex.Token,
    i: u32 = 0,
    out: std.ArrayList(code.Inst) = .empty,
    /// The last position `here` returned, which a jump may target, so `emit` folds no
    /// instruction there into the one before it.
    anchor: u32 = 0,
    nums: std.ArrayList(f64) = .empty,
    strs: std.ArrayList(Bytes) = .empty,
    regexes: std.ArrayList(Bytes) = .empty,
    globals: std.ArrayList(Bytes) = .empty,
    funcs: std.ArrayList(code.Func) = .empty,
    begins: std.ArrayList(u32) = .empty,
    ends: std.ArrayList(u32) = .empty,
    rules: std.ArrayList(code.Rule) = .empty,
    ops: std.ArrayList(Entry) = .empty,
    opens: std.ArrayList(Open) = .empty,
    /// Jumps of `break` (b = 0) and `continue` (b = 1) waiting for their loop's end.
    pending: std.ArrayList(code.Inst) = .empty,
    pending_at: std.ArrayList(u32) = .empty,
    params: []const Bytes = &.{},
    in_function: bool = false,
    /// The values a parenthesized print list left, when an expression was one.
    list: u32 = 0,
    line: u32 = 1,
    /// Whether the expression compiler expects an operand next.
    expecting: bool = true,

    fn peek(c: *const Compiler) Tag {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        return c.toks[c.i].tag;
    }

    fn peekAt(c: *const Compiler, k: u32) Tag {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const j = @min(c.i + k, c.toks.len - 1);
        return c.toks[j].tag;
    }

    fn advance(c: *Compiler) lex.Token {
        assert(c.i <= c.toks.len);
        const t = c.toks[c.i];
        c.line = t.line;
        if (c.i + 1 < c.toks.len) c.i += 1;
        assert(c.i < c.toks.len);
        return t;
    }

    fn expect(c: *Compiler, t: Tag) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        if (c.peek() != t) return error.Syntax;
        _ = c.advance();
    }

    fn skipNewlines(c: *Compiler) void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        while (c.peek() == .newline) _ = c.advance();
    }

    fn emit(c: *Compiler, op: Op, a: u32, b: u32) Error!u32 {
        assert(c.i <= c.toks.len);
        const at: u32 = @intCast(c.out.items.len);
        // A field named by a whole number reads in one step instead of a push and a pop.
        if (op == .ref_field and at > 0 and c.anchor != at) {
            const last = &c.out.items[at - 1];
            const n = if (last.op == .push_num) c.nums.items[last.a] else -1;
            if (n >= 0 and n <= 1 << 20 and n == @trunc(n)) {
                last.* = .{ .op = .field_num, .a = @intFromFloat(n), .b = 0 };
                return at - 1;
            }
        }
        try c.out.append(c.a, .{ .op = op, .a = a, .b = b });
        assert(c.out.items.len == at + 1);
        return at;
    }

    fn here(c: *Compiler) u32 {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        c.anchor = @intCast(c.out.items.len);
        return c.anchor;
    }

    fn patch(c: *Compiler, at: u32, target: u32) void {
        assert(at < c.out.items.len);
        assert(target <= c.out.items.len);
        c.out.items[at].a = target;
    }

    fn num(c: *Compiler, v: f64) Error!u32 {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        try c.nums.append(c.a, v);
        return @intCast(c.nums.items.len - 1);
    }

    fn str(c: *Compiler, s: Bytes) Error!u32 {
        assert(c.i <= c.toks.len);
        assert(s.len <= max_len);
        try c.strs.append(c.a, s);
        return @intCast(c.strs.items.len - 1);
    }

    /// Returns the global slot of a name, adding it on first use.
    pub fn global(c: *Compiler, name: Bytes) Error!u32 {
        assert(name.len <= max_len);
        for (c.globals.items, 0..) |g, k| if (std.mem.eql(u8, g, name)) return @intCast(k);
        try c.globals.append(c.a, name);
        assert(c.globals.items.len > 0);
        return @intCast(c.globals.items.len - 1);
    }

    fn func(c: *Compiler, name: Bytes) Error!u32 {
        assert(name.len <= max_len);
        for (c.funcs.items, 0..) |f, k| if (std.mem.eql(u8, f.name, name)) return @intCast(k);
        try c.funcs.append(c.a, .{ .name = name });
        assert(c.funcs.items.len > 0);
        return @intCast(c.funcs.items.len - 1);
    }

    /// Emits a reference to a variable: a parameter of the function being compiled, or a
    /// global. `elem` names how many subscripts are on the stack for an array element.
    fn variable(c: *Compiler, name: Bytes, elem: ?u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(name.len <= max_len);
        for (c.params, 0..) |p, k| if (std.mem.eql(u8, p, name)) {
            if (elem) |n| _ = try c.emit(.elem_local, @intCast(k), n) else _ = try c.emit(
                .ref_local,
                @intCast(k),
                0,
            );
            return;
        };
        const g = try c.global(name);
        if (elem) |n| _ = try c.emit(.elem_global, g, n) else _ = try c.emit(.ref_global, g, 0);
    }

    fn varSlot(c: *Compiler, name: Bytes) Error!struct { slot: u32, local: bool } {
        assert(c.i <= c.toks.len);
        assert(name.len <= max_len);
        for (c.params, 0..) |p, k| if (std.mem.eql(u8, p, name)) {
            return .{ .slot = @intCast(k), .local = true };
        };
        return .{ .slot = try c.global(name), .local = false };
    }

    pub fn program(c: *Compiler) Error!code.Program {
        assert(c.i <= c.toks.len);
        for (code.specials) |s| _ = try c.global(s);
        var reads = false;
        for (0..c.toks.len) |_| {
            while (c.peek() == .newline or c.peek() == .semicolon) _ = c.advance();
            if (c.peek() == .eof) break;
            if (try c.item()) reads = true;
        }
        if (c.peek() != .eof) return error.Syntax;
        for (c.funcs.items) |f| if (!f.defined) return error.Syntax;
        assert(c.globals.items.len >= code.specials.len);
        return .{
            .code = c.out.items,
            .nums = c.nums.items,
            .strs = c.strs.items,
            .regexes = c.regexes.items,
            .globals = c.globals.items,
            .begins = c.begins.items,
            .ends = c.ends.items,
            .rules = c.rules.items,
            .funcs = c.funcs.items,
            .reads = reads or c.rules.items.len > 0,
        };
    }

    /// Compiles one item of the program. Returns whether it reads input.
    fn item(c: *Compiler) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const t = c.peek();
        if (t == .kw_function) {
            try c.function();
            return false;
        }
        if (t == .kw_begin or t == .kw_end) {
            _ = c.advance();
            c.skipNewlines();
            if (c.peek() != .lbrace) return error.Syntax;
            const entry = c.here();
            try c.action();
            try (if (t == .kw_begin) c.begins else c.ends).append(c.a, entry);
            return t == .kw_end;
        }
        var rule: code.Rule = .{ .kind = .always, .action = 0 };
        if (t != .lbrace) {
            rule.kind = .expr;
            rule.pat1 = c.here();
            try c.expression(.{});
            _ = try c.emit(.done, 0, 0);
            if (c.peek() == .comma) {
                _ = c.advance();
                c.skipNewlines();
                rule.kind = .range;
                rule.pat2 = c.here();
                try c.expression(.{});
                _ = try c.emit(.done, 0, 0);
            }
        }
        rule.action = c.here();
        if (c.peek() == .lbrace) {
            try c.action();
        } else {
            _ = try c.emit(.print, 0, @backingInt(code.Redirect.none));
            _ = try c.emit(.done, 0, 0);
        }
        try c.rules.append(c.a, rule);
        assert(c.rules.items.len > 0);
        return true;
    }

    fn function(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        _ = c.advance();
        const name_tok = c.advance();
        if (name_tok.tag != .name and name_tok.tag != .funcname) return error.Syntax;
        try c.expect(.lparen);
        var params: std.ArrayList(Bytes) = .empty;
        while (c.peek() != .rparen) {
            c.skipNewlines();
            const p = c.advance();
            if (p.tag != .name) return error.Syntax;
            try params.append(c.a, p.text);
            assert(params.items.len > 0);
            c.skipNewlines();
            if (c.peek() == .comma) _ = c.advance() else if (c.peek() != .rparen)
                return error.Syntax;
        }
        _ = c.advance();
        c.skipNewlines();
        const index = try c.func(name_tok.text);
        const f = &c.funcs.items[index];
        if (f.defined) return error.Syntax;
        f.* = .{
            .name = name_tok.text,
            .params = @intCast(params.items.len),
            .entry = c.here(),
            .defined = true,
        };
        c.params = params.items;
        c.in_function = true;
        defer c.params = &.{};
        defer c.in_function = false;
        if (c.peek() != .lbrace) return error.Syntax;
        try c.action();
        // An action ends in `done`, which a function's end replaces with its return.
        assert(c.out.items[c.out.items.len - 1].op == .done);
        c.out.items[c.out.items.len - 1].op = .ret_none;
    }

    /// Compiles a braced action and ends it with `done`.
    fn action(c: *Compiler) Error!void {
        assert(c.peek() == .lbrace);
        const base = c.opens.items.len;
        try c.statements(@intCast(base));
        assert(c.opens.items.len == base);
        _ = try c.emit(.done, 0, 0);
    }

    /// Compiles statements until the construct open at depth `base` closes.
    fn statements(c: *Compiler, base: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        for (0..c.toks.len * 2 + 2) |_| {
            while (c.peek() == .newline or c.peek() == .semicolon) {
                if (c.opens.items.len == base) break;
                assert(c.opens.items.len != base);
                _ = c.advance();
            }
            const t = c.peek();
            if (t == .lbrace) {
                _ = c.advance();
                try c.opens.append(c.a, .{ .kind = .block });
                continue;
            }
            if (t == .rbrace) {
                if (c.opens.items.len <= base) return error.Syntax;
                if (c.opens.items[c.opens.items.len - 1].kind != .block) return error.Syntax;
                _ = c.advance();
                _ = c.opens.pop();
                if (c.opens.items.len == base) return;
                try c.finished(base);
                continue;
            }
            if (c.opens.items.len == base) return error.Syntax;
            if (try c.opener()) continue;
            try c.simple();
            try c.finished(base);
        }
        return error.Syntax;
    }

    /// Closes the constructs a finished statement completes, innermost first.
    fn finished(c: *Compiler, base: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        for (0..c.opens.items.len + 1) |_| {
            if (c.opens.items.len <= base) return;
            assert(c.opens.items.len > base);
            const top = &c.opens.items[c.opens.items.len - 1];
            switch (top.kind) {
                .block => return,
                .if_ => {
                    const save = c.i;
                    while (c.peek() == .newline or c.peek() == .semicolon) _ = c.advance();
                    if (c.peek() == .kw_else) {
                        _ = c.advance();
                        c.skipNewlines();
                        const j = try c.emit(.jump, 0, 0);
                        c.patch(top.fix, c.here());
                        top.* = .{ .kind = .else_, .fix = j };
                        return;
                    }
                    c.i = save;
                    c.patch(top.fix, c.here());
                    _ = c.opens.pop();
                },
                .else_ => {
                    c.patch(top.fix, c.here());
                    _ = c.opens.pop();
                },
                .while_, .for_ => try c.endLoop(top.again, top.fix, top.breaks),
                .forin => try c.endForIn(top.*),
                .do_ => try c.endDo(top.*),
            }
        }
    }

    fn endLoop(c: *Compiler, again: u32, fix: u32, breaks: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = try c.emit(.jump, again, 0);
        c.patch(fix, c.here());
        c.resolve(breaks, c.here(), again);
        _ = c.opens.pop();
    }

    fn endForIn(c: *Compiler, o: Open) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = try c.emit(.jump, o.again, 0);
        c.patch(o.fix, c.here());
        c.resolve(o.breaks, c.here(), o.again);
        _ = try c.emit(.forin_end, 0, 0);
        _ = c.opens.pop();
    }

    fn endDo(c: *Compiler, o: Open) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        while (c.peek() == .newline or c.peek() == .semicolon) _ = c.advance();
        if (c.peek() != .kw_while) return error.Syntax;
        _ = c.advance();
        const cond = c.here();
        try c.condition();
        _ = try c.emit(.jump_true, o.again, 0);
        c.resolve(o.breaks, c.here(), cond);
        _ = c.opens.pop();
        try c.terminator();
    }

    /// Points the pending breaks and continues since `from` at their targets.
    fn resolve(c: *Compiler, from: u32, brk: u32, cont: u32) void {
        assert(c.i <= c.toks.len);
        assert(from <= c.pending.items.len);
        for (c.pending.items[from..], c.pending_at.items[from..]) |p, at|
            c.patch(at, if (p.b == 0) brk else cont);
        c.pending.shrinkRetainingCapacity(from);
        c.pending_at.shrinkRetainingCapacity(from);
    }

    fn condition(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        try c.expect(.lparen);
        try c.expression(.{});
        try c.expect(.rparen);
        assert(c.out.items.len > 0);
    }

    /// Compiles the head of a compound statement. Returns false for a simple statement.
    fn opener(c: *Compiler) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        switch (c.peek()) {
            .kw_if => {
                _ = c.advance();
                try c.condition();
                const j = try c.emit(.jump_false, 0, 0);
                try c.opens.append(c.a, .{ .kind = .if_, .fix = j });
                assert(c.opens.items.len > 0);
            },
            .kw_while => {
                _ = c.advance();
                const again = c.here();
                try c.condition();
                if (c.peek() == .semicolon or c.peek() == .newline) {
                    // A `while` with an empty body loops on its condition alone.
                    _ = try c.emit(.jump_true, again, 0);
                    return true;
                }
                const j = try c.emit(.jump_false, 0, 0);
                try c.openLoop(.while_, j, again);
            },
            .kw_do => {
                _ = c.advance();
                try c.openLoop(.do_, 0, c.here());
            },
            .kw_for => try c.forHead(),
            else => return false,
        }
        c.skipNewlines();
        return true;
    }

    fn openLoop(c: *Compiler, kind: @FieldType(Open, "kind"), fix: u32, again: u32) Error!void {
        assert(c.i <= c.toks.len);
        const breaks: u32 = @intCast(c.pending.items.len);
        try c.opens.append(c.a, .{ .kind = kind, .fix = fix, .again = again, .breaks = breaks });
        assert(c.opens.items.len > 0);
    }

    fn forHead(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        try c.expect(.lparen);
        const in_form = c.peek() == .name and c.peekAt(1) == .kw_in and
            c.peekAt(2) == .name and c.peekAt(3) == .rparen;
        if (in_form) {
            const v = c.advance().text;
            _ = c.advance();
            const arr = c.advance().text;
            _ = c.advance();
            try c.variable(arr, null);
            _ = try c.emit(.forin_start, 0, 0);
            const again = c.here();
            try c.variable(v, null);
            const j = try c.emit(.forin_next, 0, 0);
            try c.openLoop(.forin, j, again);
            return;
        }
        if (c.peek() != .semicolon) try c.simpleExpr();
        try c.expect(.semicolon);
        c.skipNewlines();
        const cond = c.here();
        // A loop without a condition tests a constant true, so its end has a jump to patch.
        if (c.peek() != .semicolon) try c.expression(.{}) else _ = try c.emit(
            .push_num,
            try c.num(1),
            0,
        );
        const exit_jump = try c.emit(.jump_false, 0, 0);
        try c.expect(.semicolon);
        c.skipNewlines();
        const to_body = try c.emit(.jump, 0, 0);
        const incr = c.here();
        if (c.peek() != .rparen) try c.simpleExpr();
        try c.expect(.rparen);
        _ = try c.emit(.jump, cond, 0);
        c.patch(to_body, c.here());
        try c.openLoop(.for_, exit_jump, incr);
    }

    fn simpleExpr(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        try c.expression(.{});
        _ = try c.emit(.pop, 0, 0);
    }

    /// Consumes the end of a simple statement: a semicolon or newline, or nothing before
    /// a closing brace or the end.
    fn terminator(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        switch (c.peek()) {
            .semicolon, .newline => _ = c.advance(),
            .rbrace, .eof => {},
            else => return error.Syntax,
        }
    }

    fn simple(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const t = c.peek();
        switch (t) {
            .kw_print, .kw_printf => try c.print(t == .kw_printf),
            .kw_next, .kw_nextfile => {
                _ = c.advance();
                _ = try c.emit(if (t == .kw_next) .next else .nextfile, 0, 0);
            },
            .kw_exit => {
                _ = c.advance();
                if (endsStatement(c.peek())) {
                    _ = try c.emit(.exit_none, 0, 0);
                } else {
                    try c.expression(.{});
                    _ = try c.emit(.exit, 0, 0);
                }
            },
            .kw_return => {
                _ = c.advance();
                if (!c.in_function) return error.Syntax;
                if (endsStatement(c.peek())) {
                    _ = try c.emit(.ret_none, 0, 0);
                } else {
                    try c.expression(.{});
                    _ = try c.emit(.ret, 0, 0);
                }
            },
            .kw_break, .kw_continue => try c.jumpOut(t == .kw_continue),
            .kw_delete => try c.delete(),
            .semicolon => {},
            else => try c.simpleExpr(),
        }
        try c.terminator();
    }

    fn jumpOut(c: *Compiler, cont: bool) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        var loop = false;
        for (c.opens.items) |o| loop = loop or (o.kind != .block and o.kind != .if_ and
            o.kind != .else_);
        if (!loop) return error.Syntax;
        const j = try c.emit(.jump, 0, 0);
        try c.pending.append(c.a, .{ .op = .jump, .b = @intFromBool(cont) });
        try c.pending_at.append(c.a, j);
    }

    fn delete(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        if (c.peek() != .name) return error.Syntax;
        if (c.peekAt(1) == .lbracket) {
            try c.expression(.{});
            _ = try c.emit(.delete_elem, 0, 0);
            return;
        }
        try c.variable(c.advance().text, null);
        _ = try c.emit(.delete_all, 0, 0);
    }

    fn print(c: *Compiler, formatted: bool) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        var n: u32 = 0;
        const t = c.peek();
        const empty = endsStatement(t) or t == .gt or t == .append or t == .pipe;
        if (!empty) for (0..c.toks.len) |_| {
            c.list = 0;
            try c.expression(.{ .print = true, .first = n == 0 });
            n += if (c.list > 0) c.list else 1;
            if (c.peek() != .comma) break;
            _ = c.advance();
            c.skipNewlines();
        };
        if (formatted and n == 0) return error.Syntax;
        var redirect: code.Redirect = .none;
        switch (c.peek()) {
            .gt => redirect = .file,
            .append => redirect = .append,
            .pipe => redirect = .pipe,
            else => {},
        }
        if (redirect != .none) {
            _ = c.advance();
            try c.expression(.{ .print = true });
        }
        _ = try c.emit(if (formatted) .printf else .print, n, @backingInt(redirect));
    }

    const ExprOptions = struct { print: bool = false, first: bool = false };

    /// Compiles one expression. It ends at the first token that cannot continue it.
    pub fn expression(c: *Compiler, options: ExprOptions) Error!void {
        assert(c.i <= c.toks.len);
        const base = c.ops.items.len;
        const start = c.here();
        var want = true;
        for (0..c.toks.len * 4 + 4) |_| {
            if (want) {
                try c.operand(options, @intCast(base), start);
                want = c.expecting;
                continue;
            }
            const more = try c.operator(options, @intCast(base));
            if (!more) break;
            want = c.expecting;
        } else return error.Syntax;
        try c.unwind(@intCast(base));
        assert(c.ops.items.len == base);
    }

    /// Pops and emits operators down to `base`. A bracket still open is an error.
    fn unwind(c: *Compiler, base: u32) Error!void {
        assert(c.i <= c.toks.len);
        while (c.ops.items.len > base) {
            if (c.ops.items[c.ops.items.len - 1].marker()) return error.Syntax;
            try c.reduce();
        }
        assert(c.ops.items.len == base);
    }

    /// Emits the operator on top of the stack.
    fn reduce(c: *Compiler) Error!void {
        assert(c.i <= c.toks.len);
        const e = c.ops.pop().?;
        assert(!e.marker());
        switch (e.kind) {
            .binary, .prefix => {
                if (e.kind == .binary and (e.op == .div or e.op == .mod)) try c.foldZero(e.op);
                _ = try c.emit(e.op, 0, 0);
            },
            .assign => _ = try c.emit(
                if (e.op == .assign) .assign else .assign_op,
                @backingInt(e.op),
                0,
            ),
            .and_, .or_ => {
                _ = try c.emit(.to_bool, 0, 0);
                c.patch(e.fix, c.here());
            },
            .colon => c.patch(e.fix, c.here()),
            .question => return error.Syntax,
            else => unreachable,
        }
    }

    /// Refuses a constant division by zero, as gawk's parser folds two constants and
    /// reports the error before the program runs.
    fn foldZero(c: *Compiler, op: Op) Error!void {
        assert(op == .div or op == .mod);
        const out = c.out.items;
        if (out.len < 2) return;
        assert(out.len >= 2);
        const x = out[out.len - 2];
        const y = out[out.len - 1];
        if (x.op != .push_num or y.op != .push_num or c.nums.items[y.a] != 0) return;
        return if (op == .div) error.DivZero else error.ModZero;
    }

    /// Pops operators that bind tighter than `p`, or as tight when `left` associates.
    fn popAbove(c: *Compiler, base: u32, p: u8, left: bool) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        while (c.ops.items.len > base) {
            const top = c.ops.items[c.ops.items.len - 1];
            if (top.marker()) return;
            if (top.prec < p or (top.prec == p and !left)) return;
            try c.reduce();
        }
    }

    /// Whether the operator stack above `base` holds no open bracket.
    fn topLevel(c: *const Compiler, base: u32) bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        for (c.ops.items[base..]) |e| if (e.marker()) return false;
        return true;
    }

    fn nearestMarker(c: *const Compiler, base: u32) ?u32 {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        var k = c.ops.items.len;
        while (k > base) {
            k -= 1;
            if (c.ops.items[k].marker()) return @intCast(k);
        }
        return null;
    }

    fn push(c: *Compiler, e: Entry) Error!void {
        assert(c.i <= c.toks.len);
        try c.ops.append(c.a, e);
        assert(c.ops.items.len > 0);
    }

    fn operand(c: *Compiler, options: ExprOptions, base: u32, start: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const t = c.advance();
        c.expecting = false;
        switch (t.tag) {
            .number => _ = try c.emit(.push_num, try c.num(t.num), 0),
            .string => _ = try c.emit(.push_str, try c.str(t.text), 0),
            .ere => {
                try c.regexes.append(c.a, t.text);
                assert(c.regexes.items.len > 0);
                _ = try c.emit(.push_re, @intCast(c.regexes.items.len - 1), 0);
            },
            .name => if (c.peek() == .lbracket) {
                _ = c.advance();
                const v = try c.varSlot(t.text);
                try c.push(.{ .kind = .subscript, .a = v.slot, .b = @intFromBool(v.local) });
                c.expecting = true;
            } else try c.variable(t.text, null),
            .funcname => try c.openCall(.call, try c.func(t.text)),
            .builtin => try c.builtinOperand(t),
            .dollar => try c.prefix(.ref_field, prec.dollar),
            .sub => try c.prefix(.neg, prec.unary),
            .add => try c.prefix(.plus, prec.unary),
            .not => try c.prefix(.not, prec.unary),
            .incr => try c.prefix(.pre_incr, prec.incr),
            .decr => try c.prefix(.pre_decr, prec.incr),
            .lparen => {
                const first = options.print and options.first and c.here() == start and
                    c.ops.items.len == base;
                try c.push(.{ .kind = .group, .start = first });
                c.expecting = true;
            },
            .kw_getline => {
                try c.prefix(.getline_main, prec.getline);
                if (c.peek() != .name and c.peek() != .dollar) {
                    _ = try c.emit(.push_null, 0, 0);
                    c.expecting = false;
                }
            },
            else => return error.Syntax,
        }
    }

    fn prefix(c: *Compiler, op: Op, p: u8) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        try c.push(.{ .kind = .prefix, .op = op, .prec = p });
        c.expecting = true;
    }

    fn openCall(c: *Compiler, kind: Kind, index: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        try c.expect(.lparen);
        c.skipNewlines();
        if (c.peek() == .rparen) {
            _ = c.advance();
            try c.closeCall(kind, index, 0);
            c.expecting = false;
            return;
        }
        try c.push(.{ .kind = kind, .a = index });
        c.expecting = true;
    }

    fn builtinOperand(c: *Compiler, t: lex.Token) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const index = lex.builtinIndex(t.text).?;
        if (c.peek() == .lparen) return c.openCall(.builtin, index);
        // Only `length` may appear without parentheses, meaning `length($0)`.
        if (index != code.fun.length) return error.Syntax;
        _ = try c.emit(.builtin, index, 0);
    }

    fn closeCall(c: *Compiler, kind: Kind, index: u32, n: u32) Error!void {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        if (kind == .call) {
            _ = try c.emit(.call, index, n);
            return;
        }
        var count = n;
        // `sub` and `gsub` without a target change `$0`.
        if ((index == code.fun.sub or index == code.fun.gsub) and n == 2) {
            _ = try c.emit(.push_num, try c.num(0), 0);
            _ = try c.emit(.ref_field, 0, 0);
            count = 3;
        }
        _ = try c.emit(.builtin, index, count);
    }

    /// Compiles the token after an operand. Returns false when the expression ends there.
    fn operator(c: *Compiler, options: ExprOptions, base: u32) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const t = c.peek();
        c.expecting = true;
        if (binaryOp(t)) |b| {
            if (options.print and c.topLevel(base) and t == .gt) return false;
            _ = c.advance();
            try c.popAbove(base, b.prec, b.prec != prec.pow);
            try c.push(.{ .kind = .binary, .op = b.op, .prec = b.prec });
            return true;
        }
        if (assignOp(t)) |op| {
            _ = c.advance();
            try c.popAbove(base, prec.assign, false);
            try c.push(.{ .kind = .assign, .op = op, .prec = prec.assign });
            return true;
        }
        switch (t) {
            .lt => return c.less(base),
            .pipe => return c.pipe(options, base),
            .kw_in => return c.inArray(base),
            .question, .colon => return c.ternary(base, t == .question),
            .and_, .or_ => {
                _ = c.advance();
                const p = if (t == .and_) prec.and_ else prec.or_;
                try c.popAbove(base, p, true);
                const j = try c.emit(if (t == .and_) .and_jump else .or_jump, 0, 0);
                try c.push(.{ .kind = if (t == .and_) .and_ else .or_, .prec = p, .fix = j });
                c.skipNewlines();
                return true;
            },
            .incr, .decr => {
                _ = c.advance();
                try c.popAbove(base, prec.incr, true);
                _ = try c.emit(if (t == .incr) .post_incr else .post_decr, 0, 0);
                c.expecting = false;
                return true;
            },
            .comma => return c.comma(base),
            .rparen, .rbracket => return c.close(options, base, t),
            else => {},
        }
        if (!startsOperand(t)) return false;
        try c.popAbove(base, prec.concat, true);
        try c.push(.{ .kind = .binary, .op = .concat, .prec = prec.concat });
        return true;
    }

    fn less(c: *Compiler, base: u32) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        try c.popAbove(base, prec.getline + 1, true);
        const n = c.ops.items.len;
        if (n > base and c.ops.items[n - 1].kind == .prefix and
            c.ops.items[n - 1].op == .getline_main)
        {
            c.ops.items[n - 1] = .{ .kind = .binary, .op = .getline_file, .prec = prec.getline };
            return true;
        }
        try c.popAbove(base, prec.rel, true);
        try c.push(.{ .kind = .binary, .op = .lt, .prec = prec.rel });
        return true;
    }

    fn pipe(c: *Compiler, options: ExprOptions, base: u32) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        if (c.peekAt(1) != .kw_getline) {
            if (options.print and c.topLevel(base)) return false;
            return error.Syntax;
        }
        _ = c.advance();
        _ = c.advance();
        try c.popAbove(base, prec.pipe_get, true);
        try c.push(.{ .kind = .binary, .op = .getline_cmd, .prec = prec.pipe_get });
        if (c.peek() != .name and c.peek() != .dollar) {
            _ = try c.emit(.push_null, 0, 0);
            c.expecting = false;
        }
        return true;
    }

    fn inArray(c: *Compiler, base: u32) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = c.advance();
        try c.popAbove(base, prec.in_, true);
        const arr = c.advance();
        if (arr.tag != .name) return error.Syntax;
        try c.variable(arr.text, null);
        _ = try c.emit(.in_array, 0, 0);
        c.expecting = false;
        return true;
    }

    fn ternary(c: *Compiler, base: u32, question: bool) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        if (question) {
            _ = c.advance();
            try c.popAbove(base, prec.tern, false);
            const j = try c.emit(.jump_false, 0, 0);
            try c.push(.{ .kind = .question, .prec = prec.tern, .fix = j });
            c.skipNewlines();
            return true;
        }
        // Pop to the `?` this `:` closes. Without one, the `:` ends the expression.
        while (c.ops.items.len > base) {
            const top = c.ops.items[c.ops.items.len - 1];
            if (top.kind == .question) break;
            if (top.marker()) return false;
            try c.reduce();
        } else return false;
        _ = c.advance();
        const j = try c.emit(.jump, 0, 0);
        const q = &c.ops.items[c.ops.items.len - 1];
        c.patch(q.fix, c.here());
        q.* = .{ .kind = .colon, .prec = prec.tern, .fix = j };
        c.skipNewlines();
        return true;
    }

    fn comma(c: *Compiler, base: u32) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        const m = c.nearestMarker(base) orelse return false;
        _ = c.advance();
        while (c.ops.items.len > m + 1) try c.reduce();
        c.ops.items[m].count += 1;
        c.skipNewlines();
        return true;
    }

    fn close(c: *Compiler, options: ExprOptions, base: u32, t: Tag) Error!bool {
        assert(c.i <= c.toks.len);
        assert(c.toks.len > 0);
        _ = options;
        const m = c.nearestMarker(base) orelse return false;
        while (c.ops.items.len > m + 1) try c.reduce();
        const e = c.ops.pop().?;
        _ = c.advance();
        c.expecting = false;
        const n = e.count + 1;
        if (t == .rbracket) {
            if (e.kind != .subscript) return error.Syntax;
            _ = try c.emit(if (e.b == 1) .elem_local else .elem_global, e.a, n);
            return true;
        }
        switch (e.kind) {
            .call, .builtin => try c.closeCall(e.kind, e.a, n),
            .group => if (n > 1) {
                const ends = endsStatement(c.peek()) or c.peek() == .gt or
                    c.peek() == .append or c.peek() == .pipe;
                if (e.start and ends and c.peek() != .kw_in) {
                    c.list = n;
                } else {
                    if (c.peek() != .kw_in) return error.Syntax;
                    _ = try c.emit(.join, 0, n);
                }
            },
            else => return error.Syntax,
        }
        return true;
    }
};

const BinaryInfo = struct { op: Op, prec: u8 };

fn binaryOp(t: Tag) ?BinaryInfo {
    return switch (t) {
        .add => .{ .op = .add, .prec = prec.add },
        .sub => .{ .op = .sub, .prec = prec.add },
        .mul => .{ .op = .mul, .prec = prec.mul },
        .div => .{ .op = .div, .prec = prec.mul },
        .mod => .{ .op = .mod, .prec = prec.mul },
        .pow => .{ .op = .pow, .prec = prec.pow },
        .le => .{ .op = .le, .prec = prec.rel },
        .gt => .{ .op = .gt, .prec = prec.rel },
        .ge => .{ .op = .ge, .prec = prec.rel },
        .eq => .{ .op = .eq, .prec = prec.rel },
        .ne => .{ .op = .ne, .prec = prec.rel },
        .match => .{ .op = .match, .prec = prec.match },
        .nomatch => .{ .op = .nomatch, .prec = prec.match },
        else => null,
    };
}

/// The arithmetic operator of a compound assignment, or `assign` for `=`.
fn assignOp(t: Tag) ?Op {
    return switch (t) {
        .assign => .assign,
        .add_assign => .add,
        .sub_assign => .sub,
        .mul_assign => .mul,
        .div_assign => .div,
        .mod_assign => .mod,
        .pow_assign => .pow,
        else => null,
    };
}

fn startsOperand(t: Tag) bool {
    return switch (t) {
        .number, .string, .ere, .name, .funcname, .builtin, .dollar, .lparen => true,
        else => false,
    };
}

fn endsStatement(t: Tag) bool {
    return t == .newline or t == .semicolon or t == .rbrace or t == .eof;
}

/// Compiles a program's text. Errors carry no position, as the caller reports gawk's
/// generic message.
pub fn compile(a: Allocator, src: Bytes) Error!code.Program {
    assert(src.len <= max_len);
    const toks = try lex.tokenize(a, src);
    var c: Compiler = .{ .a = a, .toks = toks };
    const p = try c.program();
    assert(p.globals.len >= code.specials.len);
    return p;
}
