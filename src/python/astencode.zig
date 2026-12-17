//! Encodes a syntax tree that the parser built for `ast` as a wire program (`astwire.zig`).
//! The walk keeps its own stack: it visits each node, then its fields right to left, which
//! writes the program backwards, and reverses it at the end.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const wire = @import("astwire.zig");

const Allocator = std.mem.Allocator;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Cls = wire.Cls;
const Item = wire.Item;
const Loc = wire.Loc;

pub const Error = Allocator.Error;

/// The modes of `compile` for a tree.
pub const Root = union(enum) {
    module: []*Stmt,
    interactive: []*Stmt,
    expression: *Expr,
    func_type: struct { argtypes: []*Expr, returns: *Expr },
};

const Ctx = enum { load, store, del };

/// One field still to write.
const Work = union(enum) {
    item: Item,
    expr: struct { e: *const Expr, ctx: Ctx = .load },
    opt_expr: ?*const Expr,
    exprs: struct { items: []const *Expr, ctx: Ctx = .load },
    opt_exprs: []const ?*Expr,
    stmt: *const Stmt,
    stmts: []const *Stmt,
    str: []const u8,
    opt_str: ?[]const u8,
    strs: []const []const u8,
    arg: *const ast.Arg,
    opt_arg: ?*const ast.Arg,
    args: []const ast.Arg,
    arguments: *const ast.Arguments,
    keyword: *const ast.Keyword,
    keywords: []const ast.Keyword,
    alias: *const ast.Alias,
    aliases: []const ast.Alias,
    comprehension: *const ast.Comprehension,
    comprehensions: []const ast.Comprehension,
    handler: *const ast.Handler,
    handlers: []const ast.Handler,
    withitem: *const ast.WithItem,
    withitems: []const ast.WithItem,
    case: *const ast.Case,
    cases: []const ast.Case,
    pattern: *const ast.Pattern,
    patterns: []const *ast.Pattern,
    type_param: *const ast.TypeParam,
    type_params: []const ast.TypeParam,
    part: struct { part: *const ast.FString, template: bool },
    opt_pattern: ?*const ast.Pattern,
    cmpops: []const ast.CmpOp,
    /// A Name node the tree holds as a string, such as the target of `:=`.
    name_node: struct { id: []const u8, loc: Loc, ctx: Ctx },
    /// The values of a JoinedStr or a TemplateStr.
    parts: struct { items: []const ast.FString, template: bool },
};

/// Returns the program for `root`, backwards in `gpa` memory the caller owns.
pub fn encode(gpa: Allocator, root: Root) Error![]Item {
    var enc: Encoder = .{ .gpa = gpa };
    switch (root) {
        .module => |body| try enc.emit(.Module, null, &.{ .{ .stmts = body }, list(0) }),
        .interactive => |body| try enc.emit(.Interactive, null, &.{.{ .stmts = body }}),
        .expression => |e| try enc.emit(.Expression, null, &.{.{ .expr = .{ .e = e } }}),
        .func_type => |f| try enc.emit(.FunctionType, null, &.{
            .{ .exprs = .{ .items = f.argtypes } },
            .{ .expr = .{ .e = f.returns } },
        }),
    }
    // Each pass pops one field, so the loop ends after one pass per field in the tree.
    while (enc.work.pop()) |w| try enc.visit(w);
    assert(enc.work.items.len == 0);
    assert(enc.items.items.len > 0);
    return enc.items.items;
}

fn list(count: usize) Work {
    return .{ .item = .{ .list = @intCast(count) } };
}

fn value(v: wire.Value) Work {
    return .{ .item = .{ .value = v } };
}

fn int(n: i64) Work {
    return value(.{ .int = n });
}

fn single(cls: Cls) Work {
    assert(!cls.located());
    return .{ .item = .{ .node = .{ .cls = cls, .loc = null } } };
}

/// An identifier, which CPython's parser normalizes to NFKC when it is not ASCII.
fn identifier(s: []const u8) Item {
    for (s) |c| if (c >= 0x80) return .{ .value = .{ .ident = s } };
    return .{ .value = .{ .str = s } };
}

fn defCls(is_async: bool) Cls {
    return if (is_async) .AsyncFunctionDef else .FunctionDef;
}

