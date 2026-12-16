//! Parses jq programs into a flat tree, following jq 1.7.1's grammar (src/parser.y) and its
//! precedence: `|`, then `,`, `//`, the assignments, `or`, `and`, the comparisons, `+ -`,
//! `* /  %`, unary minus, and the postfix forms of a term.
//!
//! An operator stack with markers for each open bracket and keyword construct replaces
//! the parser's recursion, so nesting costs stack entries. Assignments and `$name`
//! parameters become calls and bindings of the prelude here.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const lex = @import("lex.zig");
const json = @import("json.zig");
const Tag = lex.Tag;

pub const none: u32 = std.math.maxInt(u32);

pub const Kind = enum(u8) {
    identity,
    field,
    index,
    slice,
    iterate,
    optional,
    literal,
    interp,
    format,
    array,
    object,
    neg,
    pipe,
    comma,
    alt,
    binop,
    and_,
    or_,
    as,
    reduce,
    foreach,
    if_,
    try_,
    label,
    break_,
    variable,
    call,
    def,
};

/// A node. Children are node indices, `none` when absent. A list is `n` entries of
/// `lists` from `list`.
pub const Node = struct {
    kind: Kind,
    a: u32 = none,
    b: u32 = none,
    c: u32 = none,
    d: u32 = none,
    e: u32 = none,
    op: u8 = 0,
    s: Bytes = "",
    v: json.Value = .null,
    list: u32 = 0,
    n: u32 = 0,
    line: u32 = 0,
};

pub const PatKind = enum(u8) { variable, array, object };

/// A destructuring pattern. An object entry holds a key (`key`, or the node `expr`), the
/// variable it also binds (`s`), and its value pattern (`child`).
pub const Pattern = struct {
    kind: PatKind,
    s: Bytes = "",
    list: u32 = 0,
    n: u32 = 0,
};

pub const Entry = struct { key: Bytes = "", expr: u32 = none, s: Bytes = "", child: u32 = none };

pub const Tree = struct {
    nodes: []const Node,
    lists: []const u32,
    patterns: []const Pattern,
    entries: []const Entry,
    params: []const Bytes,
    root: u32,
};

pub const Error = error{ OutOfMemory, Syntax };

const prec = struct {
    const pipe: u8 = 1;
    const comma: u8 = 2;
    const alt: u8 = 3;
    const assign: u8 = 4;
    const or_: u8 = 5;
    const and_: u8 = 6;
    const cmp: u8 = 7;
    const add: u8 = 8;
    const mul: u8 = 9;
    const neg: u8 = 10;
    const post: u8 = 11;
};

const OpKind = enum(u8) {
    binary,
    neg,
    as,
    label,
    def_scope,
    try_,
    catch_,
    reduce,
    foreach,
    group,
    array,
    object,
    index,
    slice,
    call,
    if_cond,
    if_then,
    if_else,
    interp,
    reduce_args,
    def_body,
};

const Op = struct {
    kind: OpKind,
    prec: u8 = 0,
    tag: Tag = .eof,
    a: u32 = none,
    b: u32 = none,
    s: Bytes = "",
    /// Children gathered so far: call arguments, interpolation parts, object entries as
    /// key and value pairs, if clauses, reduce parts.
    items: std.ArrayList(u32) = .empty,
    params: []const Bytes = &.{},
    /// A group or interpolation that computes an object key.
    key: bool = false,
    line: u32 = 0,

    fn marker(o: Op) bool {
        return @backingInt(o.kind) >= @backingInt(OpKind.group);
    }
};

