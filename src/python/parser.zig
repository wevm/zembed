//! A recursive descent parser for Python 3.14's grammar, from tokens to the syntax tree in
//! `ast.zig`. It follows the precedence of CPython's PEG grammar (`Grammar/python.gram`) and
//! decodes string literals, including f-strings, whose replacement fields it parses again.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const typeparams = @import("typeparams.zig");
const lexer = @import("lexer.zig");
const strings = @import("literal.zig");

const Allocator = std.mem.Allocator;
const Token = lexer.Token;
const Expr = ast.Expr;
const Stmt = ast.Stmt;

pub const Error = lexer.Error;

const keywords = [_][]const u8{
    "False",   "None",     "True",     "and",    "as",   "assert", "async",  "await",
    "break",   "class",    "continue", "def",    "del",  "elif",   "else",   "except",
    "finally", "for",      "from",     "global", "if",   "import", "in",     "is",
    "lambda",  "nonlocal", "not",      "or",     "pass", "raise",  "return", "try",
    "while",   "with",     "yield",
};

pub fn isKeyword(name: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// The error of a `break`, `continue` or `return` that would leave an `except*` clause.
const star_exit = "'break', 'continue' and 'return' cannot appear in an except* block";

pub const Parser = struct {
    gpa: Allocator,
    lex: lexer.Lexer,
    tok: Token,
    ahead: ?Token = null,
    /// Nesting of function bodies, for `return`, `yield` and `await` checks.
    functions: u32 = 0,
    /// The expression nesting being parsed, bounded by `ast.max_nest`.
    nest: u32 = 0,
    loops: u32 = 0,
    /// Directly inside an `except*` clause body, which `break`, `continue` and `return` may
    /// not leave. A loop, function or class body inside it clears it.
    star_block: bool = false,
    /// Inside a t-string, whose errors name it in place of an f-string.
    template: bool = false,
    /// Build the tree `ast.parse` returns: keep type parameters, type aliases, t-strings and
    /// starred annotations as written, and leave the checks CPython's compiler makes, such as
    /// `'return' outside function`, to the compiler.
    ast_mode: bool = false,
    /// The end of the last token consumed that is not a newline, indent or dedent, which
    /// ends the node built next.
    last_line: u32 = 1,
    last_col: u32 = 0,
    /// The byte offset in the source just past that token.
    last_end: u32 = 0,
    /// The module imports `annotations` from `__future__`, so annotations stay their source
    /// text (PEP 563).
    future_annotations: bool = false,

    /// A node's start: the line and column of its first token.
    pub const Pos = struct { line: u32, col: u32 };

    /// A parser of `src`, which `begin` readies by reading the first token.
    pub fn init(gpa: Allocator, src: []const u8) Parser {
        return .{ .gpa = gpa, .lex = .init(src), .tok = .{ .kind = .end, .text = "", .line = 1, .col = 0 } };
    }

    /// Reads the first token. A failure keeps the lexer's message for `message`.
    pub fn begin(p: *Parser) Error!void {
        // The lexer starts past a UTF-8 byte order mark.
        const bom = std.mem.startsWith(u8, p.lex.src, "\xEF\xBB\xBF");
        assert(p.lex.pos == @as(u32, if (bom) 3 else 0));
        p.tok = try p.lex.next();
        assert(p.tok.line >= 1);
    }

    pub fn message(p: *const Parser) []const u8 {
        return if (p.lex.message.len != 0) p.lex.message else "invalid syntax";
    }

    /// The 1-based byte column of the error, or 0 when the error names only its line.
    pub fn errorCol(p: *const Parser) u32 {
        return if (p.lex.error_line != 0) p.lex.error_col else p.tok.col + 1;
    }

    pub fn errorLine(p: *const Parser) u32 {
        return if (p.lex.error_line != 0) p.lex.error_line else p.tok.line;
    }

    /// Enters one level of expression nesting, refused past `ast.max_nest`.
    fn deeper(p: *Parser) Error!void {
        p.nest += 1;
        if (p.nest > ast.max_nest) return p.fail(ast.too_complex);
    }

    fn fail(p: *Parser, text: []const u8) Error {
        if (p.lex.message.len == 0) {
            p.lex.message = if (p.template and std.mem.startsWith(u8, text, "f-string"))
                try std.mem.concat(p.gpa, u8, &.{ "t", text[1..] })
            else
                text;
            p.lex.error_line = p.tok.line;
            p.lex.error_col = p.tok.col + 1;
        }
        return error.SyntaxError;
    }

    fn advance(p: *Parser) Error!Token {
        const t = p.tok;
        switch (t.kind) {
            .name, .number, .string, .op => {
                p.last_line = t.end_line;
                p.last_col = t.end_col;
                p.last_end = p.offsetAfter(t);
            },
            .newline, .indent, .dedent, .end => {},
        }
        if (p.ahead) |a| {
            p.tok = a;
            p.ahead = null;
        } else p.tok = try p.lex.next();
        return t;
    }

    fn peek(p: *Parser) Error!Token {
        if (p.ahead == null) p.ahead = try p.lex.next();
        return p.ahead.?;
    }

    fn isOp(p: *const Parser, text: []const u8) bool {
        return p.tok.kind == .op and std.mem.eql(u8, p.tok.text, text);
    }

    fn isWord(p: *const Parser, text: []const u8) bool {
        return p.tok.kind == .name and std.mem.eql(u8, p.tok.text, text);
    }

    fn takeOp(p: *Parser, text: []const u8) Error!bool {
        if (!p.isOp(text)) return false;
        _ = try p.advance();
        return true;
    }

    fn takeWord(p: *Parser, text: []const u8) Error!bool {
        if (!p.isWord(text)) return false;
        _ = try p.advance();
        return true;
    }

    fn expectOp(p: *Parser, text: []const u8) Error!void {
        if (!try p.takeOp(text)) {
            const after: Pos = .{ .line = p.last_line, .col = p.last_col };
            if (std.mem.eql(u8, text, ":")) return p.failPos(after, "expected ':'");
            return p.fail("invalid syntax");
        }
    }

    fn expectWord(p: *Parser, text: []const u8) Error!void {
        if (!try p.takeWord(text)) return p.fail("invalid syntax");
    }

    fn identifier(p: *Parser) Error![]const u8 {
        if (p.tok.kind != .name or isKeyword(p.tok.text)) return p.fail("invalid syntax");
        return (try p.advance()).text;
    }

    /// Fails with `text` at `pos`, the start of the node it names, as CPython reports it.
    fn failPos(p: *Parser, pos: Pos, text: []const u8) Error {
        assert(pos.line >= 1);
        const first = p.lex.message.len == 0;
        const err = p.fail(text);
        if (first) {
            p.lex.error_line = pos.line;
            p.lex.error_col = pos.col + 1;
        }
        return err;
    }

    /// The byte offset in the source just past `t`, or 0 for text from elsewhere.
    fn offsetAfter(p: *const Parser, t: Token) u32 {
        const base = @intFromPtr(p.lex.src.ptr);
        const at_byte = @intFromPtr(t.text.ptr);
        if (at_byte < base or at_byte + t.text.len > base + p.lex.src.len) return 0;
        const end: u32 = @intCast(at_byte - base + t.text.len);
        assert(end <= p.lex.src.len);
        return end;
    }

    /// An annotation, which `from __future__ import annotations` keeps as its source text.
    fn annotationExpr(p: *Parser) Error!*Expr {
        const line = p.here();
        const start = p.offsetAfter(p.tok) -| @as(u32, @intCast(p.tok.text.len));
        const e = try p.expression();
        if (!p.future_annotations or p.ast_mode or p.last_end <= start) return e;
        const source = p.lex.src[start..p.last_end];
        assert(source.len > 0);
        return p.new(line, .{ .constant = .{ .str = source } });
    }

    fn here(p: *const Parser) Pos {
        return .{ .line = p.tok.line, .col = p.tok.col };
    }

    fn at(t: Token) Pos {
        return .{ .line = t.line, .col = t.col };
    }

    /// Where a node that starts with `e` starts, which includes the parentheses around it.
    fn startOf(e: *const Expr) Pos {
        if (e.parens) return .{ .line = e.paren_line, .col = e.paren_col };
        return .{ .line = e.line, .col = e.span.col };
    }

    /// The span from `start` to the end of the last token consumed.
    fn spanFrom(p: *const Parser, start: Pos) ast.Span {
        assert(start.line != 0);
        assert(p.last_line != 0);
        return .{ .col = start.col, .end_line = p.last_line, .end_col = p.last_col };
    }

    fn new(p: *Parser, start: Pos, kind: @FieldType(Expr, "kind")) Error!*Expr {
        const e = try p.gpa.create(Expr);
        e.* = .{ .line = start.line, .span = p.spanFrom(start), .kind = kind };
        return e;
    }

    fn stmt(p: *Parser, start: Pos, kind: @FieldType(Stmt, "kind")) Error!*Stmt {
        const s = try p.gpa.create(Stmt);
        s.* = .{ .line = start.line, .span = p.spanFrom(start), .kind = kind };
        return s;
    }

    pub fn module(p: *Parser) Error!ast.Module {
        var body: std.ArrayList(*Stmt) = .empty;
        while (p.tok.kind != .end) {
            if (p.tok.kind == .newline) {
                _ = try p.advance();
                continue;
            }
            if (p.tok.kind == .indent) {
                p.fail("unexpected indent") catch {};
                return error.IndentationError;
            }
            try p.statement(&body);
        }
        return .{ .body = body.items };
    }

    /// A signature for `compile(..., "func_type")`: `(int, str) -> bool`.
    pub fn funcType(p: *Parser) Error!@import("astencode.zig").Root {
        try p.expectOp("(");
        var args: std.ArrayList(*Expr) = .empty;
        while (!p.isOp(")")) {
            try args.append(p.gpa, try p.expression());
            if (!try p.takeOp(",")) break;
        }
        try p.expectOp(")");
        try p.expectOp("->");
        const returns = try p.expression();
        assert(p.last_line >= returns.line);
        return .{ .func_type = .{ .argtypes = args.items, .returns = returns } };
    }

    /// Parse one statement, which a simple line may hold several of, into `out`.
    fn statement(p: *Parser, out: *std.ArrayList(*Stmt)) Error!void {
        if (p.tok.kind == .name) {
            if (try p.compound()) |s| return out.append(p.gpa, s);
        } else if (p.isOp("@")) {
            return out.append(p.gpa, try p.decorated());
        }
        while (true) {
            try out.append(p.gpa, try p.simple());
            if (!try p.takeOp(";")) break;
            if (p.tok.kind == .newline) break;
        }
        if (p.tok.kind != .newline) return p.fail("invalid syntax");
        _ = try p.advance();
    }

    fn block(p: *Parser) Error![]*Stmt {
        try p.expectOp(":");
        var body: std.ArrayList(*Stmt) = .empty;
        if (p.tok.kind != .newline) {
            while (true) {
                try body.append(p.gpa, try p.simple());
                if (!try p.takeOp(";")) break;
                if (p.tok.kind == .newline) break;
            }
            if (p.tok.kind != .newline) return p.fail("invalid syntax");
            _ = try p.advance();
            return body.items;
        }
        _ = try p.advance();
        if (p.tok.kind != .indent) return p.fail("expected an indented block");
        _ = try p.advance();
        while (p.tok.kind != .dedent and p.tok.kind != .end) {
            if (p.tok.kind == .newline) {
                _ = try p.advance();
                continue;
            }
            try p.statement(&body);
        }
        if (p.tok.kind == .dedent) _ = try p.advance();
        assert(body.items.len != 0);
        return body.items;
    }

    fn compound(p: *Parser) Error!?*Stmt {
        const word = p.tok.text;
        const line = p.here();
        if (std.mem.eql(u8, word, "if")) return try p.ifStmt();
        if (std.mem.eql(u8, word, "while")) return try p.whileStmt();
        if (std.mem.eql(u8, word, "for")) return try p.forStmt(false, line);
        if (std.mem.eql(u8, word, "try")) return try p.tryStmt();
        if (std.mem.eql(u8, word, "with")) return try p.withStmt(false, line);
        if (std.mem.eql(u8, word, "def")) return try p.funcDef(&.{}, false, line);
        if (std.mem.eql(u8, word, "class")) return try p.classDef(&.{}, line);
        if (std.mem.eql(u8, word, "async")) {
            const next_tok = try p.peek();
            if (next_tok.kind != .name) return null;
            _ = try p.advance();
            if (p.isWord("def")) return try p.funcDef(&.{}, true, line);
            if (p.isWord("for")) return try p.forStmt(true, line);
            if (p.isWord("with")) return try p.withStmt(true, line);
            return p.fail("invalid syntax");
        }
        if (std.mem.eql(u8, word, "match")) return p.matchStmt();
        return null;
    }

    fn decorated(p: *Parser) Error!*Stmt {
        var decorators: std.ArrayList(*Expr) = .empty;
        const line = p.here();
        while (try p.takeOp("@")) {
            try decorators.append(p.gpa, try p.namedExpression());
            if (p.tok.kind != .newline) return p.fail("invalid syntax");
            _ = try p.advance();
        }
        // CPython's tree starts a decorated definition at its keyword, and its code at the
        // first decorator.
        const start = if (p.ast_mode) p.here() else line;
        if (p.isWord("def")) return p.funcDef(decorators.items, false, start);
        if (p.isWord("class")) return p.classDef(decorators.items, start);
        if (try p.takeWord("async")) {
            if (p.isWord("def")) return p.funcDef(decorators.items, true, start);
        }
        return p.fail("invalid syntax");
    }

    fn ifStmt(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        const cond = try p.namedExpression();
        const body = try p.block();
        var else_body: []*Stmt = &.{};
        if (p.isWord("elif")) {
            const nested = try p.ifStmt();
            else_body = try p.gpa.dupe(*Stmt, &.{nested});
        } else if (try p.takeWord("else")) {
            else_body = try p.block();
        }
        return p.stmt(line, .{ .@"if" = .{ .cond = cond, .body = body, .else_body = else_body } });
    }

    fn whileStmt(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        const cond = try p.namedExpression();
        p.loops += 1;
        const star_block = p.star_block;
        p.star_block = false;
        const body = try p.block();
        p.star_block = star_block;
        p.loops -= 1;
        const else_body = if (try p.takeWord("else")) try p.block() else @as([]*Stmt, &.{});
        return p.stmt(line, .{ .@"while" = .{ .cond = cond, .body = body, .else_body = else_body } });
    }

    fn forStmt(p: *Parser, is_async: bool, line: Pos) Error!*Stmt {
        _ = try p.advance();
        const for_target = try p.targetList();
        try p.expectWord("in");
        const iter = try p.starExpressions();
        p.loops += 1;
        const star_block = p.star_block;
        p.star_block = false;
        const body = try p.block();
        p.star_block = star_block;
        p.loops -= 1;
        const else_body = if (try p.takeWord("else")) try p.block() else @as([]*Stmt, &.{});
        return p.stmt(line, .{ .@"for" = .{
            .target = for_target,
            .iter = iter,
            .body = body,
            .else_body = else_body,
            .is_async = is_async,
        } });
    }

    fn tryStmt(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        const body = try p.block();
        var handlers: std.ArrayList(ast.Handler) = .empty;
        var star = false;
        while (p.isWord("except")) {
            const hline = at(try p.advance());
            const this_star = try p.takeOp("*");
            if (handlers.items.len > 0 and this_star != star) {
                const both = "cannot have both 'except' and 'except*' on the same 'try'";
                return p.failAt(both, hline.line);
            }
            star = this_star;
            var h: ast.Handler = .{ .type = null, .name = null, .body = &.{}, .line = hline.line };
            if (star and p.isOp(":")) return p.fail("expected one or more exception types");
            if (!p.isOp(":")) {
                h.type = try p.expression();
                if (p.isOp(",")) {
                    var items: std.ArrayList(*Expr) = .empty;
                    try items.append(p.gpa, h.type.?);
                    while (try p.takeOp(",")) try items.append(p.gpa, try p.expression());
                    h.type = try p.new(startOf(items.items[0]), .{ .tuple = items.items });
                }
                if (try p.takeWord("as")) h.name = try p.identifier();
            }
            const star_block = p.star_block;
            p.star_block = star;
            h.body = try p.block();
            p.star_block = star_block;
            h.span = p.spanFrom(hline);
            try handlers.append(p.gpa, h);
        }
        const else_body = if (handlers.items.len > 0 and try p.takeWord("else")) try p.block() else @as([]*Stmt, &.{});
        const final = if (try p.takeWord("finally")) try p.block() else @as([]*Stmt, &.{});
        if (handlers.items.len == 0 and final.len == 0) return p.fail("expected 'except' or 'finally' block");
        return p.stmt(line, .{ .@"try" = .{
            .body = body,
            .handlers = handlers.items,
            .else_body = else_body,
            .final = final,
            .star = star,
        } });
    }

    fn withStmt(p: *Parser, is_async: bool, line: Pos) Error!*Stmt {
        _ = try p.advance();
        var items: std.ArrayList(ast.WithItem) = .empty;
        const paren = p.isOp("(") and try p.parenthesizedWith(&items);
        if (!paren) {
            while (true) {
                try items.append(p.gpa, try p.withItem());
                if (!try p.takeOp(",")) break;
            }
        }
        const body = try p.block();
        return p.stmt(line, .{ .with = .{ .items = items.items, .body = body, .is_async = is_async } });
    }

    // `with (a as b, c):` groups its items. A parenthesized expression is one item instead.
    fn parenthesizedWith(p: *Parser, items: *std.ArrayList(ast.WithItem)) Error!bool {
        const save_lex = p.lex;
        const save_tok = p.tok;
        const save_ahead = p.ahead;
        _ = try p.advance();
        var ok = true;
        while (!p.isOp(")")) {
            const item = p.withItem() catch {
                ok = false;
                break;
            };
            try items.append(p.gpa, item);
            if (!try p.takeOp(",")) break;
        }
        if (ok and try p.takeOp(")") and p.isOp(":")) return true;
        items.clearRetainingCapacity();
        p.lex = save_lex;
        p.tok = save_tok;
        p.ahead = save_ahead;
        return false;
    }

    fn withItem(p: *Parser) Error!ast.WithItem {
        const context = try p.expression();
        const vars = if (try p.takeWord("as")) try p.target() else null;
        return .{ .context = context, .vars = vars };
    }

    fn funcDef(p: *Parser, decorators: []*Expr, is_async: bool, line: Pos) Error!*Stmt {
        _ = try p.advance();
        const name = try p.identifier();
        if (std.mem.eql(u8, name, "__debug__")) return p.fail("cannot assign to __debug__");
        const tparams: []ast.TypeParam = if (p.isOp("[")) try p.typeParams() else &.{};
        try p.expectOp("(");
        const args = try p.parameters(")", true);
        try p.expectOp(")");
        const returns = if (try p.takeOp("->")) try p.annotationExpr() else null;
        const loops = p.loops;
        const star_block = p.star_block;
        p.loops = 0;
        p.star_block = false;
        p.functions += 1;
        const body = try p.block();
        p.functions -= 1;
        p.loops = loops;
        p.star_block = star_block;
        const keep = tparams.len == 0 or p.ast_mode;
        const def = try p.stmt(line, .{ .function = .{
            .name = name,
            .args = args,
            .body = body,
            .decorators = if (keep) decorators else &.{},
            .returns = returns,
            .is_async = is_async,
            .type_params = if (p.ast_mode) tparams else &.{},
        } });
        if (keep) return def;
        return typeparams.wrap(p.gpa, tparams, def, decorators);
    }

    /// A type parameter list after a function or class name, through its `]` (PEP 695).
    fn typeParams(p: *Parser) Error![]typeparams.Param {
        try p.expectOp("[");
        var list: std.ArrayList(typeparams.Param) = .empty;
        while (!p.isOp("]")) {
            const line = p.here();
            const kind: typeparams.Param.Kind = if (try p.takeOp("**"))
                .paramspec
            else if (try p.takeOp("*")) .typevartuple else .typevar;
            const name = try p.identifier();
            for (list.items) |prev| if (std.mem.eql(u8, prev.name, name)) {
                return p.fail(try p.gpa.print("duplicate type parameter '{s}'", .{name}));
            };
            const bound_at = p.here();
            const bound = if (try p.takeOp(":")) try p.expression() else null;
            if (bound) |b| if (kind != .typevar) {
                const what = if (b.kind == .tuple) "constraints" else "bound";
                const who = if (kind == .paramspec) "ParamSpec" else "TypeVarTuple";
                return p.failPos(bound_at, try p.gpa.print("cannot use {s} with {s}", .{ what, who }));
            };
            var default: ?*Expr = null;
            if (try p.takeOp("=")) {
                if (kind != .typevartuple and p.isOp("*")) return p.fail("invalid syntax");
                default = if (kind == .typevartuple and p.isOp("*"))
                    try p.starredItem()
                else
                    try p.expression();
            }
            if (default == null) for (list.items) |prev| {
                if (prev.default == null) continue;
                const fmt = "non-default type parameter '{s}' follows default type parameter";
                return p.fail(try p.gpa.print(fmt, .{name}));
            };
            try list.append(p.gpa, .{
                .name = name,
                .kind = kind,
                .bound = bound,
                .default = default,
                .line = line.line,
                .span = p.spanFrom(line),
            });
            if (!try p.takeOp(",")) break;
        }
        try p.expectOp("]");
        if (list.items.len == 0) return p.fail("Type parameter list cannot be empty");
        return list.items;
    }

    fn classDef(p: *Parser, decorators: []*Expr, line: Pos) Error!*Stmt {
        _ = try p.advance();
        const name = try p.identifier();
        if (std.mem.eql(u8, name, "__debug__")) return p.fail("cannot assign to __debug__");
        const tparams: []ast.TypeParam = if (p.isOp("[")) try p.typeParams() else &.{};
        var bases: []*Expr = &.{};
        var kws: []ast.Keyword = &.{};
        const paren = p.here();
        if (try p.takeOp("(")) {
            try p.callArguments(paren, &bases, &kws);
        }
        const loops = p.loops;
        const functions = p.functions;
        const star_block = p.star_block;
        p.loops = 0;
        p.functions = 0;
        p.star_block = false;
        const body = try p.block();
        p.loops = loops;
        p.functions = functions;
        p.star_block = star_block;
        const keep = tparams.len == 0 or p.ast_mode;
        const class = try p.stmt(line, .{ .class = .{
            .name = name,
            .bases = bases,
            .keywords = kws,
            .body = body,
            .decorators = if (keep) decorators else &.{},
            .type_params = if (p.ast_mode) tparams else &.{},
        } });
        if (keep) return class;
        return typeparams.wrap(p.gpa, tparams, class, decorators);
    }

    /// Parameters up to `close`. Lambdas take no annotations.
    fn parameters(p: *Parser, close: []const u8, annotated: bool) Error!*ast.Arguments {
        const a = try p.gpa.create(ast.Arguments);
        a.* = .{};
        var plain: std.ArrayList(ast.Arg) = .empty;
        var defaults: std.ArrayList(*Expr) = .empty;
        var kwonly: std.ArrayList(ast.Arg) = .empty;
        var kw_defaults: std.ArrayList(?*Expr) = .empty;
        var star = false;
        while (!p.isOp(close)) {
            if (try p.takeOp("/")) {
                if (star or a.posonly.len != 0 or plain.items.len == 0) return p.fail("invalid syntax");
                a.posonly = try plain.toOwnedSlice(p.gpa);
            } else if (try p.takeOp("**")) {
                a.kwarg = try p.param(annotated);
                _ = try p.takeOp(",");
                if (!p.isOp(close)) return p.fail("arguments cannot follow var-keyword argument");
                break;
            } else if (try p.takeOp("*")) {
                if (star) return p.fail("* argument may appear only once");
                star = true;
                if (!p.isOp(",") and !p.isOp(close)) {
                    a.vararg = try p.varParam(annotated and !p.isOp("*"));
                }
            } else {
                const arg = try p.param(annotated);
                const default = if (try p.takeOp("=")) try p.expression() else null;
                if (star) {
                    try kwonly.append(p.gpa, arg);
                    try kw_defaults.append(p.gpa, default);
                } else {
                    try plain.append(p.gpa, arg);
                    if (default) |d| {
                        try defaults.append(p.gpa, d);
                    } else if (defaults.items.len != 0) {
                        return p.fail("parameter without a default follows parameter with a default");
                    }
                }
            }
            if (!try p.takeOp(",")) break;
        }
        a.args = plain.items;
        a.defaults = defaults.items;
        a.kwonly = kwonly.items;
        a.kw_defaults = kw_defaults.items;
        return a;
    }

    /// The `*args` parameter, whose annotation may be starred, as `*args: *Ts` (PEP 646).
    fn varParam(p: *Parser, annotated: bool) Error!ast.Arg {
        const line = p.here();
        if (!annotated) return p.param(false);
        const name = try p.identifier();
        var annotation: ?*Expr = null;
        if (try p.takeOp(":")) {
            annotation = if (p.isOp("*")) try p.starredItem() else try p.annotationExpr();
        }
        return .{ .name = name, .annotation = annotation, .line = line.line, .span = p.spanFrom(line) };
    }

    /// `*Ts` as a default or an annotation. The compiler reads it as the one item that `*Ts`
    /// unpacks to, which `(*Ts,)[0]` evaluates, and the tree for `ast` keeps it starred.
    fn starredItem(p: *Parser) Error!*Expr {
        const line = p.here();
        try p.expectOp("*");
        const starred = try p.new(line, .{ .starred = try p.bitwiseOr() });
        if (p.ast_mode) return starred;
        return unstar(p.gpa, starred);
    }

    /// `(*Ts,)[0]` for the starred expression `starred`, at its position.
    pub fn unstar(gpa: Allocator, starred: *Expr) Allocator.Error!*Expr {
        assert(starred.kind == .starred);
        const one = try gpa.alloc(*Expr, 1);
        one[0] = starred;
        const tuple = try gpa.create(Expr);
        tuple.* = .{ .line = starred.line, .span = starred.span, .kind = .{ .tuple = one } };
        const zero = try gpa.create(Expr);
        zero.* = .{ .line = starred.line, .span = starred.span, .kind = .{ .constant = .{ .int = "0" } } };
        const index = try gpa.create(Expr);
        index.* = .{
            .line = starred.line,
            .span = starred.span,
            .kind = .{ .subscript = .{ .value = tuple, .index = zero } },
        };
        assert(index.line != 0 or starred.line == 0);
        return index;
    }

    fn param(p: *Parser, annotated: bool) Error!ast.Arg {
        const line = p.here();
        const name = try p.identifier();
        const annotation = if (annotated and try p.takeOp(":")) try p.annotationExpr() else null;
        return .{ .name = name, .annotation = annotation, .line = line.line, .span = p.spanFrom(line) };
    }

    fn simple(p: *Parser) Error!*Stmt {
        const line = p.here();
        if (p.tok.kind == .name) {
            const w = p.tok.text;
            if (std.mem.eql(u8, w, "pass")) {
                _ = try p.advance();
                return p.stmt(line, .pass);
            }
            if (std.mem.eql(u8, w, "break")) {
                _ = try p.advance();
                if (p.star_block and !p.ast_mode) return p.fail(star_exit);
                if (p.loops == 0 and !p.ast_mode) return p.fail("'break' outside loop");
                return p.stmt(line, .@"break");
            }
            if (std.mem.eql(u8, w, "continue")) {
                _ = try p.advance();
                if (p.star_block and !p.ast_mode) return p.fail(star_exit);
                if (p.loops == 0 and !p.ast_mode) return p.fail("'continue' not properly in loop");
                return p.stmt(line, .@"continue");
            }
            if (std.mem.eql(u8, w, "return")) return p.returnStmt();
            if (std.mem.eql(u8, w, "yield")) return p.stmt(line, .{ .expr = try p.yieldExpr() });
            if (std.mem.eql(u8, w, "raise")) return p.raiseStmt();
            if (std.mem.eql(u8, w, "global") or std.mem.eql(u8, w, "nonlocal")) return p.scopeStmt();
            if (std.mem.eql(u8, w, "del")) {
                _ = try p.advance();
                if (p.isOp("*")) return p.fail("cannot delete starred");
                const targets = try p.exprList();
                for (targets) |t| try p.checkDelete(t);
                return p.stmt(line, .{ .delete = targets });
            }
            if (std.mem.eql(u8, w, "assert")) {
                _ = try p.advance();
                const cond = try p.expression();
                const msg = if (try p.takeOp(",")) try p.expression() else null;
                return p.stmt(line, .{ .assert = .{ .cond = cond, .msg = msg } });
            }
            if (std.mem.eql(u8, w, "import")) return p.importStmt(line);
            if (std.mem.eql(u8, w, "from")) return p.fromStmt(line);
            if (std.mem.eql(u8, w, "type")) {
                const n = try p.peek();
                if (n.kind == .name) return p.typeAlias();
            }
            // `lazy` is a soft keyword before `import` and `from` (PEP 810). The import runs
            // at once, which differs from CPython 3.15 only in when its side effects happen.
            if (std.mem.eql(u8, w, "lazy")) {
                const n = try p.peek();
                if (n.kind == .name and (std.mem.eql(u8, n.text, "import") or std.mem.eql(u8, n.text, "from"))) {
                    _ = try p.advance();
                    const s = if (std.mem.eql(u8, n.text, "import"))
                        try p.importStmt(line)
                    else
                        try p.fromStmt(line);
                    s.lazy = true;
                    return s;
                }
            }
        }
        return p.exprStmt();
    }

    fn typeAlias(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        const name_at = p.here();
        const alias_name = try p.new(name_at, .{ .name = try p.identifier() });
        const params: []ast.TypeParam = if (p.isOp("[")) try p.typeParams() else &.{};
        try p.expectOp("=");
        const v = try p.expression();
        if (!p.ast_mode) return typeparams.alias(p.gpa, alias_name.kind.name, params, v, line.line);
        return p.stmt(line, .{ .type_alias = .{ .name = alias_name, .params = params, .value = v } });
    }

    fn returnStmt(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        if (p.functions == 0 and !p.ast_mode) return p.failPos(line, "'return' outside function");
        if (p.star_block and !p.ast_mode) return p.fail(star_exit);
        const value = if (p.tok.kind == .newline or p.isOp(";")) null else try p.starExpressions();
        return p.stmt(line, .{ .@"return" = value });
    }

    fn raiseStmt(p: *Parser) Error!*Stmt {
        const line = at(try p.advance());
        if (p.tok.kind == .newline or p.isOp(";")) return p.stmt(line, .{ .raise = .{ .exc = null, .cause = null } });
        const exc = try p.expression();
        const cause = if (try p.takeWord("from")) try p.expression() else null;
        return p.stmt(line, .{ .raise = .{ .exc = exc, .cause = cause } });
    }

    fn scopeStmt(p: *Parser) Error!*Stmt {
        const t = try p.advance();
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            try names.append(p.gpa, try p.identifier());
            if (!try p.takeOp(",")) break;
        }
        if (std.mem.eql(u8, t.text, "global")) return p.stmt(at(t), .{ .global = names.items });
        return p.stmt(at(t), .{ .nonlocal = names.items });
    }

    fn dottedName(p: *Parser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.gpa, try p.identifier());
        while (try p.takeOp(".")) {
            try out.append(p.gpa, '.');
            try out.appendSlice(p.gpa, try p.identifier());
        }
        return out.items;
    }

    fn importStmt(p: *Parser, line: Pos) Error!*Stmt {
        _ = try p.advance();
        var names: std.ArrayList(ast.Alias) = .empty;
        while (true) {
            const start = p.here();
            const name = try p.dottedName();
            const asname = if (try p.takeWord("as")) try p.identifier() else null;
            try names.append(p.gpa, p.alias(start, name, asname));
            if (!try p.takeOp(",")) break;
        }
        return p.stmt(line, .{ .import = names.items });
    }

    fn alias(p: *const Parser, start: Pos, name: []const u8, asname: ?[]const u8) ast.Alias {
        assert(name.len > 0);
        assert(start.line <= p.last_line);
        return .{ .name = name, .asname = asname, .line = start.line, .span = p.spanFrom(start) };
    }

    fn fromStmt(p: *Parser, line: Pos) Error!*Stmt {
        _ = try p.advance();
        var level: u32 = 0;
        while (true) {
            if (try p.takeOp(".")) {
                level += 1;
            } else if (try p.takeOp("...")) {
                level += 3;
            } else break;
        }
        const module_name = if (level == 0 or !p.isWord("import")) try p.dottedName() else null;
        try p.expectWord("import");
        var names: std.ArrayList(ast.Alias) = .empty;
        const star = p.here();
        if (try p.takeOp("*")) {
            try names.append(p.gpa, p.alias(star, "*", null));
        } else {
            const paren = try p.takeOp("(");
            while (true) {
                const start = p.here();
                const name = try p.identifier();
                const asname = if (try p.takeWord("as")) try p.identifier() else null;
                try names.append(p.gpa, p.alias(start, name, asname));
                if (!try p.takeOp(",")) break;
                if (paren and p.isOp(")")) break;
            }
            if (paren) try p.expectOp(")");
        }
        if (module_name) |m| if (std.mem.eql(u8, m, "__future__")) for (names.items) |a| {
            if (std.mem.eql(u8, a.name, "annotations")) p.future_annotations = true;
        };
        return p.stmt(line, .{ .import_from = .{ .module = module_name, .names = names.items, .level = level } });
    }

    fn augOp(text: []const u8) ?ast.BinOp {
        const table = [_]struct { []const u8, ast.BinOp }{
            .{ "+=", .add },     .{ "-=", .sub },       .{ "*=", .mul },   .{ "@=", .matmul },
            .{ "/=", .div },     .{ "//=", .floordiv }, .{ "%=", .mod },   .{ "**=", .pow },
            .{ "<<=", .lshift }, .{ ">>=", .rshift },   .{ "|=", .bitor }, .{ "^=", .bitxor },
            .{ "&=", .bitand },
        };
        for (table) |entry| if (std.mem.eql(u8, entry[0], text)) return entry[1];
        return null;
    }

    fn exprStmt(p: *Parser) Error!*Stmt {
        const line = p.here();
        const first = try p.starExpressions();
        if (p.tok.kind == .op) {
            if (augOp(p.tok.text)) |op| {
                _ = try p.advance();
                try p.checkTarget(first, false);
                const value = if (p.isWord("yield")) try p.yieldExpr() else try p.starExpressions();
                return p.stmt(line, .{ .aug_assign = .{ .target = first, .op = op, .value = value } });
            }
            if (p.isOp(":")) {
                _ = try p.advance();
                switch (first.kind) {
                    .tuple => return p.fail("only single target (not tuple) can be annotated"),
                    .list => return p.fail("only single target (not list) can be annotated"),
                    .name, .attribute => try p.checkDebug(first, "assign to"),
                    .subscript => {},
                    else => return p.fail("illegal target for annotation"),
                }
                const annotation = try p.annotationExpr();
                const value = if (try p.takeOp("=")) try p.assignValue() else null;
                const simple_name = first.kind == .name and !first.parens;
                return p.stmt(line, .{ .ann_assign = .{
                    .target = first,
                    .annotation = annotation,
                    .value = value,
                    .simple = simple_name,
                } });
            }
        }
        if (!p.isOp("=")) return p.stmt(line, .{ .expr = first });
        var targets: std.ArrayList(*Expr) = .empty;
        try targets.append(p.gpa, first);
        var value = first;
        while (try p.takeOp("=")) {
            value = try p.assignValue();
            try targets.append(p.gpa, value);
        }
        _ = targets.pop();
        // One target and one plain value may be a comparison written with `=`.
        const single = targets.items.len == 1 and value.kind != .tuple and value.kind != .starred;
        if (single) if (hereName(first)) |what| {
            const fmt = "cannot assign to {s} here. Maybe you meant '==' instead of '='?";
            return p.failPos(startOf(first), try p.gpa.print(fmt, .{what}));
        };
        for (targets.items) |t| try p.checkTarget(t, true);
        return p.stmt(line, .{ .assign = .{ .targets = targets.items, .value = value } });
    }

    /// The name of an invalid target that CPython reports as a mistaken `==`, which excludes
    /// displays, generators and the constants None, True and False.
    fn hereName(e: *const Expr) ?[]const u8 {
        switch (e.kind) {
            .name, .attribute, .subscript, .starred, .list, .tuple, .generator => return null,
            .constant => |k| if (k == .none or k == .true or k == .false) return null,
            // Only a `bitwise_or` expression or an atom reads as a mistaken comparison.
            .yield, .yield_from, .lambda, .if_exp, .compare, .boolop, .named => {
                if (!e.parens) return null;
            },
            .unary => |u| if (u.op == .not and !e.parens) return null,
            else => {},
        }
        return exprName(e);
    }

    /// CPython's name of an expression in a message about an invalid target, or null for a
    /// valid one.
    fn exprName(e: *const Expr) ?[]const u8 {
        return switch (e.kind) {
            .name, .attribute, .subscript, .starred, .list, .tuple => null,
            .constant => |k| switch (k) {
                .none => "None",
                .true => "True",
                .false => "False",
                .ellipsis => "ellipsis",
                else => "literal",
            },
            .call => "function call",
            .lambda => "lambda",
            .boolop, .binop, .unary => "expression",
            .generator => "generator expression",
            .yield, .yield_from => "yield expression",
            .await => "await expression",
            .list_comp => "list comprehension",
            .set_comp => "set comprehension",
            .dict_comp => "dict comprehension",
            .dict => "dict literal",
            .set => "set display",
            .joined => "f-string expression",
            .template => "t-string expression",
            .compare => "comparison",
            .if_exp => "conditional expression",
            .named => "named expression",
            .slice => "expression",
        };
    }

    /// Refuses `__debug__` as a target, as CPython's compiler does.
    fn checkDebug(p: *Parser, e: *const Expr, verb: []const u8) Error!void {
        const n = switch (e.kind) {
            .name => |n| n,
            .attribute => |a| a.name,
            else => return,
        };
        if (std.mem.eql(u8, n, "__debug__")) {
            return p.failPos(startOf(e), try p.gpa.print("cannot {s} __debug__", .{verb}));
        }
    }

    fn checkDelete(p: *Parser, e: *Expr) Error!void {
        switch (e.kind) {
            .tuple, .list => |items| for (items) |item| try p.checkDelete(item),
            .name, .attribute => try p.checkDebug(e, "delete"),
            .subscript => {},
            else => {
                const what = exprName(e) orelse "starred";
                return p.failPos(startOf(e), try p.gpa.print("cannot delete {s}", .{what}));
            },
        }
    }

    fn assignValue(p: *Parser) Error!*Expr {
        if (p.isWord("yield")) return p.yieldExpr();
        return p.starExpressions();
    }

    fn checkTarget(p: *Parser, e: *Expr, multiple: bool) Error!void {
        switch (e.kind) {
            .name, .attribute => try p.checkDebug(e, "assign to"),
            .subscript => {},
            .tuple, .list => |items| {
                if (!multiple) return p.augFail(e);
                for (items) |item| try p.checkTarget(item, true);
            },
            .starred => |inner| try p.checkTarget(inner, multiple),
            .yield, .yield_from => {
                return p.failPos(startOf(e), "assignment to yield expression not possible");
            },
            else => {
                if (!multiple) return p.augFail(e);
                const msg = try p.gpa.print("cannot assign to {s}", .{exprName(e).?});
                return p.failPos(startOf(e), msg);
            },
        }
    }

    fn augFail(p: *Parser, e: *const Expr) Error {
        const what = exprName(e) orelse if (e.kind == .list) "list" else "tuple";
        const fmt = "'{s}' is an illegal expression for augmented assignment";
        return p.failPos(startOf(e), try p.gpa.print(fmt, .{what}));
    }

    fn targetList(p: *Parser) Error!*Expr {
        const line = p.here();
        const first = try p.target();
        if (!p.isOp(",")) return first;
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isWord("in") or p.isOp("=")) break;
            try items.append(p.gpa, try p.target());
        }
        return p.new(line, .{ .tuple = items.items });
    }

    fn target(p: *Parser) Error!*Expr {
        const line = p.here();
        if (try p.takeOp("*")) return p.new(line, .{ .starred = try p.target() });
        const e = try p.bitwiseOr();
        try p.checkTarget(e, true);
        return e;
    }

    fn exprList(p: *Parser) Error![]*Expr {
        var items: std.ArrayList(*Expr) = .empty;
        while (true) {
            try items.append(p.gpa, try p.bitwiseOr());
            if (!try p.takeOp(",")) break;
            if (p.tok.kind == .newline or p.isOp(";")) break;
        }
        return items.items;
    }

    // `a, *b` forms a tuple. A trailing comma makes a one-element tuple.
    /// CPython's `star_expressions`, where a bare `:=` is a syntax error.
    pub fn starExpressions(p: *Parser) Error!*Expr {
        return p.starList(false);
    }

    /// A comma list whose items may be starred, and named when `named` is set.
    fn starList(p: *Parser, named: bool) Error!*Expr {
        const line = p.here();
        const first = try p.starItem(named);
        if (!p.isOp(",")) return first;
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.endsExpression()) break;
            try items.append(p.gpa, try p.starItem(named));
        }
        return p.new(line, .{ .tuple = items.items });
    }

    fn starItem(p: *Parser, named: bool) Error!*Expr {
        if (named) return p.starExpression();
        const line = p.here();
        if (try p.takeOp("*")) return p.new(line, .{ .starred = try p.bitwiseOr() });
        const e = try p.expression();
        if (p.isOp(":=")) return p.fail("invalid syntax");
        return e;
    }

    fn endsExpression(p: *const Parser) bool {
        if (p.tok.kind == .newline or p.tok.kind == .end) return true;
        if (p.tok.kind != .op) return p.isWord("in") or p.isWord("for");
        for ([_][]const u8{ ")", "]", "}", "=", ";", ":" }) |op| if (p.isOp(op)) return true;
        return augOp(p.tok.text) != null;
    }

    fn starExpression(p: *Parser) Error!*Expr {
        const line = p.here();
        if (try p.takeOp("*")) return p.new(line, .{ .starred = try p.bitwiseOr() });
        return p.namedExpression();
    }

    fn namedExpression(p: *Parser) Error!*Expr {
        if (p.tok.kind == .name and !isKeyword(p.tok.text)) {
            const n = try p.peek();
            if (n.kind == .op and std.mem.eql(u8, n.text, ":=")) {
                const line = p.here();
                const name = (try p.advance()).text;
                _ = try p.advance();
                if (std.mem.eql(u8, name, "__debug__")) return p.fail("cannot assign to __debug__");
                return p.new(line, .{ .named = .{ .target = name, .value = try p.expression() } });
            }
        }
        const e = try p.expression();
        // A target that is not a name, as `(True := 1)`, names itself in the error.
        if (p.isOp(":=")) {
            const what = exprName(e) orelse switch (e.kind) {
                .attribute => "attribute",
                .subscript => "subscript",
                .tuple => "tuple",
                .list => "list",
                .starred => "starred",
                else => "name",
            };
            return p.fail(try p.gpa.print("cannot use assignment expressions with {s}", .{what}));
        }
        return e;
    }

    pub fn expression(p: *Parser) Error!*Expr {
        try p.deeper();
        defer p.nest -= 1;
        const line = p.here();
        if (p.isWord("lambda")) return p.lambda();
        const body = try p.disjunction();
        if (!p.isWord("if")) return body;
        _ = try p.advance();
        const cond = try p.disjunction();
        try p.expectWord("else");
        const else_body = try p.expression();
        return p.new(line, .{ .if_exp = .{ .cond = cond, .body = body, .else_body = else_body } });
    }

    fn lambda(p: *Parser) Error!*Expr {
        const line = at(try p.advance());
        const args = try p.parameters(":", false);
        try p.expectOp(":");
        const functions = p.functions;
        p.functions = 1;
        const body = try p.expression();
        p.functions = functions;
        return p.new(line, .{ .lambda = .{ .args = args, .body = body } });
    }

    fn disjunction(p: *Parser) Error!*Expr {
        return p.boolChain(false);
    }

    fn boolChain(p: *Parser, is_and: bool) Error!*Expr {
        const line = p.here();
        const first = if (is_and) try p.inversion() else try p.boolChain(true);
        const word: []const u8 = if (is_and) "and" else "or";
        if (!p.isWord(word)) return first;
        var values: std.ArrayList(*Expr) = .empty;
        try values.append(p.gpa, first);
        while (try p.takeWord(word)) {
            try values.append(p.gpa, if (is_and) try p.inversion() else try p.boolChain(true));
        }
        return p.new(line, .{ .boolop = .{ .is_and = is_and, .values = values.items } });
    }

    fn inversion(p: *Parser) Error!*Expr {
        const line = p.here();
        if (try p.takeWord("not")) {
            try p.deeper();
            defer p.nest -= 1;
            return p.new(line, .{ .unary = .{ .op = .not, .operand = try p.inversion() } });
        }
        return p.comparison();
    }

    fn compareOp(p: *Parser) Error!?ast.CmpOp {
        if (p.tok.kind == .op) {
            const table = [_]struct { []const u8, ast.CmpOp }{
                .{ "<", .lt }, .{ "<=", .le }, .{ ">", .gt }, .{ ">=", .ge }, .{ "==", .eq }, .{ "!=", .ne },
            };
            for (table) |entry| if (std.mem.eql(u8, entry[0], p.tok.text)) {
                _ = try p.advance();
                return entry[1];
            };
            return null;
        }
        if (try p.takeWord("in")) return .in;
        if (p.isWord("not")) {
            const n = try p.peek();
            if (n.kind == .name and std.mem.eql(u8, n.text, "in")) {
                _ = try p.advance();
                _ = try p.advance();
                return .not_in;
            }
            return null;
        }
        if (try p.takeWord("is")) {
            if (try p.takeWord("not")) return .is_not;
            return .is;
        }
        return null;
    }

    fn comparison(p: *Parser) Error!*Expr {
        const line = p.here();
        const left = try p.bitwiseOr();
        var ops: std.ArrayList(ast.CmpOp) = .empty;
        var rights: std.ArrayList(*Expr) = .empty;
        while (try p.compareOp()) |op| {
            try ops.append(p.gpa, op);
            try rights.append(p.gpa, try p.bitwiseOr());
        }
        if (ops.items.len == 0) return left;
        return p.new(line, .{ .compare = .{ .left = left, .ops = ops.items, .rights = rights.items } });
    }

    const Level = struct { ops: []const struct { []const u8, ast.BinOp } };
    const levels = [_]Level{
        .{ .ops = &.{.{ "|", .bitor }} },
        .{ .ops = &.{.{ "^", .bitxor }} },
        .{ .ops = &.{.{ "&", .bitand }} },
        .{ .ops = &.{ .{ "<<", .lshift }, .{ ">>", .rshift } } },
        .{ .ops = &.{ .{ "+", .add }, .{ "-", .sub } } },
        .{ .ops = &.{ .{ "*", .mul }, .{ "/", .div }, .{ "//", .floordiv }, .{ "%", .mod }, .{ "@", .matmul } } },
    };

    fn bitwiseOr(p: *Parser) Error!*Expr {
        return p.binary(0);
    }

    fn binary(p: *Parser, level: u32) Error!*Expr {
        if (level == levels.len) return p.factor();
        var left = try p.binary(level + 1);
        outer: while (p.tok.kind == .op) {
            for (levels[level].ops) |entry| {
                if (std.mem.eql(u8, entry[0], p.tok.text)) {
                    const line = startOf(left);
                    _ = try p.advance();
                    const right = try p.binary(level + 1);
                    left = try p.new(line, .{ .binop = .{ .op = entry[1], .left = left, .right = right } });
                    continue :outer;
                }
            }
            break;
        }
        return left;
    }

    fn factor(p: *Parser) Error!*Expr {
        const line = p.here();
        const op: ?ast.UnaryOp = if (p.isOp("-")) .neg else if (p.isOp("+")) .pos else if (p.isOp("~")) .invert else null;
        if (op) |o| {
            _ = try p.advance();
            try p.deeper();
            defer p.nest -= 1;
            return p.new(line, .{ .unary = .{ .op = o, .operand = try p.factor() } });
        }
        return p.power();
    }

    fn power(p: *Parser) Error!*Expr {
        const line = p.here();
        const base = try p.awaitPrimary();
        if (!try p.takeOp("**")) return base;
        try p.deeper();
        defer p.nest -= 1;
        return p.new(line, .{ .binop = .{ .op = .pow, .left = base, .right = try p.factor() } });
    }

    fn awaitPrimary(p: *Parser) Error!*Expr {
        const line = p.here();
        if (try p.takeWord("await")) return p.new(line, .{ .await = try p.primary() });
        return p.primary();
    }

    fn primary(p: *Parser) Error!*Expr {
        var e = try p.atom();
        while (true) {
            const line = startOf(e);
            if (try p.takeOp(".")) {
                const name = try p.identifier();
                e = try p.new(line, .{ .attribute = .{ .value = e, .name = name } });
            } else if (p.isOp("(")) {
                const paren = p.here();
                _ = try p.advance();
                var args: []*Expr = &.{};
                var kws: []ast.Keyword = &.{};
                try p.callArguments(paren, &args, &kws);
                e = try p.new(line, .{ .call = .{ .func = e, .args = args, .keywords = kws } });
            } else if (try p.takeOp("[")) {
                const index = try p.slices();
                try p.expectOp("]");
                e = try p.new(line, .{ .subscript = .{ .value = e, .index = index } });
            } else break;
        }
        return e;
    }

    fn slices(p: *Parser) Error!*Expr {
        const line = p.here();
        const first = try p.sliceItem();
        if (!p.isOp(",")) {
            if (first.kind != .starred) return first;
            // A lone starred index is a one-item tuple, as `a[*b]` means `a[(*b,)]` (PEP 646).
            const one = try p.gpa.alloc(*Expr, 1);
            one[0] = first;
            return p.new(line, .{ .tuple = one });
        }
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp("]")) break;
            try items.append(p.gpa, try p.sliceItem());
        }
        return p.new(line, .{ .tuple = items.items });
    }

    fn sliceItem(p: *Parser) Error!*Expr {
        const line = p.here();
        if (try p.takeOp("*")) return p.new(line, .{ .starred = try p.bitwiseOr() });
        const lower = if (p.isOp(":")) null else try p.namedExpression();
        if (!try p.takeOp(":")) return lower.?;
        const upper = if (p.isOp(":") or p.isOp("]") or p.isOp(",")) null else try p.expression();
        var step: ?*Expr = null;
        if (try p.takeOp(":")) {
            if (!p.isOp("]") and !p.isOp(",")) step = try p.expression();
        }
        return p.new(line, .{ .slice = .{ .lower = lower, .upper = upper, .step = step } });
    }

    /// Arguments after the opening parenthesis at `paren`, through the closing one.
    fn callArguments(p: *Parser, paren: Pos, args_out: *[]*Expr, kws_out: *[]ast.Keyword) Error!void {
        var args: std.ArrayList(*Expr) = .empty;
        var kws: std.ArrayList(ast.Keyword) = .empty;
        // A generator that is the only argument takes the call's parentheses as its own.
        var bare: ?*Expr = null;
        while (!p.isOp(")")) {
            const line = p.here();
            if (try p.takeOp("**")) {
                const value = try p.expression();
                try kws.append(p.gpa, .{ .name = null, .value = value, .line = line.line, .span = p.spanFrom(line) });
            } else if (try p.takeOp("*")) {
                for (kws.items) |k| if (k.name == null) return p.fail("iterable argument unpacking follows keyword argument unpacking");
                try args.append(p.gpa, try p.new(line, .{ .starred = try p.expression() }));
            } else if (p.tok.kind == .name and !isKeyword(p.tok.text) and isAssign(try p.peek())) {
                const name = (try p.advance()).text;
                for (kws.items) |k| if (k.name) |n| if (std.mem.eql(u8, n, name)) {
                    return p.failPos(line, try p.gpa.print("keyword argument repeated: {s}", .{name}));
                };
                _ = try p.advance();
                const value = try p.expression();
                try kws.append(p.gpa, .{ .name = name, .value = value, .line = line.line, .span = p.spanFrom(line) });
            } else {
                var e = try p.namedExpression();
                if (p.isWord("for") or p.isWord("async")) {
                    const gens = try p.comprehensions();
                    e = try p.new(line, .{ .generator = .{ .elt = e, .generators = gens } });
                    bare = e;
                }
                if (kws.items.len != 0 and e.kind != .starred) {
                    for (kws.items) |k| if (k.name == null) return p.fail("positional argument follows keyword argument unpacking");
                    return p.fail("positional argument follows keyword argument");
                }
                try args.append(p.gpa, e);
            }
            if (!try p.takeOp(",")) break;
        }
        try p.expectOp(")");
        if (bare) |g| if (args.items.len == 1 and kws.items.len == 0) {
            g.line = paren.line;
            g.span = p.spanFrom(paren);
        };
        args_out.* = args.items;
        kws_out.* = kws.items;
    }

    fn isAssign(t: Token) bool {
        return t.kind == .op and std.mem.eql(u8, t.text, "=");
    }

    fn comprehensions(p: *Parser) Error![]ast.Comprehension {
        var gens: std.ArrayList(ast.Comprehension) = .empty;
        while (true) {
            const is_async = try p.takeWord("async");
            if (!try p.takeWord("for")) {
                if (is_async) return p.fail("invalid syntax");
                break;
            }
            const t = try p.targetList();
            try p.expectWord("in");
            const iter = try p.disjunction();
            var ifs: std.ArrayList(*Expr) = .empty;
            while (try p.takeWord("if")) try ifs.append(p.gpa, try p.disjunction());
            try gens.append(p.gpa, .{ .target = t, .iter = iter, .ifs = ifs.items, .is_async = is_async });
        }
        assert(gens.items.len > 0);
        return gens.items;
    }

    fn yieldExpr(p: *Parser) Error!*Expr {
        const line = at(try p.advance());
        if (p.functions == 0 and !p.ast_mode) return p.fail("'yield' outside function");
        if (try p.takeWord("from")) return p.new(line, .{ .yield_from = try p.expression() });
        if (p.isOp(")") or p.isOp("]") or p.isOp("}") or p.tok.kind == .newline or p.isOp("=") or p.isOp(";"))
            return p.new(line, .{ .yield = null });
        return p.new(line, .{ .yield = try p.starExpressions() });
    }

    fn atom(p: *Parser) Error!*Expr {
        const t = p.tok;
        switch (t.kind) {
            .name => return p.atomName(),
            .number => {
                _ = try p.advance();
                return p.new(at(t), .{ .constant = try p.number(t.text) });
            },
            .string => return p.stringAtom(),
            .op => {},
            else => return p.fail("invalid syntax"),
        }
        if (try p.takeOp("(")) return p.parenthesized(at(t));
        if (try p.takeOp("[")) return p.listAtom(at(t));
        if (try p.takeOp("{")) return p.braceAtom(at(t));
        if (try p.takeOp("...")) return p.new(at(t), .{ .constant = .ellipsis });
        return p.fail("invalid syntax");
    }

    fn atomName(p: *Parser) Error!*Expr {
        const t = p.tok;
        const consts = [_]struct { []const u8, ast.Constant }{
            .{ "None", .none }, .{ "True", .true }, .{ "False", .false },
        };
        for (consts) |c| if (std.mem.eql(u8, c[0], t.text)) {
            _ = try p.advance();
            return p.new(at(t), .{ .constant = c[1] });
        };
        if (std.mem.eql(u8, t.text, "yield")) return p.fail("invalid syntax");
        if (isKeyword(t.text) and !std.mem.eql(u8, t.text, "await")) return p.fail("invalid syntax");
        _ = try p.advance();
        return p.new(at(t), .{ .name = t.text });
    }

    fn parenthesized(p: *Parser, line: Pos) Error!*Expr {
        if (try p.takeOp(")")) return p.new(line, .{ .tuple = &.{} });
        if (p.isWord("yield")) {
            const y = try p.yieldExpr();
            try p.expectOp(")");
            y.parens = true;
            y.paren_line = line.line;
            y.paren_col = line.col;
            return y;
        }
        const first = try p.starExpression();
        if (p.isWord("for") or p.isWord("async")) {
            const gens = try p.comprehensions();
            try p.expectOp(")");
            return p.new(line, .{ .generator = .{ .elt = first, .generators = gens } });
        }
        if (try p.takeOp(")")) {
            if (first.kind == .starred) return p.fail("cannot use starred expression here");
            first.parens = true;
            first.paren_line = line.line;
            first.paren_col = line.col;
            return first;
        }
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp(")")) break;
            try items.append(p.gpa, try p.starExpression());
        }
        try p.expectOp(")");
        return p.new(line, .{ .tuple = items.items });
    }

    fn listAtom(p: *Parser, line: Pos) Error!*Expr {
        if (try p.takeOp("]")) return p.new(line, .{ .list = &.{} });
        const first = try p.starExpression();
        if (p.isWord("for") or p.isWord("async")) {
            const gens = try p.comprehensions();
            try p.expectOp("]");
            return p.new(line, .{ .list_comp = .{ .elt = first, .generators = gens } });
        }
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp("]")) break;
            try items.append(p.gpa, try p.starExpression());
        }
        try p.expectOp("]");
        return p.new(line, .{ .list = items.items });
    }

    fn braceAtom(p: *Parser, line: Pos) Error!*Expr {
        if (try p.takeOp("}")) return p.new(line, .{ .dict = .{ .keys = &.{}, .values = &.{} } });
        if (try p.takeOp("**")) return p.dictRest(line, null, try p.bitwiseOr());
        const first = try p.starExpression();
        if (try p.takeOp(":")) {
            const value = try p.expression();
            if (p.isWord("for") or p.isWord("async")) {
                const gens = try p.comprehensions();
                try p.expectOp("}");
                return p.new(line, .{ .dict_comp = .{ .key = first, .value = value, .generators = gens } });
            }
            return p.dictRest(line, first, value);
        }
        if (p.isWord("for") or p.isWord("async")) {
            const gens = try p.comprehensions();
            try p.expectOp("}");
            return p.new(line, .{ .set_comp = .{ .elt = first, .generators = gens } });
        }
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp("}")) break;
            try items.append(p.gpa, try p.starExpression());
        }
        try p.expectOp("}");
        return p.new(line, .{ .set = items.items });
    }

    fn dictRest(p: *Parser, line: Pos, key: ?*Expr, value: *Expr) Error!*Expr {
        var keys: std.ArrayList(?*Expr) = .empty;
        var values: std.ArrayList(*Expr) = .empty;
        try keys.append(p.gpa, key);
        try values.append(p.gpa, value);
        while (try p.takeOp(",")) {
            if (p.isOp("}")) break;
            if (try p.takeOp("**")) {
                try keys.append(p.gpa, null);
                try values.append(p.gpa, try p.bitwiseOr());
                continue;
            }
            try keys.append(p.gpa, try p.expression());
            try p.expectOp(":");
            try values.append(p.gpa, try p.expression());
        }
        try p.expectOp("}");
        return p.new(line, .{ .dict = .{ .keys = keys.items, .values = values.items } });
    }

    fn number(p: *Parser, text: []const u8) Error!ast.Constant {
        var buf: std.ArrayList(u8) = .empty;
        for (text, 0..) |c, i| {
            if (c != '_') {
                try buf.append(p.gpa, c);
                continue;
            }
            const ok = i > 0 and i + 1 < text.len and std.ascii.isAlphanumeric(text[i - 1]) and
                std.ascii.isAlphanumeric(text[i + 1]);
            if (!ok) return p.fail("invalid decimal literal");
        }
        const s = buf.items;
        if (s.len > 1 and s[0] == '0' and std.mem.indexOfScalar(u8, "xXoObB", s[1]) != null) {
            const base: u8 = switch (std.ascii.toLower(s[1])) {
                'x' => 16,
                'o' => 8,
                'b' => 2,
                else => return p.fail("invalid syntax"),
            };
            if (s.len == 2) return p.fail("invalid syntax");
            for (s[2..]) |c| _ = std.fmt.charToDigit(c, base) catch return p.fail("invalid digit in literal");
            return .{ .int = s };
        }
        const last = s[s.len - 1];
        if (last == 'j' or last == 'J') {
            return .{ .imag = std.fmt.parseFloat(f64, s[0 .. s.len - 1]) catch return p.fail("invalid imaginary literal") };
        }
        if (std.mem.indexOfAny(u8, s, ".eE") != null) {
            return .{ .float = std.fmt.parseFloat(f64, s) catch return p.fail("invalid float literal") };
        }
        if (s.len > 1 and s[0] == '0') {
            for (s) |c| if (c != '0') return p.fail("leading zeros in decimal integer literals are not permitted; use an 0o prefix for octal integers");
        }
        return .{ .int = s };
    }

    /// Literal text that adjacent pieces add to, with the span CPython gives its constant.
    const Pending = struct {
        text: std.ArrayList(u8) = .empty,
        start: ?Pos = null,
        end: Pos = .{ .line = 0, .col = 0 },

        fn mark(self: *Pending, start: Pos, end: Pos) void {
            assert(end.line >= start.line);
            if (self.start == null) self.start = start;
            self.end = end;
        }
    };

    /// Moves the pending text into `parts` as one literal. Empty text adds none.
    fn flushPending(p: *Parser, pending: *Pending, parts: *std.ArrayList(ast.FString)) Error!void {
        defer pending.start = null;
        if (pending.text.items.len == 0) return;
        const start = pending.start orelse pending.end;
        assert(start.line <= pending.end.line);
        try parts.append(p.gpa, .{ .literal = .{
            .text = try pending.text.toOwnedSlice(p.gpa),
            .line = start.line,
            .span = .{ .col = start.col, .end_line = pending.end.line, .end_col = pending.end.col },
        } });
    }

    /// The position of the byte at `ptr` inside the string token `t`.
    fn posIn(t: Token, ptr: [*]const u8) Pos {
        const offset = @intFromPtr(ptr) - @intFromPtr(t.text.ptr);
        assert(offset <= t.text.len);
        const before = t.text[0..offset];
        var lines: u32 = 0;
        var line_start: usize = 0;
        for (before, 0..) |c, i| {
            const breaks = c == '\n' or (c == '\r' and (i + 1 == before.len or before[i + 1] != '\n'));
            if (!breaks) continue;
            lines += 1;
            line_start = i + 1;
        }
        if (lines == 0) return .{ .line = t.line, .col = t.col + @as(u32, @intCast(offset)) };
        assert(line_start <= offset);
        return .{ .line = t.line + lines, .col = @intCast(offset - line_start) };
    }

    fn newAt(p: *Parser, start: Pos, end: Pos, kind: @FieldType(Expr, "kind")) Error!*Expr {
        assert(end.line >= start.line);
        const e = try p.new(start, kind);
        e.span.end_line = end.line;
        e.span.end_col = end.col;
        return e;
    }

    // Adjacent literals concatenate. Any f-string among them makes the whole a joined string.
    fn stringAtom(p: *Parser) Error!*Expr {
        const line = p.here();
        const u_kind = std.ascii.toLower(p.tok.text[0]) == 'u';
        var parts: std.ArrayList(ast.FString) = .empty;
        var pending: Pending = .{};
        var is_bytes: ?bool = null;
        var joined = false;
        if (strings.split(p.tok.text).template) return p.templateAtom(line);
        while (p.tok.kind == .string) {
            const t = try p.advance();
            const lit = strings.split(t.text);
            if (lit.template) return p.fail("cannot mix t-string literals with string or bytes literals");
            if (is_bytes != null and is_bytes.? != lit.bytes) return p.fail("cannot mix bytes and nonbytes literals");
            is_bytes = lit.bytes;
            if (lit.fmt) {
                joined = true;
                try p.fstring(lit, t, &parts, &pending);
            } else {
                strings.decode(p.gpa, lit, &pending.text) catch |err| return p.literalError(err, t.line, lit.body);
                pending.mark(at(t), .{ .line = t.end_line, .col = t.end_col });
            }
        }
        if (is_bytes.?) return p.new(line, .{ .constant = .{ .bytes = pending.text.items } });
        if (!joined) {
            const e = try p.new(line, .{ .constant = .{ .str = pending.text.items } });
            e.u_kind = u_kind;
            return e;
        }
        try p.flushPending(&pending, &parts);
        return p.new(line, .{ .joined = parts.items });
    }

    /// A t-string (PEP 750), which the compiler lowers to a call of `__template__`.
    fn templateAtom(p: *Parser, line: Pos) Error!*Expr {
        var parts: std.ArrayList(ast.FString) = .empty;
        var pending: Pending = .{};
        p.template = true;
        defer p.template = false;
        while (p.tok.kind == .string) {
            const t = try p.advance();
            const lit = strings.split(t.text);
            if (!lit.template) return p.fail("cannot mix t-string literals with string or bytes literals");
            try p.fstring(lit, t, &parts, &pending);
        }
        try p.flushPending(&pending, &parts);
        return p.new(line, .{ .template = parts.items });
    }

    fn literalError(p: *Parser, err: strings.Error, line: u32, body: []const u8) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (p.lex.message.len == 0) {
            p.lex.message = strings.message(err);
            if (err == error.BadCodePoint) if (strings.badCodePointAt(body)) |offset| {
                const fmt = "(unicode error) 'unicodeescape' codec can't decode bytes in position {d}-{d}: illegal Unicode character";
                p.lex.message = try p.gpa.print(fmt, .{ offset, offset + 9 });
            };
            p.lex.error_line = line;
        }
        return error.SyntaxError;
    }

    /// Parses the body of `lit`, from the string token `t`, into `parts` and `pending`.
    fn fstring(
        p: *Parser,
        lit: strings.Literal,
        t: Token,
        parts: *std.ArrayList(ast.FString),
        pending: *Pending,
    ) Error!void {
        const body = lit.body;
        var i: u32 = 0;
        var start: u32 = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == '\\' and !lit.raw and i + 1 < body.len and
                (body[i + 1] == '\\' or (body[i + 1] == 'N' and i + 2 < body.len and body[i + 2] == '{')))
            {
                // `\N{NAME}` names a character, so its brace opens no field.
                const named = body[i + 1] == 'N';
                i += 2;
                if (named) i = @intCast((std.mem.indexOfScalarPos(u8, body, i, '}') orelse body.len - 1) + 1);
                continue;
            }
            if ((c == '{' or c == '}') and i + 1 < body.len and body[i + 1] == c) {
                try p.flushLiteral(lit, t, body[start .. i + 1], pending);
                // The literal's span covers both braces of the escape.
                pending.end = posIn(t, body.ptr + i + 2);
                i += 2;
                start = i;
            } else if (c == '{') {
                try p.flushLiteral(lit, t, body[start..i], pending);
                i = try p.field(lit, t, i + 1, parts, pending);
                start = i;
            } else if (c == '}') {
                return p.fail("f-string: single '}' is not allowed");
            } else i += 1;
        }
        try p.flushLiteral(lit, t, body[start..], pending);
    }

    fn flushLiteral(p: *Parser, lit: strings.Literal, t: Token, chunk: []const u8, pending: *Pending) Error!void {
        var piece = lit;
        piece.body = chunk;
        strings.decode(p.gpa, piece, &pending.text) catch |err| return p.literalError(err, t.line, chunk);
        if (chunk.len != 0) pending.mark(posIn(t, chunk.ptr), posIn(t, chunk.ptr + chunk.len));
    }

    /// Parse a replacement field whose expression starts at `i` in the body of `lit`, and
    /// return the index after it. A `{x=}` field adds its text to the pending literal.
    fn field(
        p: *Parser,
        lit: strings.Literal,
        t: Token,
        i: u32,
        parts: *std.ArrayList(ast.FString),
        pending: *Pending,
    ) Error!u32 {
        const body = lit.body;
        assert(i > 0);
        assert(body[i - 1] == '{');
        const end = strings.fieldEnd(body, i) orelse return p.fail("f-string: expecting '}'");
        const expr_end = end.expr;
        const raw = body[i..expr_end];
        var src = try stripComments(p.gpa, raw);
        var debug = false;
        // A backslash before a newline continues the expression, so it ends no `=`.
        const trimmed = std.mem.trimEnd(u8, src, " \t\r\n\\");
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '=' and
            !(trimmed.len > 1 and std.mem.indexOfScalar(u8, "=!<>", trimmed[trimmed.len - 2]) != null))
        {
            debug = true;
            try pending.text.appendSlice(p.gpa, src);
            pending.mark(posIn(t, raw.ptr), posIn(t, raw.ptr + raw.len));
            src = trimmed[0 .. trimmed.len - 1];
        }
        try p.flushPending(pending, parts);
        if (std.mem.trim(u8, src, " \t\n").len == 0) {
            const close_line = posIn(t, body.ptr + end.close).line;
            return p.failAt("f-string: valid expression required before '}'", close_line);
        }
        const value = try p.subExpression(src, posIn(t, raw.ptr));
        var conversion: u8 = 0;
        var j = expr_end;
        if (body[j] == '!') {
            j = try p.conversionOf(body, j, &conversion);
        }
        var spec: ?*Expr = null;
        if (body[j] == ':') {
            var spec_parts: std.ArrayList(ast.FString) = .empty;
            var spec_pending: Pending = .{};
            var inner = lit;
            inner.body = body[j + 1 .. end.close];
            try p.fstring(inner, t, &spec_parts, &spec_pending);
            try p.flushPending(&spec_pending, &spec_parts);
            const spec_end = posIn(t, body.ptr + end.close);
            spec = try p.newAt(posIn(t, body.ptr + j), spec_end, .{ .joined = spec_parts.items });
        }
        if (debug and conversion == 0 and spec == null) conversion = 'r';
        const open = posIn(t, body.ptr + i - 1);
        const close = posIn(t, body.ptr + end.close + 1);
        try parts.append(p.gpa, .{ .field = .{
            .value = value,
            .conversion = conversion,
            .spec = spec,
            .source = std.mem.trimEnd(u8, src, " \t\n"),
            .line = open.line,
            .span = .{ .col = open.col, .end_line = close.line, .end_col = close.col },
        } });
        return end.close + 1;
    }

    /// The expression text `src` of a field without its comments, which run from a `#` outside
    /// a string to the end of the line, as CPython drops them from an `=` field's text.
    fn stripComments(gpa: Allocator, src: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, src, '#') == null) return src;
        assert(src.len > 0);
        var out: std.ArrayList(u8) = .empty;
        var i: u32 = 0;
        while (i < src.len) {
            const c = src[i];
            if (c == '"' or c == '\'') {
                const end = strings.skipString(src, i) orelse @as(u32, @intCast(src.len));
                try out.appendSlice(gpa, src[i..end]);
                i = end;
            } else if (c == '#') {
                i = @intCast(std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len);
            } else {
                try out.append(gpa, c);
                i += 1;
            }
        }
        assert(out.items.len <= src.len);
        return out.items;
    }

    /// Reads the conversion after the `!` at `j` into `conversion`, and returns the index of
    /// the `:` or `}` after it, past spaces, with CPython's messages for what else follows.
    fn conversionOf(p: *Parser, body: []const u8, j: u32, conversion: *u8) Error!u32 {
        assert(body[j] == '!');
        conversion.* = body[j + 1];
        if (std.mem.indexOfScalar(u8, "sra", conversion.*) == null) {
            if (conversion.* == ':' or conversion.* == '}') return p.fail("f-string: missing conversion character");
            const fmt = "f-string: invalid conversion character '{c}': expected 's', 'r', or 'a'";
            return p.fail(try p.gpa.print(fmt, .{conversion.*}));
        }
        var k = j + 2;
        while (k < body.len and (body[k] == ' ' or body[k] == '\t' or body[k] == '\x0c')) k += 1;
        assert(k < body.len);
        const c = body[k];
        if (c == ':' or c == '}') return k;
        if (c < 0x20 and c != '\n' and c != '\r') {
            return p.fail(try p.gpa.print("invalid non-printable character U+{X:0>4}", .{c}));
        }
        return p.fail("f-string: expecting ':' or '}'");
    }

    /// Fails with `text` at `line`, a line inside a string token that spans lines.
    fn failAt(p: *Parser, text: []const u8, line: u32) Error {
        assert(line >= 1);
        const err = p.fail(text);
        p.lex.error_line = line;
        p.lex.error_col = 0;
        return err;
    }

    /// Parses the expression `src` of a replacement field, which starts at `start`.
    fn subExpression(p: *Parser, src: []const u8, start: Pos) Error!*Expr {
        // The column base puts the expression at its column after the parenthesis. The space
        // after it keeps a trailing backslash from joining the closing line.
        const wrapped = try std.mem.concat(p.gpa, u8, &.{ "(", src, " \n)" });
        var sub: Parser = .{
            .gpa = p.gpa,
            .lex = .init(wrapped),
            .tok = undefined,
            .functions = p.functions,
            .ast_mode = p.ast_mode,
            .last_line = start.line,
        };
        sub.lex.line = start.line;
        sub.lex.col_base = @max(start.col, 1) - 1;
        sub.tok = try sub.lex.next();
        const e = sub.starExpressions() catch |err| {
            if (p.lex.message.len == 0) {
                p.lex.message = if (sub.lex.message.len != 0) sub.lex.message else if (p.template) "t-string: invalid syntax" else "f-string: invalid syntax";
                // Two expressions side by side inside the field's parentheses read as a missing
                // comma, as CPython's `invalid_expression` rule reports.
                if (std.mem.eql(u8, p.lex.message, "invalid syntax") and startsExpression(sub.tok)) {
                    p.lex.message = "invalid syntax. Perhaps you forgot a comma?";
                }
                p.lex.error_line = start.line;
                p.lex.error_col = start.col + 1;
            }
            return err;
        };
        if (sub.tok.kind != .end and sub.tok.kind != .newline) return p.fail("f-string: invalid syntax");
        return e;
    }

    /// Whether `t` can start an expression after another one.
    fn startsExpression(t: Token) bool {
        if (t.kind == .name or t.kind == .number or t.kind == .string) return true;
        if (t.kind != .op or t.text.len != 1) return false;
        return std.mem.indexOfScalar(u8, "([{", t.text[0]) != null;
    }

    fn matchStmt(p: *Parser) Error!?*Stmt {
        // `match` is a soft keyword: only `match subject:` starts a statement.
        const save_lex = p.lex;
        const save_tok = p.tok;
        const save_ahead = p.ahead;
        const line = p.here();
        _ = try p.advance();
        const subject = p.starList(true) catch null;
        if (subject == null or !p.isOp(":")) {
            p.lex = save_lex;
            p.tok = save_tok;
            p.ahead = save_ahead;
            return null;
        }
        _ = try p.advance();
        if (p.tok.kind != .newline) return p.fail("invalid syntax");
        _ = try p.advance();
        if (p.tok.kind != .indent) return p.fail("expected an indented block");
        _ = try p.advance();
        var cases: std.ArrayList(ast.Case) = .empty;
        while (p.isWord("case")) {
            _ = try p.advance();
            const pattern = try p.patternTop();
            const guard = if (try p.takeWord("if")) try p.namedExpression() else null;
            const body = try p.block();
            try cases.append(p.gpa, .{ .pattern = pattern, .guard = guard, .body = body });
        }
        if (p.tok.kind != .dedent) return p.fail("invalid syntax");
        _ = try p.advance();
        return try p.stmt(line, .{ .match = .{ .subject = subject.?, .cases = cases.items } });
    }

    fn pat(p: *Parser, start: Pos, kind: @FieldType(ast.Pattern, "kind")) Error!*ast.Pattern {
        const node = try p.gpa.create(ast.Pattern);
        node.* = .{ .line = start.line, .span = p.spanFrom(start), .kind = kind };
        return node;
    }

    fn patternTop(p: *Parser) Error!*ast.Pattern {
        const line = p.here();
        const first = try p.patternAs();
        if (!p.isOp(",")) return first;
        var items: std.ArrayList(*ast.Pattern) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp(":") or p.isWord("if")) break;
            try items.append(p.gpa, try p.patternAs());
        }
        return p.pat(line, .{ .sequence = items.items });
    }

    fn patternAs(p: *Parser) Error!*ast.Pattern {
        const line = p.here();
        if (try p.takeOp("*")) {
            const name = try p.identifier();
            return p.pat(line, .{ .star = if (std.mem.eql(u8, name, "_")) null else name });
        }
        var first = try p.patternClosed();
        if (p.isOp("|")) {
            var alts: std.ArrayList(*ast.Pattern) = .empty;
            try alts.append(p.gpa, first);
            while (try p.takeOp("|")) try alts.append(p.gpa, try p.patternClosed());
            first = try p.pat(line, .{ .alternatives = alts.items });
        }
        if (try p.takeWord("as")) {
            const name = try p.identifier();
            if (std.mem.eql(u8, name, "_")) return p.fail("cannot use '_' as a target");
            return p.pat(line, .{ .as = .{ .pattern = first, .name = name } });
        }
        return first;
    }

    fn patternClosed(p: *Parser) Error!*ast.Pattern {
        const line = p.here();
        if (try p.takeOp("(")) {
            if (try p.takeOp(")")) return p.pat(line, .{ .sequence = &.{} });
            const inner = try p.patternAs();
            if (try p.takeOp(")")) {
                // A star needs a comma to make a sequence, as `(*x,)` does.
                if (inner.kind == .star) return p.fail("cannot use starred expression here");
                return inner;
            }
            var items: std.ArrayList(*ast.Pattern) = .empty;
            try items.append(p.gpa, inner);
            while (try p.takeOp(",")) {
                if (p.isOp(")")) break;
                try items.append(p.gpa, try p.patternAs());
            }
            try p.expectOp(")");
            return p.pat(line, .{ .sequence = items.items });
        }
        if (try p.takeOp("[")) {
            var items: std.ArrayList(*ast.Pattern) = .empty;
            while (!p.isOp("]")) {
                try items.append(p.gpa, try p.patternAs());
                if (!try p.takeOp(",")) break;
            }
            try p.expectOp("]");
            return p.pat(line, .{ .sequence = items.items });
        }
        if (try p.takeOp("{")) return p.patternMapping(line);
        if (p.tok.kind == .name and !isKeyword(p.tok.text)) return p.patternName(line);
        if (p.isWord("None")) {
            _ = try p.advance();
            return p.pat(line, .{ .singleton = .none });
        }
        if (p.isWord("True") or p.isWord("False")) {
            const t = try p.advance();
            return p.pat(line, .{ .singleton = if (t.text[0] == 'T') .true else .false });
        }
        // A literal is a signed number or a complex sum, so `|` stays the pattern operator.
        const value = unplus(try p.binary(4));
        if (value.kind == .binop) value.kind.binop.left = unplus(value.kind.binop.left);
        return p.pat(line, .{ .value = value });
    }

    /// A number with a plus sign in a pattern is the number itself, as CPython reads it.
    fn unplus(e: *Expr) *Expr {
        if (e.kind != .unary) return e;
        const u = e.kind.unary;
        if (u.op != .pos or u.operand.kind != .constant) return e;
        assert(u.operand.line != 0);
        return u.operand;
    }

    fn patternName(p: *Parser, line: Pos) Error!*ast.Pattern {
        const n = try p.peek();
        const dotted = n.kind == .op and (std.mem.eql(u8, n.text, ".") or std.mem.eql(u8, n.text, "("));
        if (!dotted) {
            const name = (try p.advance()).text;
            return p.pat(line, .{ .capture = if (std.mem.eql(u8, name, "_")) null else name });
        }
        var e = try p.new(line, .{ .name = (try p.advance()).text });
        while (try p.takeOp(".")) e = try p.new(line, .{ .attribute = .{ .value = e, .name = try p.identifier() } });
        if (!try p.takeOp("(")) return p.pat(line, .{ .value = e });
        var pats: std.ArrayList(*ast.Pattern) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var kw: std.ArrayList(*ast.Pattern) = .empty;
        while (!p.isOp(")")) {
            const nn = try p.peek();
            if (p.tok.kind == .name and isAssign(nn)) {
                try names.append(p.gpa, (try p.advance()).text);
                _ = try p.advance();
                try kw.append(p.gpa, try p.patternAs());
            } else {
                if (names.items.len != 0) return p.fail("positional patterns follow keyword patterns");
                try pats.append(p.gpa, try p.patternAs());
            }
            if (!try p.takeOp(",")) break;
        }
        try p.expectOp(")");
        return p.pat(line, .{ .class = .{ .cls = e, .patterns = pats.items, .names = names.items, .kw_patterns = kw.items } });
    }

    fn patternMapping(p: *Parser, line: Pos) Error!*ast.Pattern {
        var keys: std.ArrayList(*Expr) = .empty;
        var pats: std.ArrayList(*ast.Pattern) = .empty;
        var rest: ?[]const u8 = null;
        while (!p.isOp("}")) {
            // The `**` capture comes last and names a variable.
            if (rest != null) return p.fail("invalid syntax");
            if (try p.takeOp("**")) {
                rest = try p.identifier();
                if (std.mem.eql(u8, rest.?, "_")) return p.fail("invalid syntax");
            } else {
                const key = if (p.isWord("None") or p.isWord("True") or p.isWord("False")) try p.atom() else try p.bitwiseOr();
                try keys.append(p.gpa, key);
                try p.expectOp(":");
                try pats.append(p.gpa, try p.patternAs());
            }
            if (!try p.takeOp(",")) break;
        }
        try p.expectOp("}");
        return p.pat(line, .{ .mapping = .{ .keys = keys.items, .patterns = pats.items, .rest = rest } });
    }
};
