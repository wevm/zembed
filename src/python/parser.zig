//! A recursive descent parser for Python 3.14's grammar, from tokens to the syntax tree in
//! `ast.zig`. It follows the precedence of CPython's PEG grammar (`Grammar/python.gram`) and
//! decodes string literals, including f-strings, whose replacement fields it parses again.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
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

pub const Parser = struct {
    gpa: Allocator,
    lex: lexer.Lexer,
    tok: Token,
    ahead: ?Token = null,
    /// Nesting of function bodies, for `return`, `yield` and `await` checks.
    functions: u32 = 0,
    loops: u32 = 0,

    pub fn init(gpa: Allocator, src: []const u8) Error!Parser {
        var p: Parser = .{ .gpa = gpa, .lex = .init(src), .tok = undefined };
        p.tok = try p.lex.next();
        return p;
    }

    pub fn message(p: *const Parser) []const u8 {
        return if (p.lex.message.len != 0) p.lex.message else "invalid syntax";
    }

    pub fn errorLine(p: *const Parser) u32 {
        return if (p.lex.error_line != 0) p.lex.error_line else p.tok.line;
    }

    fn fail(p: *Parser, text: []const u8) Error {
        if (p.lex.message.len == 0) {
            p.lex.message = text;
            p.lex.error_line = p.tok.line;
        }
        return error.SyntaxError;
    }

    fn advance(p: *Parser) Error!Token {
        const t = p.tok;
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
            if (std.mem.eql(u8, text, ":")) return p.fail("expected ':'");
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

    fn new(p: *Parser, line: u32, kind: @FieldType(Expr, "kind")) Error!*Expr {
        const e = try p.gpa.create(Expr);
        e.* = .{ .line = line, .kind = kind };
        return e;
    }

    fn stmt(p: *Parser, line: u32, kind: @FieldType(Stmt, "kind")) Error!*Stmt {
        const s = try p.gpa.create(Stmt);
        s.* = .{ .line = line, .kind = kind };
        return s;
    }

    pub fn module(p: *Parser) Error!ast.Module {
        var body: std.ArrayList(*Stmt) = .empty;
        while (p.tok.kind != .end) {
            if (p.tok.kind == .newline) {
                _ = try p.advance();
                continue;
            }
            if (p.tok.kind == .indent) return p.fail("unexpected indent");
            try p.statement(&body);
        }
        return .{ .body = body.items };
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
        const line = p.tok.line;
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
        const line = p.tok.line;
        while (try p.takeOp("@")) {
            try decorators.append(p.gpa, try p.namedExpression());
            if (p.tok.kind != .newline) return p.fail("invalid syntax");
            _ = try p.advance();
        }
        if (p.isWord("def")) return p.funcDef(decorators.items, false, line);
        if (p.isWord("class")) return p.classDef(decorators.items, line);
        if (try p.takeWord("async")) {
            if (p.isWord("def")) return p.funcDef(decorators.items, true, line);
        }
        return p.fail("invalid syntax");
    }

    fn ifStmt(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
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
        const line = (try p.advance()).line;
        const cond = try p.namedExpression();
        p.loops += 1;
        const body = try p.block();
        p.loops -= 1;
        const else_body = if (try p.takeWord("else")) try p.block() else @as([]*Stmt, &.{});
        return p.stmt(line, .{ .@"while" = .{ .cond = cond, .body = body, .else_body = else_body } });
    }

    fn forStmt(p: *Parser, is_async: bool, line: u32) Error!*Stmt {
        _ = try p.advance();
        const for_target = try p.targetList();
        try p.expectWord("in");
        const iter = try p.starExpressions();
        p.loops += 1;
        const body = try p.block();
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
        const line = (try p.advance()).line;
        const body = try p.block();
        var handlers: std.ArrayList(ast.Handler) = .empty;
        var star = false;
        while (p.isWord("except")) {
            const hline = (try p.advance()).line;
            if (try p.takeOp("*")) star = true;
            var h: ast.Handler = .{ .type = null, .name = null, .body = &.{}, .line = hline };
            if (!p.isOp(":")) {
                h.type = try p.expression();
                if (p.isOp(",")) {
                    var items: std.ArrayList(*Expr) = .empty;
                    try items.append(p.gpa, h.type.?);
                    while (try p.takeOp(",")) try items.append(p.gpa, try p.expression());
                    h.type = try p.new(hline, .{ .tuple = items.items });
                }
                if (try p.takeWord("as")) h.name = try p.identifier();
            }
            h.body = try p.block();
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

    fn withStmt(p: *Parser, is_async: bool, line: u32) Error!*Stmt {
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

    fn funcDef(p: *Parser, decorators: []*Expr, is_async: bool, line: u32) Error!*Stmt {
        _ = try p.advance();
        const name = try p.identifier();
        if (p.isOp("[")) try p.skipTypeParams();
        try p.expectOp("(");
        const args = try p.parameters(")", true);
        try p.expectOp(")");
        const returns = if (try p.takeOp("->")) try p.expression() else null;
        const loops = p.loops;
        p.loops = 0;
        p.functions += 1;
        const body = try p.block();
        p.functions -= 1;
        p.loops = loops;
        return p.stmt(line, .{ .function = .{
            .name = name,
            .args = args,
            .body = body,
            .decorators = decorators,
            .returns = returns,
            .is_async = is_async,
        } });
    }

    fn skipTypeParams(p: *Parser) Error!void {
        var depth: u32 = 0;
        while (true) {
            const t = try p.advance();
            if (t.kind == .op and std.mem.eql(u8, t.text, "[")) depth += 1;
            if (t.kind == .op and std.mem.eql(u8, t.text, "]")) {
                depth -= 1;
                if (depth == 0) return;
            }
            if (t.kind == .end) return p.fail("invalid syntax");
        }
    }

    fn classDef(p: *Parser, decorators: []*Expr, line: u32) Error!*Stmt {
        _ = try p.advance();
        const name = try p.identifier();
        if (p.isOp("[")) try p.skipTypeParams();
        var bases: []*Expr = &.{};
        var kws: []ast.Keyword = &.{};
        if (try p.takeOp("(")) {
            try p.callArguments(&bases, &kws);
        }
        const loops = p.loops;
        const functions = p.functions;
        p.loops = 0;
        p.functions = 0;
        const body = try p.block();
        p.loops = loops;
        p.functions = functions;
        return p.stmt(line, .{ .class = .{
            .name = name,
            .bases = bases,
            .keywords = kws,
            .body = body,
            .decorators = decorators,
        } });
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
                    a.vararg = try p.param(annotated and !p.isOp("*"));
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

    fn param(p: *Parser, annotated: bool) Error!ast.Arg {
        const line = p.tok.line;
        const name = try p.identifier();
        const annotation = if (annotated and try p.takeOp(":")) try p.expression() else null;
        return .{ .name = name, .annotation = annotation, .line = line };
    }

    fn simple(p: *Parser) Error!*Stmt {
        const line = p.tok.line;
        if (p.tok.kind == .name) {
            const w = p.tok.text;
            if (std.mem.eql(u8, w, "pass")) {
                _ = try p.advance();
                return p.stmt(line, .pass);
            }
            if (std.mem.eql(u8, w, "break")) {
                _ = try p.advance();
                if (p.loops == 0) return p.fail("'break' outside loop");
                return p.stmt(line, .@"break");
            }
            if (std.mem.eql(u8, w, "continue")) {
                _ = try p.advance();
                if (p.loops == 0) return p.fail("'continue' not properly in loop");
                return p.stmt(line, .@"continue");
            }
            if (std.mem.eql(u8, w, "return")) return p.returnStmt();
            if (std.mem.eql(u8, w, "yield")) return p.stmt(line, .{ .expr = try p.yieldExpr() });
            if (std.mem.eql(u8, w, "raise")) return p.raiseStmt();
            if (std.mem.eql(u8, w, "global") or std.mem.eql(u8, w, "nonlocal")) return p.scopeStmt();
            if (std.mem.eql(u8, w, "del")) {
                _ = try p.advance();
                const targets = try p.exprList();
                return p.stmt(line, .{ .delete = targets });
            }
            if (std.mem.eql(u8, w, "assert")) {
                _ = try p.advance();
                const cond = try p.expression();
                const msg = if (try p.takeOp(",")) try p.expression() else null;
                return p.stmt(line, .{ .assert = .{ .cond = cond, .msg = msg } });
            }
            if (std.mem.eql(u8, w, "import")) return p.importStmt();
            if (std.mem.eql(u8, w, "from")) return p.fromStmt();
            if (std.mem.eql(u8, w, "type")) {
                const n = try p.peek();
                if (n.kind == .name) return p.typeAlias();
            }
        }
        return p.exprStmt();
    }

    fn typeAlias(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
        const name = try p.identifier();
        if (p.isOp("[")) try p.skipTypeParams();
        try p.expectOp("=");
        _ = try p.expression();
        const alias = try p.new(line, .{ .name = name });
        const value = try p.new(line, .{ .constant = .none });
        return p.stmt(line, .{ .assign = .{ .targets = try p.gpa.dupe(*Expr, &.{alias}), .value = value } });
    }

    fn returnStmt(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
        if (p.functions == 0) return p.fail("'return' outside function");
        const value = if (p.tok.kind == .newline or p.isOp(";")) null else try p.starExpressions();
        return p.stmt(line, .{ .@"return" = value });
    }

    fn raiseStmt(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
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
        if (std.mem.eql(u8, t.text, "global")) return p.stmt(t.line, .{ .global = names.items });
        return p.stmt(t.line, .{ .nonlocal = names.items });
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

    fn importStmt(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
        var names: std.ArrayList(ast.Alias) = .empty;
        while (true) {
            const name = try p.dottedName();
            const asname = if (try p.takeWord("as")) try p.identifier() else null;
            try names.append(p.gpa, .{ .name = name, .asname = asname });
            if (!try p.takeOp(",")) break;
        }
        return p.stmt(line, .{ .import = names.items });
    }

    fn fromStmt(p: *Parser) Error!*Stmt {
        const line = (try p.advance()).line;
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
        if (try p.takeOp("*")) {
            try names.append(p.gpa, .{ .name = "*", .asname = null });
        } else {
            const paren = try p.takeOp("(");
            while (true) {
                const name = try p.identifier();
                const asname = if (try p.takeWord("as")) try p.identifier() else null;
                try names.append(p.gpa, .{ .name = name, .asname = asname });
                if (!try p.takeOp(",")) break;
                if (paren and p.isOp(")")) break;
            }
            if (paren) try p.expectOp(")");
        }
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
        const line = p.tok.line;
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
                try p.checkTarget(first, false);
                const annotation = try p.expression();
                const value = if (try p.takeOp("=")) try p.assignValue() else null;
                const simple_name = first.kind == .name;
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
        for (targets.items) |t| try p.checkTarget(t, true);
        return p.stmt(line, .{ .assign = .{ .targets = targets.items, .value = value } });
    }

    fn assignValue(p: *Parser) Error!*Expr {
        if (p.isWord("yield")) return p.yieldExpr();
        return p.starExpressions();
    }

    fn checkTarget(p: *Parser, e: *Expr, multiple: bool) Error!void {
        switch (e.kind) {
            .name, .attribute, .subscript => {},
            .tuple, .list => |items| {
                if (!multiple) return p.fail("illegal expression for augmented assignment");
                for (items) |item| try p.checkTarget(item, true);
            },
            .starred => |inner| try p.checkTarget(inner, multiple),
            .call => return p.fail("cannot assign to function call here. Maybe you meant '==' instead of '='?"),
            .constant => return p.fail("cannot assign to literal here. Maybe you meant '==' instead of '='?"),
            else => return p.fail("cannot assign to expression here. Maybe you meant '==' instead of '='?"),
        }
    }

    fn targetList(p: *Parser) Error!*Expr {
        const line = p.tok.line;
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
        const line = p.tok.line;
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
    pub fn starExpressions(p: *Parser) Error!*Expr {
        const line = p.tok.line;
        const first = try p.starExpression();
        if (!p.isOp(",")) return first;
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.endsExpression()) break;
            try items.append(p.gpa, try p.starExpression());
        }
        return p.new(line, .{ .tuple = items.items });
    }

    fn endsExpression(p: *const Parser) bool {
        if (p.tok.kind == .newline or p.tok.kind == .end) return true;
        if (p.tok.kind != .op) return p.isWord("in") or p.isWord("for");
        for ([_][]const u8{ ")", "]", "}", "=", ";", ":" }) |op| if (p.isOp(op)) return true;
        return augOp(p.tok.text) != null;
    }

    fn starExpression(p: *Parser) Error!*Expr {
        const line = p.tok.line;
        if (try p.takeOp("*")) return p.new(line, .{ .starred = try p.bitwiseOr() });
        return p.namedExpression();
    }

    fn namedExpression(p: *Parser) Error!*Expr {
        if (p.tok.kind == .name and !isKeyword(p.tok.text)) {
            const n = try p.peek();
            if (n.kind == .op and std.mem.eql(u8, n.text, ":=")) {
                const line = p.tok.line;
                const name = (try p.advance()).text;
                _ = try p.advance();
                return p.new(line, .{ .named = .{ .target = name, .value = try p.expression() } });
            }
        }
        return p.expression();
    }

    pub fn expression(p: *Parser) Error!*Expr {
        const line = p.tok.line;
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
        const line = (try p.advance()).line;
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
        const line = p.tok.line;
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
        const line = p.tok.line;
        if (try p.takeWord("not")) return p.new(line, .{ .unary = .{ .op = .not, .operand = try p.inversion() } });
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
        const line = p.tok.line;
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
                    const line = p.tok.line;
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
        const line = p.tok.line;
        const op: ?ast.UnaryOp = if (p.isOp("-")) .neg else if (p.isOp("+")) .pos else if (p.isOp("~")) .invert else null;
        if (op) |o| {
            _ = try p.advance();
            return p.new(line, .{ .unary = .{ .op = o, .operand = try p.factor() } });
        }
        return p.power();
    }

    fn power(p: *Parser) Error!*Expr {
        const line = p.tok.line;
        const base = try p.awaitPrimary();
        if (!try p.takeOp("**")) return base;
        return p.new(line, .{ .binop = .{ .op = .pow, .left = base, .right = try p.factor() } });
    }

    fn awaitPrimary(p: *Parser) Error!*Expr {
        const line = p.tok.line;
        if (try p.takeWord("await")) return p.new(line, .{ .await = try p.primary() });
        return p.primary();
    }

    fn primary(p: *Parser) Error!*Expr {
        var e = try p.atom();
        while (true) {
            const line = p.tok.line;
            if (try p.takeOp(".")) {
                const name = try p.identifier();
                e = try p.new(line, .{ .attribute = .{ .value = e, .name = name } });
            } else if (try p.takeOp("(")) {
                var args: []*Expr = &.{};
                var kws: []ast.Keyword = &.{};
                try p.callArguments(&args, &kws);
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
        const line = p.tok.line;
        const first = try p.sliceItem();
        if (!p.isOp(",")) return first;
        var items: std.ArrayList(*Expr) = .empty;
        try items.append(p.gpa, first);
        while (try p.takeOp(",")) {
            if (p.isOp("]")) break;
            try items.append(p.gpa, try p.sliceItem());
        }
        return p.new(line, .{ .tuple = items.items });
    }

    fn sliceItem(p: *Parser) Error!*Expr {
        const line = p.tok.line;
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

    /// Arguments after the opening parenthesis, through the closing one.
    fn callArguments(p: *Parser, args_out: *[]*Expr, kws_out: *[]ast.Keyword) Error!void {
        var args: std.ArrayList(*Expr) = .empty;
        var kws: std.ArrayList(ast.Keyword) = .empty;
        while (!p.isOp(")")) {
            const line = p.tok.line;
            if (try p.takeOp("**")) {
                try kws.append(p.gpa, .{ .name = null, .value = try p.expression() });
            } else if (try p.takeOp("*")) {
                try args.append(p.gpa, try p.new(line, .{ .starred = try p.expression() }));
            } else if (p.tok.kind == .name and !isKeyword(p.tok.text) and isAssign(try p.peek())) {
                const name = (try p.advance()).text;
                _ = try p.advance();
                try kws.append(p.gpa, .{ .name = name, .value = try p.expression() });
            } else {
                var e = try p.namedExpression();
                if (p.isWord("for") or p.isWord("async")) {
                    const gens = try p.comprehensions();
                    e = try p.new(line, .{ .generator = .{ .elt = e, .generators = gens } });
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
            if (!try p.takeWord("for")) break;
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
        const line = (try p.advance()).line;
        if (p.functions == 0) return p.fail("'yield' outside function");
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
                return p.new(t.line, .{ .constant = try p.number(t.text) });
            },
            .string => return p.stringAtom(),
            .op => {},
            else => return p.fail("invalid syntax"),
        }
        if (try p.takeOp("(")) return p.parenthesized(t.line);
        if (try p.takeOp("[")) return p.listAtom(t.line);
        if (try p.takeOp("{")) return p.braceAtom(t.line);
        if (try p.takeOp("...")) return p.new(t.line, .{ .constant = .ellipsis });
        return p.fail("invalid syntax");
    }

    fn atomName(p: *Parser) Error!*Expr {
        const t = p.tok;
        const consts = [_]struct { []const u8, ast.Constant }{
            .{ "None", .none }, .{ "True", .true }, .{ "False", .false },
        };
        for (consts) |c| if (std.mem.eql(u8, c[0], t.text)) {
            _ = try p.advance();
            return p.new(t.line, .{ .constant = c[1] });
        };
        if (std.mem.eql(u8, t.text, "yield")) return p.fail("invalid syntax");
        if (isKeyword(t.text) and !std.mem.eql(u8, t.text, "await")) return p.fail("invalid syntax");
        _ = try p.advance();
        return p.new(t.line, .{ .name = t.text });
    }

    fn parenthesized(p: *Parser, line: u32) Error!*Expr {
        if (try p.takeOp(")")) return p.new(line, .{ .tuple = &.{} });
        if (p.isWord("yield")) {
            const y = try p.yieldExpr();
            try p.expectOp(")");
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

    fn listAtom(p: *Parser, line: u32) Error!*Expr {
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

    fn braceAtom(p: *Parser, line: u32) Error!*Expr {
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

    fn dictRest(p: *Parser, line: u32, key: ?*Expr, value: *Expr) Error!*Expr {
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

    // Adjacent literals concatenate. Any f-string among them makes the whole a joined string.
    fn stringAtom(p: *Parser) Error!*Expr {
        const line = p.tok.line;
        var parts: std.ArrayList(ast.FString) = .empty;
        var text: std.ArrayList(u8) = .empty;
        var is_bytes: ?bool = null;
        var joined = false;
        while (p.tok.kind == .string) {
            const t = try p.advance();
            const lit = strings.split(t.text);
            if (is_bytes != null and is_bytes.? != lit.bytes) return p.fail("cannot mix bytes and nonbytes literals");
            is_bytes = lit.bytes;
            if (lit.fmt) {
                joined = true;
                try p.fstring(lit, &parts, &text, t.line);
            } else {
                strings.decode(p.gpa, lit, &text) catch |err| return p.literalError(err, t.line);
            }
        }
        if (is_bytes.?) return p.new(line, .{ .constant = .{ .bytes = text.items } });
        if (!joined) return p.new(line, .{ .constant = .{ .str = text.items } });
        if (text.items.len != 0) try parts.append(p.gpa, .{ .literal = text.items });
        return p.new(line, .{ .joined = parts.items });
    }

    fn literalError(p: *Parser, err: strings.Error, line: u32) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (p.lex.message.len == 0) {
            p.lex.message = strings.message(err);
            p.lex.error_line = line;
        }
        return error.SyntaxError;
    }

    fn fstring(
        p: *Parser,
        lit: strings.Literal,
        parts: *std.ArrayList(ast.FString),
        text: *std.ArrayList(u8),
        line: u32,
    ) Error!void {
        const body = lit.body;
        var i: u32 = 0;
        var start: u32 = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == '{' and i + 1 < body.len and body[i + 1] == '{') {
                try p.flushLiteral(lit, body[start .. i + 1], text, line);
                i += 2;
                start = i;
            } else if (c == '}' and i + 1 < body.len and body[i + 1] == '}') {
                try p.flushLiteral(lit, body[start .. i + 1], text, line);
                i += 2;
                start = i;
            } else if (c == '{') {
                try p.flushLiteral(lit, body[start..i], text, line);
                if (text.items.len != 0) {
                    try parts.append(p.gpa, .{ .literal = try text.toOwnedSlice(p.gpa) });
                }
                i = try p.field(lit, body, i + 1, parts, line);
                start = i;
            } else if (c == '}') {
                return p.fail("f-string: single '}' is not allowed");
            } else i += 1;
        }
        try p.flushLiteral(lit, body[start..], text, line);
    }

    fn flushLiteral(p: *Parser, lit: strings.Literal, chunk: []const u8, text: *std.ArrayList(u8), line: u32) Error!void {
        var piece = lit;
        piece.body = chunk;
        strings.decode(p.gpa, piece, text) catch |err| return p.literalError(err, line);
    }

    /// Parse a replacement field whose expression starts at `i`, and return the index after it.
    fn field(
        p: *Parser,
        lit: strings.Literal,
        body: []const u8,
        i: u32,
        parts: *std.ArrayList(ast.FString),
        line: u32,
    ) Error!u32 {
        const end = strings.fieldEnd(body, i) orelse return p.fail("f-string: expecting '}'");
        const expr_end = end.expr;
        var src = body[i..expr_end];
        var debug: []const u8 = "";
        const trimmed = std.mem.trimEnd(u8, src, " \t\n");
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '=' and
            !(trimmed.len > 1 and std.mem.indexOfScalar(u8, "=!<>", trimmed[trimmed.len - 2]) != null))
        {
            debug = src;
            src = trimmed[0 .. trimmed.len - 1];
        }
        if (std.mem.trim(u8, src, " \t\n").len == 0) return p.fail("f-string: valid expression required before '}'");
        const value = try p.subExpression(src, line);
        var conversion: u8 = 0;
        var j = expr_end;
        if (body[j] == '!') {
            conversion = body[j + 1];
            if (std.mem.indexOfScalar(u8, "sra", conversion) == null) return p.fail("f-string: invalid conversion character");
            j += 2;
        }
        var spec: ?*Expr = null;
        if (body[j] == ':') {
            var spec_parts: std.ArrayList(ast.FString) = .empty;
            var spec_text: std.ArrayList(u8) = .empty;
            var inner = lit;
            inner.body = body[j + 1 .. end.close];
            try p.fstring(inner, &spec_parts, &spec_text, line);
            if (spec_text.items.len != 0) try spec_parts.append(p.gpa, .{ .literal = spec_text.items });
            spec = try p.new(line, .{ .joined = spec_parts.items });
        }
        if (debug.len != 0 and conversion == 0 and spec == null) conversion = 'r';
        try parts.append(p.gpa, .{ .field = .{ .value = value, .conversion = conversion, .spec = spec, .debug = debug } });
        return end.close + 1;
    }

    fn subExpression(p: *Parser, src: []const u8, line: u32) Error!*Expr {
        const wrapped = try std.mem.concat(p.gpa, u8, &.{ "(", src, "\n)" });
        var sub = try Parser.init(p.gpa, wrapped);
        sub.functions = p.functions;
        sub.lex.line = line;
        const e = sub.starExpressions() catch |err| {
            if (p.lex.message.len == 0) {
                p.lex.message = if (sub.lex.message.len != 0) sub.lex.message else "f-string: invalid syntax";
                p.lex.error_line = line;
            }
            return err;
        };
        if (sub.tok.kind != .end and sub.tok.kind != .newline) return p.fail("f-string: invalid syntax");
        return e;
    }

    fn matchStmt(p: *Parser) Error!?*Stmt {
        // `match` is a soft keyword: only `match subject:` starts a statement.
        const save_lex = p.lex;
        const save_tok = p.tok;
        const save_ahead = p.ahead;
        const line = p.tok.line;
        _ = try p.advance();
        const subject = p.starExpressions() catch null;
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

    fn pat(p: *Parser, line: u32, kind: @FieldType(ast.Pattern, "kind")) Error!*ast.Pattern {
        const node = try p.gpa.create(ast.Pattern);
        node.* = .{ .line = line, .kind = kind };
        return node;
    }

    fn patternTop(p: *Parser) Error!*ast.Pattern {
        const line = p.tok.line;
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
        const line = p.tok.line;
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
            return p.pat(line, .{ .as = .{ .pattern = first, .name = name } });
        }
        return first;
    }

    fn patternClosed(p: *Parser) Error!*ast.Pattern {
        const line = p.tok.line;
        if (try p.takeOp("(")) {
            if (try p.takeOp(")")) return p.pat(line, .{ .sequence = &.{} });
            const inner = try p.patternAs();
            if (try p.takeOp(")")) return inner;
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
        return p.pat(line, .{ .value = try p.bitwiseOr() });
    }

    fn patternName(p: *Parser, line: u32) Error!*ast.Pattern {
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

    fn patternMapping(p: *Parser, line: u32) Error!*ast.Pattern {
        var keys: std.ArrayList(*Expr) = .empty;
        var pats: std.ArrayList(*ast.Pattern) = .empty;
        var rest: ?[]const u8 = null;
        while (!p.isOp("}")) {
            if (try p.takeOp("**")) {
                rest = try p.identifier();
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