pub const Parser = struct {
    a: Allocator,
    toks: []const lex.Token,
    i: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    lists: std.ArrayList(u32) = .empty,
    patterns: std.ArrayList(Pattern) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    params: std.ArrayList(Bytes) = .empty,
    ops: std.ArrayList(Op) = .empty,
    out: std.ArrayList(u32) = .empty,
    expecting: bool = true,

    fn peek(p: *const Parser) Tag {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        return p.toks[p.i].tag;
    }

    fn peekAt(p: *const Parser, k: u32) lex.Token {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        return p.toks[@min(p.i + k, p.toks.len - 1)];
    }

    fn take(p: *Parser) lex.Token {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const t = p.toks[p.i];
        if (p.i + 1 < p.toks.len) p.i += 1;
        return t;
    }

    fn expect(p: *Parser, t: Tag) Error!lex.Token {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (p.peek() != t) return error.Syntax;
        return p.take();
    }

    fn isWord(p: *const Parser, w: Bytes) bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const t = p.toks[p.i];
        return t.tag == .ident and std.mem.eql(u8, t.text, w);
    }

    fn node(p: *Parser, n: Node) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        try p.nodes.append(p.a, n);
        assert(p.nodes.items.len > 0);
        return @intCast(p.nodes.items.len - 1);
    }

    fn list(p: *Parser, items: []const u32) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const at: u32 = @intCast(p.lists.items.len);
        try p.lists.appendSlice(p.a, items);
        assert(p.lists.items.len >= items.len);
        return at;
    }

    fn operand(p: *Parser, n: u32) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        try p.out.append(p.a, n);
        assert(p.out.items.len > 0);
        p.expecting = false;
    }

    fn popOut(p: *Parser) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        return p.out.pop() orelse error.Syntax;
    }

    fn pushOp(p: *Parser, o: Op) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (p.ops.items.len > 4096) return error.Syntax;
        try p.ops.append(p.a, o);
        assert(p.ops.items.len <= 4097);
    }

    fn top(p: *Parser) ?*Op {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (p.ops.items.len == 0) return null;
        return &p.ops.items[p.ops.items.len - 1];
    }

    fn nearestMarker(p: *Parser) ?*Op {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        var k = p.ops.items.len;
        while (k > 0) {
            k -= 1;
            if (p.ops.items[k].marker()) return &p.ops.items[k];
        }
        return null;
    }

    fn call(p: *Parser, name: Bytes, args: []const u32) Error!u32 {
        assert(name.len > 0);
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        return p.node(
            .{ .kind = .call, .s = name, .list = try p.list(args), .n = @intCast(args.len) },
        );
    }

    pub fn parse(p: *Parser) Error!Tree {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        for (0..p.toks.len * 4 + 8) |_| {
            if (p.expecting) {
                try p.term();
                continue;
            }
            if (!try p.after()) break;
        } else return error.Syntax;
        if (p.peek() != .eof) return error.Syntax;
        while (p.ops.items.len > 0) {
            if (p.top().?.marker()) return error.Syntax;
            try p.reduce();
        }
        if (p.out.items.len != 1) return error.Syntax;
        assert(p.out.items.len == 1);
        return .{
            .nodes = p.nodes.items,
            .lists = p.lists.items,
            .patterns = p.patterns.items,
            .entries = p.entries.items,
            .params = p.params.items,
            .root = p.out.items[0],
        };
    }

    /// Pops and builds the operator on top.
    fn reduce(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        var o = p.ops.pop().?;
        assert(!o.marker());
        const rhs = try p.popOut();
        const n: u32 = switch (o.kind) {
            .binary => try p.binary(o.tag, try p.popOut(), rhs),
            .neg => try p.node(.{ .kind = .neg, .a = rhs }),
            .as => if (o.items.items.len > 0)
                try p.alternatives(o.a, o.b, o.items.items, rhs)
            else
                try p.node(.{ .kind = .as, .a = o.a, .b = rhs, .c = o.b }),
            .label => try p.node(.{ .kind = .label, .s = o.s, .a = rhs }),
            .def_scope => try p.node(.{
                .kind = .def,
                .s = o.s,
                .a = o.a,
                .b = rhs,
                .list = o.b,
                .n = @intCast(o.params.len),
            }),
            .try_ => try p.node(.{ .kind = .try_, .a = rhs }),
            .catch_ => try p.node(.{ .kind = .try_, .a = o.a, .b = rhs }),
            else => return error.Syntax,
        };
        o.items.deinit(p.a);
        try p.out.append(p.a, n);
        assert(p.out.items.len > 0);
    }

    fn binary(p: *Parser, tag: Tag, lhs: u32, rhs: u32) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const simple: ?Kind = switch (tag) {
            .pipe => .pipe,
            .comma => .comma,
            .alt => .alt,
            else => null,
        };
        if (simple) |k| return p.node(.{ .kind = k, .a = lhs, .b = rhs });
        if (tag == .ident) unreachable;
        const assign: ?Bytes = switch (tag) {
            .assign => "_assign",
            .update => "_modify",
            .plus_assign => "_addeq",
            .minus_assign => "_subeq",
            .star_assign => "_muleq",
            .slash_assign => "_diveq",
            .percent_assign => "_modeq",
            .alt_assign => "_alteq",
            else => null,
        };
        if (assign) |name| return p.call(name, &.{ lhs, rhs });
        const op: u8 = switch (tag) {
            .plus => '+',
            .minus => '-',
            .star => '*',
            .slash => '/',
            .percent => '%',
            .eq => 'e',
            .ne => 'n',
            .lt => '<',
            .le => 'l',
            .gt => '>',
            .ge => 'g',
            .lbrace => 'A',
            .rbrace => 'O',
            else => return error.Syntax,
        };
        if (op == 'A') return p.node(.{ .kind = .and_, .a = lhs, .b = rhs });
        if (op == 'O') return p.node(.{ .kind = .or_, .a = lhs, .b = rhs });
        return p.node(.{ .kind = .binop, .a = lhs, .b = rhs, .op = op });
    }

    fn popAbove(p: *Parser, level: u8, left: bool) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        while (p.top()) |o| {
            if (o.marker()) return;
            if (o.prec < level or (o.prec == level and !left)) return;
            try p.reduce();
        }
    }

    /// Reduces every operator above the innermost marker and returns the marker.
    fn toMarker(p: *Parser) Error!*Op {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        while (p.top()) |o| {
            if (o.marker()) return o;
            try p.reduce();
        }
        return error.Syntax;
    }

    fn term(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const t = p.take();
        switch (t.tag) {
            .dot => {
                if (p.peek() == .string) {
                    const name = p.take().text;
                    const id = try p.node(.{ .kind = .identity });
                    return p.operand(try p.node(.{ .kind = .field, .a = id, .s = name }));
                }
                try p.operand(try p.node(.{ .kind = .identity }));
            },
            .dotdot => try p.operand(try p.call("recurse", &.{})),
            .field => {
                const id = try p.node(.{ .kind = .identity });
                try p.operand(try p.node(.{ .kind = .field, .a = id, .s = t.text }));
            },
            .number => try p.operand(
                try p.node(.{ .kind = .literal, .v = try json.literal(p.a, t.text) }),
            ),
            .string => try p.operand(try p.literalString(t.text)),
            .str_start => try p.openInterp("", t.text, false),
            .format => try p.formatTerm(t.text),
            .lparen => try p.pushOp(.{ .kind = .group }),
            .lbracket => {
                if (p.peek() == .rbracket) {
                    _ = p.take();
                    return p.operand(try p.node(.{ .kind = .literal, .v = .{ .array = &.{} } }));
                }
                try p.pushOp(.{ .kind = .array });
            },
            .lbrace => try p.openObject(),
            .minus => try p.pushOp(.{ .kind = .neg, .prec = prec.neg }),
            .variable => try p.operand(try p.variable(t)),
            .ident => try p.word(t),
            else => return error.Syntax,
        }
    }

    fn literalString(p: *Parser, s: Bytes) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        return p.node(.{ .kind = .literal, .v = .{ .string = s } });
    }

    fn variable(p: *Parser, t: lex.Token) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (std.mem.eql(u8, t.text, "__loc__")) {
            const pairs = try p.a.alloc(json.Pair, 2);
            pairs[0] = .{ .key = "file", .value = .{ .string = "<stdin>" } };
            pairs[1] = .{ .key = "line", .value = json.Value.num(@floatFromInt(t.line)) };
            return p.node(.{ .kind = .literal, .v = .{ .object = pairs } });
        }
        return p.node(.{ .kind = .variable, .s = t.text });
    }

    fn formatTerm(p: *Parser, name: Bytes) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (p.peek() == .string) return p.operand(try p.literalString(p.take().text));
        if (p.peek() == .str_start) return p.openInterp(name, p.take().text, false);
        try p.operand(try p.node(.{ .kind = .format, .s = name }));
    }

    fn openInterp(p: *Parser, format: Bytes, text: Bytes, key: bool) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        var o: Op = .{ .kind = .interp, .s = format, .key = key };
        try o.items.append(p.a, try p.literalString(text));
        try p.pushOp(o);
    }

    fn word(p: *Parser, t: lex.Token) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const eql = std.mem.eql;
        const w = t.text;
        if (eql(u8, w, "if")) return p.pushOp(.{ .kind = .if_cond });
        if (eql(u8, w, "try")) return p.pushOp(.{ .kind = .try_, .prec = prec.post });
        if (eql(u8, w, "reduce")) return p.pushOp(.{ .kind = .reduce, .prec = prec.post });
        if (eql(u8, w, "foreach")) return p.pushOp(.{ .kind = .foreach, .prec = prec.post });
        if (eql(u8, w, "def")) return p.defHead();
        if (eql(u8, w, "label")) {
            const v = try p.expect(.variable);
            _ = try p.expect(.pipe);
            return p.pushOp(.{ .kind = .label, .prec = prec.pipe, .s = v.text });
        }
        if (eql(u8, w, "break")) {
            const v = try p.expect(.variable);
            return p.operand(try p.node(.{ .kind = .break_, .s = v.text }));
        }
        for ([_]Bytes{ "then", "elif", "else", "end", "as", "catch", "and", "or" }) |k|
            if (eql(u8, w, k)) return error.Syntax;
        const words = [_]Bytes{ "null", "false", "true" };
        const values = [_]json.Value{ .null, .false, .true };
        for (words, values) |k, v| if (eql(u8, w, k) and p.peek() != .lparen) {
            return p.operand(try p.node(.{ .kind = .literal, .v = v }));
        };
        if (p.peek() == .lparen) {
            _ = p.take();
            return p.pushOp(.{ .kind = .call, .s = w, .line = t.line });
        }
        try p.operand(try p.node(.{ .kind = .call, .s = w, .line = t.line }));
    }

    fn defHead(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const name = try p.expect(.ident);
        var params: std.ArrayList(Bytes) = .empty;
        if (p.peek() == .lparen) {
            _ = p.take();
            for (0..p.toks.len) |_| {
                const t = p.take();
                if (t.tag == .variable) {
                    try params.append(p.a, try std.mem.concat(p.a, u8, &.{ "$", t.text }));
                    assert(params.items.len > 0);
                } else if (t.tag == .ident) {
                    try params.append(p.a, t.text);
                } else return error.Syntax;
                if (p.peek() == .rparen) break;
                _ = try p.expect(.semicolon);
            }
            _ = try p.expect(.rparen);
        }
        _ = try p.expect(.colon);
        try p.pushOp(.{ .kind = .def_body, .s = name.text, .params = params.items });
    }

    /// Closes a definition's body at `;` and opens its scope over the rest.
    fn closeDef(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        var body = try p.popOut();
        const def = p.ops.pop().?;
        assert(def.kind == .def_body);
        // A `$name` parameter binds the value of the filter of the same name.
        var k = def.params.len;
        while (k > 0) {
            k -= 1;
            const name = def.params[k];
            if (name[0] != '$') continue;
            const src = try p.node(.{ .kind = .call, .s = name[1..] });
            const pat = try p.pattern(.{ .kind = .variable, .s = name[1..] });
            body = try p.node(.{ .kind = .as, .a = src, .b = body, .c = pat });
        }
        const at: u32 = @intCast(p.params.items.len);
        for (def.params) |name| try p.params.append(p.a, if (name[0] == '$') name[1..] else name);
        try p.pushOp(.{
            .kind = .def_scope,
            .prec = prec.pipe,
            .s = def.s,
            .a = body,
            .b = at,
            .params = def.params,
        });
        p.expecting = true;
        if (!startsTerm(p.peek())) try p.operand(try p.node(.{ .kind = .identity }));
    }

    fn pattern(p: *Parser, pat: Pattern) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        try p.patterns.append(p.a, pat);
        return @intCast(p.patterns.items.len - 1);
    }

    /// Handles the token after an operand. Returns false at the end of the expression.
    fn after(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const t = p.peek();
        switch (t) {
            .field => {
                const name = p.take().text;
                const target = try p.popOut();
                try p.operand(try p.node(.{ .kind = .field, .a = target, .s = name }));
                return true;
            },
            .dot => {
                const next = p.peekAt(1).tag;
                if (next == .string) {
                    _ = p.take();
                    const name = p.take().text;
                    const target = try p.popOut();
                    try p.operand(try p.node(.{ .kind = .field, .a = target, .s = name }));
                    return true;
                }
                if (next != .lbracket) return error.Syntax;
                _ = p.take();
                return p.bracket();
            },
            .lbracket => return p.bracket(),
            .question => {
                _ = p.take();
                const target = try p.popOut();
                try p.operand(try p.node(.{ .kind = .optional, .a = target }));
                return true;
            },
            else => {},
        }
        p.expecting = true;
        if (binaryPrec(t)) |level| {
            _ = p.take();
            if (t == .comma) if (p.nearestMarker()) |m| if (m.kind == .object) {
                try p.objectValue();
                return true;
            };
            const left = level != prec.pipe and level != prec.alt and level != prec.assign;
            try p.popAbove(level, left);
            try p.pushOp(.{ .kind = .binary, .prec = level, .tag = t });
            return true;
        }
        return p.keyword(t);
    }

    fn keyword(p: *Parser, t: Tag) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        switch (t) {
            .semicolon => return p.semicolon(),
            .rparen => return p.closeParen(),
            .rbracket => return p.closeBracket(),
            .rbrace => return p.closeBrace(),
            .colon => {
                const m = p.nearestMarker() orelse return false;
                if (m.kind != .index) return error.Syntax;
                _ = p.take();
                const from = try p.popOutAbove();
                const mm = p.nearestMarker().?;
                mm.kind = .slice;
                mm.b = from;
                if (p.peek() == .rbracket) p.expecting = false;
                return true;
            },
            .str_mid, .str_end => return p.interpPart(t == .str_end),
            .ident => return p.wordOperator(),
            else => {
                p.expecting = false;
                return false;
            },
        }
    }

    /// Reduces to the innermost marker and pops the operand on top.
    fn popOutAbove(p: *Parser) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        _ = try p.toMarker();
        return p.popOut();
    }

    fn wordOperator(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const w = p.toks[p.i].text;
        const eql = std.mem.eql;
        if (eql(u8, w, "and") or eql(u8, w, "or")) {
            _ = p.take();
            const level = if (w[0] == 'a') prec.and_ else prec.or_;
            try p.popAbove(level, true);
            try p.pushOp(
                .{ .kind = .binary, .prec = level, .tag = if (w[0] == 'a') .lbrace else .rbrace },
            );
            return true;
        }
        if (eql(u8, w, "as")) return p.binding();
        if (eql(u8, w, "catch")) {
            _ = p.take();
            const o = p.top() orelse return error.Syntax;
            if (o.kind != .try_) return error.Syntax;
            o.kind = .catch_;
            o.a = try p.popOut();
            return true;
        }
        if (eql(u8, w, "then") or eql(u8, w, "elif") or eql(u8, w, "else") or eql(u8, w, "end"))
            return p.ifWord(w);
        p.expecting = false;
        return false;
    }

    fn ifWord(p: *Parser, w: Bytes) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = try p.toMarker();
        const value = try p.popOut();
        _ = p.take();
        switch (w[1]) {
            'h' => {
                if (m.kind != .if_cond) return error.Syntax;
                try m.items.append(p.a, value);
                assert(m.items.items.len > 0);
                m.kind = .if_then;
            },
            'l' => {
                if (m.kind != .if_then) return error.Syntax;
                try m.items.append(p.a, value);
                m.kind = if (w[2] == 'i') .if_cond else .if_else;
            },
            else => {
                if (m.kind != .if_then and m.kind != .if_else) return error.Syntax;
                try m.items.append(p.a, value);
                const has_else = m.kind == .if_else;
                const items = m.items.items;
                var rest: u32 = if (has_else) items[items.len - 1] else none;
                var k: u32 = @intCast(if (has_else) items.len - 1 else items.len);
                while (k >= 2) : (k -= 2) {
                    rest = try p.node(
                        .{ .kind = .if_, .a = items[k - 2], .b = items[k - 1], .c = rest },
                    );
                }
                _ = p.ops.pop();
                try p.operand(rest);
                return true;
            },
        }
        p.expecting = true;
        return true;
    }

    fn bracket(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        _ = p.take();
        const target = try p.popOut();
        if (p.peek() == .rbracket) {
            _ = p.take();
            try p.operand(try p.node(.{ .kind = .iterate, .a = target }));
            return true;
        }
        if (p.peek() == .colon) {
            _ = p.take();
            try p.pushOp(.{ .kind = .slice, .a = target, .b = none });
        } else try p.pushOp(.{ .kind = .index, .a = target });
        p.expecting = true;
        return true;
    }

    fn closeBracket(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = p.nearestMarker() orelse return false;
        if (m.kind != .index and m.kind != .slice and m.kind != .array) return error.Syntax;
        // In `.[e:]` the bound after the colon is missing.
        const missing = m.kind == .slice and p.toks[p.i - 1].tag == .colon;
        _ = p.take();
        const kind = m.kind;
        const target = m.a;
        const from = m.b;
        const value: u32 = if (missing) none else try p.popOutAbove();
        _ = p.ops.pop();
        const n: u32 = switch (kind) {
            .index => try p.node(.{ .kind = .index, .a = target, .b = value }),
            .slice => try p.node(.{ .kind = .slice, .a = target, .b = from, .c = value }),
            else => try p.node(.{ .kind = .array, .a = value }),
        };
        try p.operand(n);
        return true;
    }

    fn closeParen(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = p.nearestMarker() orelse return false;
        switch (m.kind) {
            .group => {
                _ = p.take();
                const value = try p.popOutAbove();
                const key = p.nearestMarker().?.key;
                _ = p.ops.pop();
                if (key) return p.objectKey(value);
                try p.operand(value);
            },
            .call => {
                _ = p.take();
                const value = try p.popOutAbove();
                const mm = p.nearestMarker().?;
                try mm.items.append(p.a, value);
                assert(mm.items.items.len > 0);
                const n = try p.call(mm.s, mm.items.items);
                _ = p.ops.pop();
                try p.operand(n);
            },
            .reduce_args => {
                _ = p.take();
                const value = try p.popOutAbove();
                const mm = p.nearestMarker().?;
                try mm.items.append(p.a, value);
                const n = try p.reduceNode(mm);
                _ = p.ops.pop();
                try p.operand(n);
            },
            else => return error.Syntax,
        }
        return true;
    }

    fn reduceNode(p: *Parser, m: *Op) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const parts = m.items.items;
        if (m.tag == .star) {
            if (parts.len != 2) return error.Syntax;
            assert(parts.len == 2);
            return p.node(.{ .kind = .reduce, .a = m.a, .b = parts[0], .c = parts[1], .d = m.b });
        }
        if (parts.len != 2 and parts.len != 3) return error.Syntax;
        return p.node(.{
            .kind = .foreach,
            .a = m.a,
            .b = parts[0],
            .c = parts[1],
            .d = m.b,
            .e = if (parts.len == 3) parts[2] else none,
        });
    }

    fn semicolon(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = p.nearestMarker() orelse return false;
        switch (m.kind) {
            .call, .reduce_args => {
                _ = p.take();
                const value = try p.popOutAbove();
                try p.nearestMarker().?.items.append(p.a, value);
                p.expecting = true;
            },
            .def_body => {
                _ = p.take();
                _ = try p.toMarker();
                try p.closeDef();
            },
            else => return error.Syntax,
        }
        return true;
    }

    fn binding(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        _ = p.take();
        const source = try p.popOut();
        const pat = try p.parsePattern();
        if (p.top()) |o| if (o.kind == .reduce or o.kind == .foreach) {
            _ = try p.expect(.lparen);
            const tag: Tag = if (o.kind == .reduce) .star else .slash;
            _ = p.ops.pop();
            try p.pushOp(.{ .kind = .reduce_args, .tag = tag, .a = source, .b = pat });
            p.expecting = true;
            return true;
        };
        var alts: std.ArrayList(u32) = .empty;
        for (0..p.toks.len) |_| {
            if (p.peek() != .alt_destructure) break;
            _ = p.take();
            try alts.append(p.a, try p.parsePattern());
            assert(alts.items.len > 0);
        }
        _ = try p.expect(.pipe);
        try p.pushOp(.{ .kind = .as, .prec = prec.pipe, .a = source, .b = pat, .items = alts });
        p.expecting = true;
        return true;
    }

    /// Builds `source as P1 ?// P2 ... | body`: every variable of every pattern starts as
    /// null, and an error under one alternative but the last tries the next one.
    fn alternatives(p: *Parser, source: u32, first: u32, rest: []const u32, body: u32) Error!u32 {
        assert(rest.len > 0);
        assert(first < p.patterns.items.len);
        const value = try p.node(.{ .kind = .variable, .s = "__alt_v" });
        const input = try p.node(.{ .kind = .variable, .s = "__alt_in" });
        var chain = try p.node(.{ .kind = .as, .a = value, .b = body, .c = rest[rest.len - 1] });
        var k: u32 = @intCast(rest.len);
        while (k > 0) : (k -= 1) {
            const pat = if (k == 1) first else rest[k - 2];
            const next = try p.node(.{ .kind = .pipe, .a = input, .b = chain });
            const bind = try p.node(.{ .kind = .as, .a = value, .b = body, .c = pat });
            chain = try p.node(.{ .kind = .try_, .a = bind, .b = next });
        }
        const id = try p.node(.{ .kind = .identity });
        const keep = try p.pattern(.{ .kind = .variable, .s = "__alt_in" });
        chain = try p.node(.{ .kind = .as, .a = id, .b = chain, .c = keep });
        const hold = try p.pattern(.{ .kind = .variable, .s = "__alt_v" });
        chain = try p.node(.{ .kind = .as, .a = source, .b = chain, .c = hold });
        const nul = try p.node(.{ .kind = .literal });
        var work: std.ArrayList(u32) = .empty;
        try work.append(p.a, first);
        assert(work.items.len > 0);
        try work.appendSlice(p.a, rest);
        for (0..p.patterns.items.len * 4 + 8) |_| {
            const i = work.pop() orelse break;
            const pt = p.patterns.items[i];
            switch (pt.kind) {
                .variable => {
                    const v = try p.pattern(.{ .kind = .variable, .s = pt.s });
                    chain = try p.node(.{ .kind = .as, .a = nul, .b = chain, .c = v });
                },
                .array => try work.appendSlice(p.a, p.lists.items[pt.list..][0..pt.n]),
                .object => for (p.lists.items[pt.list..][0..pt.n]) |ei| {
                    const e = p.entries.items[ei];
                    if (e.s.len > 0) {
                        const v = try p.pattern(.{ .kind = .variable, .s = e.s });
                        chain = try p.node(.{ .kind = .as, .a = nul, .b = chain, .c = v });
                    }
                    if (e.child != none) try work.append(p.a, e.child);
                },
            }
        }
        return chain;
    }

    fn interpPart(p: *Parser, end: bool) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = p.nearestMarker() orelse return error.Syntax;
        if (m.kind != .interp) return error.Syntax;
        const text = p.take().text;
        const value = try p.popOutAbove();
        const mm = p.nearestMarker().?;
        try mm.items.append(p.a, value);
        assert(mm.items.items.len > 0);
        try mm.items.append(p.a, try p.literalString(text));
        if (!end) {
            p.expecting = true;
            return true;
        }
        const items = mm.items.items;
        const n = try p.node(.{
            .kind = .interp,
            .s = mm.s,
            .list = try p.list(items),
            .n = @intCast(items.len),
        });
        const key = mm.key;
        _ = p.ops.pop();
        if (key) return p.objectKey(n);
        try p.operand(n);
        return true;
    }

    fn openObject(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        if (p.peek() == .rbrace) {
            _ = p.take();
            return p.operand(try p.node(.{ .kind = .literal, .v = .{ .object = &.{} } }));
        }
        try p.pushOp(.{ .kind = .object });
        try p.keyStart();
    }

    /// Reads an object key, and either a shorthand entry or the `:` before a value.
    fn keyStart(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const t = p.take();
        switch (t.tag) {
            .ident => _ = try p.objectKey(try p.literalString(t.text)),
            .variable => {
                const key = try p.literalString(t.text);
                if (p.peek() == .colon) return error.Syntax;
                return p.shorthand(key, try p.variable(t));
            },
            .string => _ = try p.objectKey(try p.literalString(t.text)),
            .format => {
                if (p.peek() == .string) {
                    _ = try p.objectKey(try p.literalString(p.take().text));
                    return;
                }
                if (p.peek() != .str_start) return error.Syntax;
                try p.openInterp(t.text, p.take().text, true);
                p.expecting = true;
            },
            .str_start => {
                try p.openInterp("", t.text, true);
                p.expecting = true;
            },
            .lparen => {
                try p.pushOp(.{ .kind = .group, .key = true });
                p.expecting = true;
            },
            else => return error.Syntax,
        }
    }

    /// Follows a key with `: value`, or makes the shorthand `{key}` entry.
    fn objectKey(p: *Parser, key: u32) Error!bool {
        assert(p.i < p.toks.len);
        if (p.peek() == .colon) {
            _ = p.take();
            const m = p.nearestMarker().?;
            assert(m.kind == .object);
            try m.items.append(p.a, key);
            p.expecting = true;
            return true;
        }
        const id = try p.node(.{ .kind = .identity });
        try p.shorthand(key, try p.node(.{ .kind = .index, .a = id, .b = key }));
        return true;
    }

    fn shorthand(p: *Parser, key: u32, value: u32) Error!void {
        assert(p.i < p.toks.len);
        const m = p.nearestMarker().?;
        assert(m.kind == .object);
        try m.items.append(p.a, key);
        try m.items.append(p.a, value);
        p.expecting = false;
        try p.out.append(p.a, none);
    }

    /// Ends an object entry's value at `,` and reads the next key.
    fn objectValue(p: *Parser) Error!void {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const value = try p.popOutAbove();
        const m = p.nearestMarker().?;
        if (value != none) try m.items.append(p.a, value);
        if (m.items.items.len % 2 != 0) return error.Syntax;
        try p.keyStart();
    }

    fn closeBrace(p: *Parser) Error!bool {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const m = p.nearestMarker() orelse return false;
        if (m.kind != .object) return error.Syntax;
        _ = p.take();
        const value = try p.popOutAbove();
        const mm = p.nearestMarker().?;
        if (value != none) try mm.items.append(p.a, value);
        const items = mm.items.items;
        if (items.len % 2 != 0) return error.Syntax;
        const n = try p.node(.{
            .kind = .object,
            .list = try p.list(items),
            .n = @intCast(items.len / 2),
        });
        _ = p.ops.pop();
        try p.operand(n);
        return true;
    }

    /// Parses a destructuring pattern with an explicit stack of open brackets.
    fn parsePattern(p: *Parser) Error!u32 {
        assert(p.i < p.toks.len);
        assert(p.toks.len > 0);
        const Open = struct { array: bool, items: std.ArrayList(u32) = .empty, entry: Entry = .{} };
        var stack: std.ArrayList(Open) = .empty;
        for (0..p.toks.len + 1) |_| {
            var done: ?u32 = null;
            const t = p.take();
            switch (t.tag) {
                .variable => {
                    if (stack.items.len > 0 and !stack.items[stack.items.len - 1].array) {
                        const o = &stack.items[stack.items.len - 1];
                        if (o.entry.key.len == 0 and o.entry.expr == none) {
                            o.entry = .{ .key = t.text, .s = t.text };
                            if (p.peek() == .colon) {
                                _ = p.take();
                                continue;
                            }
                            done = none;
                        }
                    }
                    if (done == null) done = try p.pattern(.{ .kind = .variable, .s = t.text });
                },
                .lbracket => {
                    try stack.append(p.a, .{ .array = true });
                    continue;
                },
                .lbrace => {
                    try stack.append(p.a, .{ .array = false });
                    continue;
                },
                .ident, .string => {
                    if (stack.items.len == 0) return error.Syntax;
                    if (stack.items[stack.items.len - 1].array) return error.Syntax;
                    stack.items[stack.items.len - 1].entry = .{ .key = t.text };
                    _ = try p.expect(.colon);
                    continue;
                },
                else => return error.Syntax,
            }
            var value = done.?;
            for (0..stack.items.len + 1) |_| {
                if (stack.items.len == 0) return value;
                const o = &stack.items[stack.items.len - 1];
                if (o.array) {
                    try o.items.append(p.a, value);
                } else {
                    var e = o.entry;
                    e.child = value;
                    try p.entries.append(p.a, e);
                    try o.items.append(p.a, @intCast(p.entries.items.len - 1));
                    o.entry = .{};
                }
                const close: Tag = if (o.array) .rbracket else .rbrace;
                if (p.peek() == .comma) {
                    _ = p.take();
                    break;
                }
                _ = try p.expect(close);
                const items = o.items.items;
                value = try p.pattern(.{
                    .kind = if (o.array) .array else .object,
                    .list = try p.list(items),
                    .n = @intCast(items.len),
                });
                _ = stack.pop();
            }
        }
        return error.Syntax;
    }
};

fn binaryPrec(t: Tag) ?u8 {
    return switch (t) {
        .pipe => prec.pipe,
        .comma => prec.comma,
        .alt => prec.alt,
        .assign, .update, .plus_assign, .minus_assign => prec.assign,
        .star_assign, .slash_assign, .percent_assign, .alt_assign => prec.assign,
        .eq, .ne, .lt, .le, .gt, .ge => prec.cmp,
        .plus, .minus => prec.add,
        .star, .slash, .percent => prec.mul,
        else => null,
    };
}

fn startsTerm(t: Tag) bool {
    return switch (t) {
        .dot, .dotdot, .field, .number, .string, .str_start, .format => true,
        .lparen, .lbracket, .lbrace, .minus, .variable, .ident => true,
        else => false,
    };
}

pub fn parse(a: Allocator, src: Bytes) Error!Tree {
    assert(src.len <= max_len);
    const toks = try lex.tokenize(a, src);
    var p: Parser = .{ .a = a, .toks = toks };
    const tree = try p.parse();
    assert(tree.root < tree.nodes.len);
    return tree;
}