fn exprLoc(e: *const Expr) Loc {
    return .{
        .line = e.line,
        .col = e.span.col,
        .end_line = e.span.end_line,
        .end_col = e.span.end_col,
    };
}

fn spanLoc(line: u32, span: ast.Span) Loc {
    return .{ .line = line, .col = span.col, .end_line = span.end_line, .end_col = span.end_col };
}

fn ctxCls(ctx: Ctx) Cls {
    return switch (ctx) {
        .load => .Load,
        .store => .Store,
        .del => .Del,
    };
}

fn binCls(op: ast.BinOp) Cls {
    return switch (op) {
        .add => .Add,
        .sub => .Sub,
        .mul => .Mult,
        .matmul => .MatMult,
        .div => .Div,
        .floordiv => .FloorDiv,
        .mod => .Mod,
        .pow => .Pow,
        .lshift => .LShift,
        .rshift => .RShift,
        .bitor => .BitOr,
        .bitxor => .BitXor,
        .bitand => .BitAnd,
    };
}

fn cmpCls(op: ast.CmpOp) Cls {
    return switch (op) {
        .lt => .Lt,
        .le => .LtE,
        .gt => .Gt,
        .ge => .GtE,
        .eq => .Eq,
        .ne => .NotEq,
        .is => .Is,
        .is_not => .IsNot,
        .in => .In,
        .not_in => .NotIn,
    };
}

fn constValue(k: ast.Constant) wire.Value {
    return switch (k) {
        .none => .none,
        .true => .true,
        .false => .false,
        .ellipsis => .ellipsis,
        .int => |d| .{ .digits = d },
        .float => |f| .{ .float = f },
        .imag => |f| .{ .imag = f },
        .str => |s| .{ .str = s },
        .bytes => |b| .{ .bytes = b },
    };
}

const none: Item = .{ .value = .none };

