//! Type parameter lists (PEP 695): `def f[T]()` and `class C[T]` become a call of a hidden
//! function, the annotation scope, which creates the parameters through `_typing`, defines
//! the function or class inside, and returns it. A class gains `Generic[...]` as its last base
//! and `__type_params__` in its namespace. A function gains `__type_params__`. Bounds,
//! constraints and defaults evaluate lazily through small functions, as CPython's do.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");

const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

/// The name of an annotation scope starts with this, which `Compiler.qualify` skips.
pub const scope_prefix = "<generic parameters of ";

/// One parameter of a list.
pub const Param = ast.TypeParam;

const Builder = struct {
    gpa: Allocator,
    line: u32,

    fn expr(b: Builder, kind: @FieldType(Expr, "kind")) Error!*Expr {
        const e = try b.gpa.create(Expr);
        e.* = .{ .line = b.line, .kind = kind };
        return e;
    }

    fn stmt(b: Builder, kind: @FieldType(Stmt, "kind")) Error!*Stmt {
        const s = try b.gpa.create(Stmt);
        s.* = .{ .line = b.line, .kind = kind };
        return s;
    }

    fn name(b: Builder, n: []const u8) Error!*Expr {
        return b.expr(.{ .name = n });
    }

    fn str(b: Builder, s: []const u8) Error!*Expr {
        return b.expr(.{ .constant = .{ .str = s } });
    }

    fn attr(b: Builder, value: *Expr, n: []const u8) Error!*Expr {
        return b.expr(.{ .attribute = .{ .value = value, .name = n } });
    }

    fn call(b: Builder, func: *Expr, args: []const *Expr) Error!*Expr {
        const owned = try b.gpa.dupe(*Expr, args);
        return b.expr(.{ .call = .{ .func = func, .args = owned, .keywords = &.{} } });
    }

    /// `.tp.<n>`, a helper of the `_typing` module.
    fn typing(b: Builder, n: []const u8) Error!*Expr {
        return b.attr(try b.name(".tp"), n);
    }

    fn assign(b: Builder, target: *Expr, value: *Expr) Error!*Stmt {
        const targets = try b.gpa.dupe(*Expr, &.{target});
        return b.stmt(.{ .assign = .{ .targets = targets, .value = value } });
    }

    /// `lambda format=1, /: body`, an evaluator that `_typing` calls on first use.
    fn evaluator(b: Builder, body: ?*Expr) Error!*Expr {
        const e = body orelse return b.typing("_unset");
        const args = try b.formatOnly();
        return b.expr(.{ .lambda = .{ .args = args, .body = try b.guard(e), .evaluator = true } });
    }

    /// The parameters `(format=1, /)` of an evaluator, as CPython compiles them.
    fn formatOnly(b: Builder) Error!*ast.Arguments {
        const args = try b.gpa.create(ast.Arguments);
        const one = try b.expr(.{ .constant = .{ .int = "1" } });
        args.* = .{
            .posonly = try b.gpa.dupe(ast.Arg, &.{.{ .name = "format", .line = b.line }}),
            .defaults = try b.gpa.dupe(*Expr, &.{one}),
        };
        assert(args.defaults.len == 1);
        return args;
    }

    /// `body if format <= 2 else .tp._not_implemented()`: formats past
    /// VALUE_WITH_FAKE_GLOBALS raise NotImplementedError, which `annotationlib` emulates.
    fn guard(b: Builder, body: *Expr) Error!*Expr {
        const two = try b.expr(.{ .constant = .{ .int = "2" } });
        const cond = try b.expr(.{ .compare = .{
            .left = try b.name("format"),
            .ops = try b.gpa.dupe(ast.CmpOp, &.{.le}),
            .rights = try b.gpa.dupe(*Expr, &.{two}),
        } });
        const refuse = try b.call(try b.typing("_not_implemented"), &.{});
        assert(cond.kind == .compare);
        return b.expr(.{ .if_exp = .{ .cond = cond, .body = body, .else_body = refuse } });
    }
};

/// The statements that create one parameter in the annotation scope.
fn makeParam(b: Builder, out: *std.ArrayList(*Stmt), param: Param) Error!void {
    const n = try b.str(param.name);
    const value = switch (param.kind) {
        .typevar => blk: {
            const constraints = if (param.bound) |e| e.kind == .tuple else false;
            const bound = try b.evaluator(if (constraints) null else param.bound);
            const cons = try b.evaluator(if (constraints) param.bound else null);
            break :blk try b.call(try b.typing("_make_typevar"), &.{ n, bound, cons });
        },
        .typevartuple => try b.call(try b.typing("_make_typevartuple"), &.{n}),
        .paramspec => try b.call(try b.typing("_make_paramspec"), &.{n}),
    };
    try out.append(b.gpa, try b.assign(try b.name(param.name), value));
    if (param.default) |d| {
        const set = try b.typing("_set_typeparam_default");
        const ev = try b.evaluator(d);
        const apply = try b.call(set, &.{ try b.name(param.name), ev });
        try out.append(b.gpa, try b.stmt(.{ .expr = apply }));
    }
    assert(out.items.len > 0);
}

/// `Generic[T, *Ts, P]` over the parameters, the base a generic class gains.
fn genericBase(b: Builder, params: []const Param) Error!*Expr {
    var items: std.ArrayList(*Expr) = .empty;
    for (params) |param| {
        const n = try b.name(param.name);
        const item = if (param.kind == .typevartuple) try b.expr(.{ .starred = n }) else n;
        try items.append(b.gpa, item);
    }
    const index = try b.expr(.{ .tuple = items.items });
    return b.expr(.{ .subscript = .{ .value = try b.typing("Generic"), .index = index } });
}

/// Wraps the function or class `inner`, parsed without decorators, in its annotation scope,
/// and returns the statement that binds its name to the decorated result.
pub fn wrap(gpa: Allocator, params: []const Param, inner: *Stmt, decorators: []*Expr) Error!*Stmt {
    assert(params.len > 0);
    const b: Builder = .{ .gpa = gpa, .line = inner.line };
    const inner_name = switch (inner.kind) {
        .function => |f| f.name,
        .class => |c| c.name,
        else => unreachable,
    };
    var body: std.ArrayList(*Stmt) = .empty;
    const import = try b.call(try b.name("__import__"), &.{try b.str("_typing")});
    try body.append(gpa, try b.assign(try b.name(".tp"), import));
    var names: std.ArrayList(*Expr) = .empty;
    for (params) |param| {
        try makeParam(b, &body, param);
        try names.append(gpa, try b.name(param.name));
    }
    const tuple = try b.expr(.{ .tuple = names.items });
    try body.append(gpa, try b.assign(try b.name(".type_params"), tuple));
    try body.append(gpa, inner);
    switch (inner.kind) {
        .class => |*c| {
            const bases = try gpa.alloc(*Expr, c.bases.len + 1);
            @memcpy(bases[0..c.bases.len], c.bases);
            bases[c.bases.len] = try genericBase(b, params);
            c.bases = bases;
            const own = try b.assign(try b.name("__type_params__"), try b.name(".type_params"));
            const cbody = try gpa.alloc(*Stmt, c.body.len + 1);
            cbody[0] = own;
            @memcpy(cbody[1..], c.body);
            c.body = cbody;
        },
        else => {
            const target = try b.attr(try b.name(inner_name), "__type_params__");
            try body.append(gpa, try b.assign(target, try b.name(".type_params")));
        },
    }
    try body.append(gpa, try b.stmt(.{ .@"return" = try b.name(inner_name) }));
    return bind(b, inner_name, body.items, decorators);
}

/// Lowers `type name[params] = value` to a call of its annotation scope, which defines the
/// function that computes the value and returns `_typing._make_typealias` over it. The value
/// evaluates on first access, as CPython's does.
pub fn alias(gpa: Allocator, name: []const u8, params: []const Param, value: *Expr, line: u32) Error!*Stmt {
    assert(name.len > 0);
    assert(line >= 1);
    const b: Builder = .{ .gpa = gpa, .line = line };
    var body: std.ArrayList(*Stmt) = .empty;
    const import = try b.call(try b.name("__import__"), &.{try b.str("_typing")});
    try body.append(gpa, try b.assign(try b.name(".tp"), import));
    var names: std.ArrayList(*Expr) = .empty;
    for (params) |param| {
        try makeParam(b, &body, param);
        try names.append(gpa, try b.name(param.name));
    }
    const ret = try b.stmt(.{ .@"return" = try b.guard(value) });
    try body.append(gpa, try b.stmt(.{ .function = .{
        .name = name,
        .args = try b.formatOnly(),
        .body = try gpa.dupe(*Stmt, &.{ret}),
        .decorators = &.{},
        .returns = null,
        .is_async = false,
        .evaluator = true,
    } }));
    const tuple = if (params.len > 0) try b.expr(.{ .tuple = names.items }) else try b.expr(.{ .constant = .none });
    const make = try b.call(try b.typing("_make_typealias"), &.{ try b.str(name), tuple, try b.name(name) });
    try body.append(gpa, try b.stmt(.{ .@"return" = make }));
    return bind(b, name, body.items, &.{});
}

/// `def <scope>(): ...`, then `name = decorators(<scope>())`, then `del <scope>`, in an
/// `if True:` block that holds the three statements.
fn bind(b: Builder, inner_name: []const u8, body: []*Stmt, decorators: []*Expr) Error!*Stmt {
    const scope_name = try std.mem.concat(b.gpa, u8, &.{ scope_prefix, inner_name, ">" });
    const args = try b.gpa.create(ast.Arguments);
    args.* = .{};
    const def = try b.stmt(.{ .function = .{
        .name = scope_name,
        .args = args,
        .body = body,
        .decorators = &.{},
        .returns = null,
        .is_async = false,
    } });
    var value = try b.call(try b.name(scope_name), &.{});
    var i = decorators.len;
    while (i > 0) : (i -= 1) value = try b.call(decorators[i - 1], &.{value});
    const store = try b.assign(try b.name(inner_name), value);
    const del = try b.stmt(.{ .delete = try b.gpa.dupe(*Expr, &.{try b.name(scope_name)}) });
    const block = try b.gpa.dupe(*Stmt, &.{ def, store, del });
    const cond = try b.expr(.{ .constant = .true });
    return b.stmt(.{ .@"if" = .{ .cond = cond, .body = block, .else_body = &.{} } });
}