const Encoder = struct {
    gpa: Allocator,
    items: std.ArrayList(Item) = .empty,
    work: std.ArrayList(Work) = .empty,

    /// Writes a node, then queues its fields, which the program holds before it.
    fn emit(enc: *Encoder, cls: Cls, loc: ?Loc, fields: []const Work) Error!void {
        assert(cls.located() == (loc != null));
        try enc.items.append(enc.gpa, .{ .node = .{ .cls = cls, .loc = loc } });
        try enc.work.appendSlice(enc.gpa, fields);
    }

    fn put(enc: *Encoder, item: Item) Error!void {
        try enc.items.append(enc.gpa, item);
    }

    /// Writes a list and queues its items, each as the field `tag` of `Work`.
    fn queueValues(enc: *Encoder, comptime tag: std.meta.Tag(Work), items: anytype) Error!void {
        try enc.put(.{ .list = @intCast(items.len) });
        for (items) |x| try enc.work.append(enc.gpa, @unionInit(Work, @tagName(tag), x));
    }

    /// Writes a list and queues a pointer to each of its items.
    fn queueStructs(enc: *Encoder, comptime tag: std.meta.Tag(Work), items: anytype) Error!void {
        try enc.put(.{ .list = @intCast(items.len) });
        for (items) |*x| try enc.work.append(enc.gpa, @unionInit(Work, @tagName(tag), x));
    }

    fn visit(enc: *Encoder, w: Work) Error!void {
        switch (w) {
            .item => |i| try enc.put(i),
            .expr => |x| try enc.expr(x.e, x.ctx),
            .opt_expr => |x| if (x) |e| try enc.expr(e, .load) else try enc.put(none),
            .exprs => |x| {
                try enc.put(.{ .list = @intCast(x.items.len) });
                for (x.items) |e| try enc.work.append(enc.gpa, .{ .expr = .{
                    .e = e,
                    .ctx = x.ctx,
                } });
            },
            .opt_exprs => |x| try enc.queueValues(.opt_expr, x),
            .stmt => |s| try enc.stmt(s),
            .stmts => |x| try enc.queueValues(.stmt, x),
            .str => |s| try enc.put(identifier(s)),
            .opt_str => |s| try enc.put(if (s) |t| identifier(t) else none),
            .strs => |x| try enc.queueValues(.str, x),
            .arg => |a| try enc.emit(.arg, spanLoc(a.line, a.span), &.{
                .{ .str = a.name },
                .{ .opt_expr = a.annotation },
                value(.none),
            }),
            .opt_arg => |a| if (a) |x| try enc.visit(.{ .arg = x }) else try enc.put(none),
            .args => |x| try enc.queueStructs(.arg, x),
            .arguments => |a| try enc.emit(.arguments, null, &.{
                .{ .args = a.posonly },
                .{ .args = a.args },
                .{ .opt_arg = if (a.vararg) |*v| v else null },
                .{ .args = a.kwonly },
                .{ .opt_exprs = a.kw_defaults },
                .{ .opt_arg = if (a.kwarg) |*v| v else null },
                .{ .exprs = .{ .items = a.defaults } },
            }),
            .keyword => |k| try enc.emit(.keyword, spanLoc(k.line, k.span), &.{
                .{ .opt_str = k.name },
                .{ .expr = .{ .e = k.value } },
            }),
            .keywords => |x| try enc.queueStructs(.keyword, x),
            .alias => |a| try enc.emit(.alias, spanLoc(a.line, a.span), &.{
                .{ .str = a.name },
                .{ .opt_str = a.asname },
            }),
            .aliases => |x| try enc.queueStructs(.alias, x),
            else => try enc.visitMore(w),
        }
    }

    fn visitMore(enc: *Encoder, w: Work) Error!void {
        switch (w) {
            .comprehension => |c| try enc.emit(.comprehension, null, &.{
                .{ .expr = .{ .e = c.target, .ctx = .store } },
                .{ .expr = .{ .e = c.iter } },
                .{ .exprs = .{ .items = c.ifs } },
                int(@intFromBool(c.is_async)),
            }),
            .comprehensions => |x| try enc.queueStructs(.comprehension, x),
            .handler => |h| try enc.emit(.ExceptHandler, spanLoc(h.line, h.span), &.{
                .{ .opt_expr = h.type },
                .{ .opt_str = h.name },
                .{ .stmts = h.body },
            }),
            .handlers => |x| try enc.queueStructs(.handler, x),
            .withitem => |i| try enc.emit(.withitem, null, &.{
                .{ .expr = .{ .e = i.context } },
                if (i.vars) |v| .{ .expr = .{ .e = v, .ctx = .store } } else value(.none),
            }),
            .withitems => |x| try enc.queueStructs(.withitem, x),
            .case => |c| try enc.emit(.match_case, null, &.{
                .{ .pattern = c.pattern },
                .{ .opt_expr = c.guard },
                .{ .stmts = c.body },
            }),
            .cases => |x| try enc.queueStructs(.case, x),
            .pattern => |p| try enc.pattern(p),
            .opt_pattern => |x| if (x) |p| try enc.pattern(p) else try enc.put(none),
            .patterns => |x| try enc.queueValues(.pattern, x),
            .type_param => |t| try enc.typeParam(t),
            .type_params => |x| try enc.queueStructs(.type_param, x),
            .parts => |x| {
                try enc.put(.{ .list = @intCast(x.items.len) });
                for (x.items) |*p| {
                    try enc.work.append(enc.gpa, .{ .part = .{
                        .part = p,
                        .template = x.template,
                    } });
                }
            },
            .part => |x| try enc.part(x.part, x.template),
            .cmpops => |x| {
                try enc.put(.{ .list = @intCast(x.len) });
                for (x) |op| try enc.work.append(enc.gpa, single(cmpCls(op)));
            },
            .name_node => |n| try enc.emit(.Name, n.loc, &.{
                .{ .str = n.id },
                single(ctxCls(n.ctx)),
            }),
            else => unreachable,
        }
    }

    fn part(enc: *Encoder, p: *const ast.FString, template: bool) Error!void {
        switch (p.*) {
            .literal => |l| try enc.emit(.Constant, spanLoc(l.line, l.span), &.{
                .{ .str = l.text },
                value(.none),
            }),
            .field => |f| {
                const conversion: i64 = if (f.conversion == 0) -1 else f.conversion;
                const loc = spanLoc(f.line, f.span);
                const spec: Work = .{ .opt_expr = f.spec };
                if (template) return enc.emit(.Interpolation, loc, &.{
                    .{ .expr = .{ .e = f.value } },
                    .{ .str = f.source },
                    int(conversion),
                    spec,
                });
                try enc.emit(.FormattedValue, loc, &.{
                    .{ .expr = .{ .e = f.value } },
                    int(conversion),
                    spec,
                });
            },
        }
    }

    fn typeParam(enc: *Encoder, t: *const ast.TypeParam) Error!void {
        const loc = spanLoc(t.line, t.span);
        const default: Work = .{ .opt_expr = t.default };
        switch (t.kind) {
            .typevar => try enc.emit(.TypeVar, loc, &.{
                .{ .str = t.name },
                .{ .opt_expr = t.bound },
                default,
            }),
            .paramspec => try enc.emit(.ParamSpec, loc, &.{ .{ .str = t.name }, default }),
            .typevartuple => try enc.emit(.TypeVarTuple, loc, &.{ .{ .str = t.name }, default }),
        }
    }

    fn pattern(enc: *Encoder, p: *const ast.Pattern) Error!void {
        const loc = spanLoc(p.line, p.span);
        switch (p.kind) {
            .value => |e| try enc.emit(.MatchValue, loc, &.{.{ .expr = .{ .e = e } }}),
            .singleton => |k| try enc.emit(.MatchSingleton, loc, &.{value(constValue(k))}),
            .capture => |n| try enc.emit(.MatchAs, loc, &.{ value(.none), .{ .opt_str = n } }),
            .sequence => |x| try enc.emit(.MatchSequence, loc, &.{.{ .patterns = x }}),
            .star => |n| try enc.emit(.MatchStar, loc, &.{.{ .opt_str = n }}),
            .mapping => |m| try enc.emit(.MatchMapping, loc, &.{
                .{ .exprs = .{ .items = m.keys } },
                .{ .patterns = m.patterns },
                .{ .opt_str = m.rest },
            }),
            .class => |c| try enc.emit(.MatchClass, loc, &.{
                .{ .expr = .{ .e = c.cls } },
                .{ .patterns = c.patterns },
                .{ .strs = c.names },
                .{ .patterns = c.kw_patterns },
            }),
            .as => |a| try enc.emit(.MatchAs, loc, &.{
                .{ .opt_pattern = a.pattern },
                .{ .opt_str = a.name },
            }),
            .alternatives => |x| try enc.emit(.MatchOr, loc, &.{.{ .patterns = x }}),
        }
    }

    fn expr(enc: *Encoder, e: *const Expr, ctx: Ctx) Error!void {
        const loc = exprLoc(e);
        const c = single(ctxCls(ctx));
        switch (e.kind) {
            .name => |n| try enc.emit(.Name, loc, &.{ .{ .str = n }, c }),
            .constant => |k| try enc.emit(.Constant, loc, &.{
                value(constValue(k)),
                if (e.u_kind) .{ .str = "u" } else value(.none),
            }),
            .joined => |x| try enc.emit(.JoinedStr, loc, &.{.{ .parts = .{
                .items = x,
                .template = false,
            } }}),
            .template => |x| try enc.emit(.TemplateStr, loc, &.{.{ .parts = .{
                .items = x,
                .template = true,
            } }}),
            .binop => |b| try enc.emit(.BinOp, loc, &.{
                .{ .expr = .{ .e = b.left } },
                single(binCls(b.op)),
                .{ .expr = .{ .e = b.right } },
            }),
            .unary => |u| try enc.emit(.UnaryOp, loc, &.{
                single(switch (u.op) {
                    .neg => .USub,
                    .pos => .UAdd,
                    .invert => .Invert,
                    .not => .Not,
                }),
                .{ .expr = .{ .e = u.operand } },
            }),
            .boolop => |b| try enc.emit(.BoolOp, loc, &.{
                single(if (b.is_and) .And else .Or),
                .{ .exprs = .{ .items = b.values } },
            }),
            .compare => |x| try enc.emit(.Compare, loc, &.{
                .{ .expr = .{ .e = x.left } },
                .{ .cmpops = x.ops },
                .{ .exprs = .{ .items = x.rights } },
            }),
            .call => |x| try enc.emit(.Call, loc, &.{
                .{ .expr = .{ .e = x.func } },
                .{ .exprs = .{ .items = x.args } },
                .{ .keywords = x.keywords },
            }),
            .attribute => |a| try enc.emit(.Attribute, loc, &.{
                .{ .expr = .{ .e = a.value } },
                .{ .str = a.name },
                c,
            }),
            .subscript => |s| try enc.emit(.Subscript, loc, &.{
                .{ .expr = .{ .e = s.value } },
                .{ .expr = .{ .e = s.index } },
                c,
            }),
            else => try enc.exprMore(e, loc, ctx),
        }
    }

    fn exprMore(enc: *Encoder, e: *const Expr, loc: Loc, ctx: Ctx) Error!void {
        const c = single(ctxCls(ctx));
        switch (e.kind) {
            .slice => |s| try enc.emit(.Slice, loc, &.{
                .{ .opt_expr = s.lower },
                .{ .opt_expr = s.upper },
                .{ .opt_expr = s.step },
            }),
            .starred => |x| try enc.emit(.Starred, loc, &.{
                .{ .expr = .{ .e = x, .ctx = ctx } },
                c,
            }),
            .list => |x| try enc.emit(.List, loc, &.{
                .{ .exprs = .{ .items = x, .ctx = ctx } },
                c,
            }),
            .tuple => |x| try enc.emit(.Tuple, loc, &.{
                .{ .exprs = .{ .items = x, .ctx = ctx } },
                c,
            }),
            .set => |x| try enc.emit(.Set, loc, &.{.{ .exprs = .{ .items = x } }}),
            .dict => |d| try enc.emit(.Dict, loc, &.{
                .{ .opt_exprs = d.keys },
                .{ .exprs = .{ .items = d.values } },
            }),
            .list_comp, .set_comp, .generator => |x| {
                const cls: Cls = switch (e.kind) {
                    .list_comp => .ListComp,
                    .set_comp => .SetComp,
                    else => .GeneratorExp,
                };
                try enc.emit(cls, loc, &.{
                    .{ .expr = .{ .e = x.elt } },
                    .{ .comprehensions = x.generators },
                });
            },
            .dict_comp => |x| try enc.emit(.DictComp, loc, &.{
                .{ .expr = .{ .e = x.key } },
                .{ .expr = .{ .e = x.value } },
                .{ .comprehensions = x.generators },
            }),
            .lambda => |l| try enc.emit(.Lambda, loc, &.{
                .{ .arguments = l.args },
                .{ .expr = .{ .e = l.body } },
            }),
            .if_exp => |i| try enc.emit(.IfExp, loc, &.{
                .{ .expr = .{ .e = i.cond } },
                .{ .expr = .{ .e = i.body } },
                .{ .expr = .{ .e = i.else_body } },
            }),
            .named => |n| {
                const len: u32 = @intCast(n.target.len);
                const target: Loc = .{
                    .line = e.line,
                    .col = loc.col,
                    .end_line = e.line,
                    .end_col = loc.col + len,
                };
                try enc.emit(.NamedExpr, loc, &.{
                    .{ .name_node = .{ .id = n.target, .loc = target, .ctx = .store } },
                    .{ .expr = .{ .e = n.value } },
                });
            },
            .yield => |x| try enc.emit(.Yield, loc, &.{.{ .opt_expr = x }}),
            .yield_from => |x| try enc.emit(.YieldFrom, loc, &.{.{ .expr = .{ .e = x } }}),
            .await => |x| try enc.emit(.Await, loc, &.{.{ .expr = .{ .e = x } }}),
            else => unreachable,
        }
    }

    fn stmt(enc: *Encoder, s: *const Stmt) Error!void {
        const loc = spanLoc(s.line, s.span);
        switch (s.kind) {
            .function => |f| try enc.emit(defCls(f.is_async), loc, &.{
                .{ .str = f.name },
                .{ .arguments = f.args },
                .{ .stmts = f.body },
                .{ .exprs = .{ .items = f.decorators } },
                .{ .opt_expr = f.returns },
                value(.none),
                .{ .type_params = f.type_params },
            }),
            .class => |c| try enc.emit(.ClassDef, loc, &.{
                .{ .str = c.name },
                .{ .exprs = .{ .items = c.bases } },
                .{ .keywords = c.keywords },
                .{ .stmts = c.body },
                .{ .exprs = .{ .items = c.decorators } },
                .{ .type_params = c.type_params },
            }),
            .@"return" => |v| try enc.emit(.Return, loc, &.{.{ .opt_expr = v }}),
            .delete => |x| try enc.emit(.Delete, loc, &.{.{ .exprs = .{
                .items = x,
                .ctx = .del,
            } }}),
            .assign => |a| try enc.emit(.Assign, loc, &.{
                .{ .exprs = .{ .items = a.targets, .ctx = .store } },
                .{ .expr = .{ .e = a.value } },
                value(.none),
            }),
            .type_alias => |a| try enc.emit(.TypeAlias, loc, &.{
                .{ .expr = .{ .e = a.name, .ctx = .store } },
                .{ .type_params = a.params },
                .{ .expr = .{ .e = a.value } },
            }),
            .aug_assign => |a| try enc.emit(.AugAssign, loc, &.{
                .{ .expr = .{ .e = a.target, .ctx = .store } },
                single(binCls(a.op)),
                .{ .expr = .{ .e = a.value } },
            }),
            .ann_assign => |a| try enc.emit(.AnnAssign, loc, &.{
                .{ .expr = .{ .e = a.target, .ctx = .store } },
                .{ .expr = .{ .e = a.annotation } },
                .{ .opt_expr = a.value },
                int(@intFromBool(a.simple)),
            }),
            .@"for" => |f| try enc.emit(if (f.is_async) .AsyncFor else .For, loc, &.{
                .{ .expr = .{ .e = f.target, .ctx = .store } },
                .{ .expr = .{ .e = f.iter } },
                .{ .stmts = f.body },
                .{ .stmts = f.else_body },
                value(.none),
            }),
            else => try enc.stmtMore(s, loc),
        }
    }

    fn stmtMore(enc: *Encoder, s: *const Stmt, loc: Loc) Error!void {
        switch (s.kind) {
            .@"while" => |w| try enc.emit(.While, loc, &.{
                .{ .expr = .{ .e = w.cond } },
                .{ .stmts = w.body },
                .{ .stmts = w.else_body },
            }),
            .@"if" => |i| try enc.emit(.If, loc, &.{
                .{ .expr = .{ .e = i.cond } },
                .{ .stmts = i.body },
                .{ .stmts = i.else_body },
            }),
            .with => |w| try enc.emit(if (w.is_async) .AsyncWith else .With, loc, &.{
                .{ .withitems = w.items },
                .{ .stmts = w.body },
                value(.none),
            }),
            .match => |m| try enc.emit(.Match, loc, &.{
                .{ .expr = .{ .e = m.subject } },
                .{ .cases = m.cases },
            }),
            .raise => |r| try enc.emit(.Raise, loc, &.{
                .{ .opt_expr = r.exc },
                .{ .opt_expr = r.cause },
            }),
            .@"try" => |t| try enc.emit(if (t.star) .TryStar else .Try, loc, &.{
                .{ .stmts = t.body },
                .{ .handlers = t.handlers },
                .{ .stmts = t.else_body },
                .{ .stmts = t.final },
            }),
            .assert => |a| try enc.emit(.Assert, loc, &.{
                .{ .expr = .{ .e = a.cond } },
                .{ .opt_expr = a.msg },
            }),
            .import => |x| try enc.emit(.Import, loc, &.{
                .{ .aliases = x },
                int(@intFromBool(s.lazy)),
            }),
            .import_from => |f| try enc.emit(.ImportFrom, loc, &.{
                .{ .opt_str = f.module },
                .{ .aliases = f.names },
                int(f.level),
                int(@intFromBool(s.lazy)),
            }),
            .global => |x| try enc.emit(.Global, loc, &.{.{ .strs = x }}),
            .nonlocal => |x| try enc.emit(.Nonlocal, loc, &.{.{ .strs = x }}),
            .expr => |e| try enc.emit(.Expr, loc, &.{.{ .expr = .{ .e = e } }}),
            .pass => try enc.emit(.Pass, loc, &.{}),
            .@"break" => try enc.emit(.Break, loc, &.{}),
            .@"continue" => try enc.emit(.Continue, loc, &.{}),
            else => unreachable,
        }
    }
};
