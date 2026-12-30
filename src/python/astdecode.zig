//! Reads the wire program (`astwire.zig`) that `_ast` serializes from a tree of node objects
//! back into the syntax tree in `ast.zig`, which the compiler then compiles. `_ast` validates
//! the tree first, so a program that breaks a rule here is malformed, not a user error. A guest
//! can replace that check, so this one also refuses a tree whose lists the compiler cannot walk.
//! The reader lowers what the parser lowers for the compiler: type parameter lists and starred
//! annotations.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const wire = @import("astwire.zig");
const typeparams = @import("typeparams.zig");
const parser = @import("parser.zig");
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const astencode = @import("astencode.zig");

const Allocator = std.mem.Allocator;
const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Cls = wire.Cls;
const Loc = wire.Loc;

pub const Error = error{ OutOfMemory, Malformed };

const Slot = union(enum) {
    none,
    true,
    false,
    ellipsis,
    int: i64,
    digits: []const u8,
    float: f64,
    complex: [2]f64,
    str: []const u8,
    bytes: []const u8,
    list: []Slot,
    single: Cls,
    expr: *Expr,
    stmt: *Stmt,
    pattern: *ast.Pattern,
    arg: *ast.Arg,
    arguments: *ast.Arguments,
    keyword: *ast.Keyword,
    alias: *ast.Alias,
    comprehension: *ast.Comprehension,
    handler: *ast.Handler,
    withitem: *ast.WithItem,
    case: *ast.Case,
    type_param: *ast.TypeParam,
    root: astencode.Root,
};

/// Reads `prog` into a tree in `gpa` memory the caller owns.
pub fn decode(vm: *const Vm, gpa: Allocator, prog: []const Value) Error!astencode.Root {
    var d: Decoder = .{ .vm = vm, .gpa = gpa, .prog = prog };
    // Each pass consumes at least one entry, so the loop ends within `prog.len` passes.
    while (d.i < prog.len) try d.step();
    if (d.stack.items.len != 1) return error.Malformed;
    return switch (d.stack.items[0]) {
        .root => |r| r,
        else => error.Malformed,
    };
}

const Decoder = struct {
    vm: *const Vm,
    gpa: Allocator,
    prog: []const Value,
    i: usize = 0,
    stack: std.ArrayList(Slot) = .empty,

    fn next(d: *Decoder) Error!Value {
        if (d.i >= d.prog.len) return error.Malformed;
        d.i += 1;
        return d.prog[d.i - 1];
    }

    fn nextInt(d: *Decoder) Error!i64 {
        const v = try d.next();
        if (!v.isSmall()) return error.Malformed;
        return v.asSmall();
    }

    fn nextU32(d: *Decoder) Error!u32 {
        return std.math.cast(u32, try d.nextInt()) orelse error.Malformed;
    }

    /// A location number. The validator lets a negative one through, which no line has, so
    /// the compiler reads it as zero. A guest sets each one, so none bounds another.
    fn nextLoc(d: *Decoder) Error!u32 {
        const n = try d.nextInt();
        if (n < 0) return 0;
        return std.math.cast(u32, n) orelse error.Malformed;
    }

    fn push(d: *Decoder, s: Slot) Error!void {
        try d.stack.append(d.gpa, s);
    }

    /// Pops the top `n` slots into `out`, in the order the program pushed them.
    fn popInto(d: *Decoder, out: []Slot) Error!void {
        const len = d.stack.items.len;
        if (len < out.len) return error.Malformed;
        @memcpy(out, d.stack.items[len - out.len ..]);
        d.stack.items.len = len - out.len;
    }

    fn step(d: *Decoder) Error!void {
        const v = try d.next();
        if (v.isSmall()) {
            const op = v.asSmall();
            if (op >= 0) return d.node(std.enums.fromInt(Cls, op) orelse return error.Malformed);
            return d.special(op);
        }
        if (v.isFloat()) return d.push(.{ .float = v.asFloat() });
        switch (v) {
            .none => return d.push(.none),
            .true => return d.push(.true),
            .false => return d.push(.false),
            .ellipsis => return d.push(.ellipsis),
            else => {},
        }
        if (text.isStr(d.vm, v)) return d.push(.{ .str = try d.gpa.dupe(u8, text.slice(d.vm, v)) });
        if (v.isRef() and d.vm.heap.kind(v.asRef()) == .bytes) {
            return d.push(.{ .bytes = try d.gpa.dupe(u8, seq.bytesOf(d.vm, v)) });
        }
        return error.Malformed;
    }

    fn special(d: *Decoder, op: i64) Error!void {
        switch (op) {
            wire.op_int => try d.push(.{ .int = try d.nextInt() }),
            wire.op_digits => {
                const v = try d.next();
                if (!text.isStr(d.vm, v)) return error.Malformed;
                try d.push(.{ .digits = try d.gpa.dupe(u8, text.slice(d.vm, v)) });
            },
            wire.op_complex => {
                const re = try d.next();
                const im = try d.next();
                if (!re.isFloat() or !im.isFloat()) return error.Malformed;
                try d.push(.{ .complex = .{ re.asFloat(), im.asFloat() } });
            },
            wire.op_list, wire.op_tuple, wire.op_frozenset => {
                const items = try d.gpa.alloc(Slot, try d.nextU32());
                try d.popInto(items);
                if (op == wire.op_list) return d.push(.{ .list = items });
                try d.push(try constants(d, items, op == wire.op_frozenset));
            },
            else => return error.Malformed,
        }
    }

    fn node(d: *Decoder, cls: Cls) Error!void {
        const fields = wire.fieldCount(cls);
        var buf: [7]Slot = undefined;
        const f = buf[0..fields];
        try d.popInto(f);
        var loc: Loc = .{ .line = 0, .col = 0, .end_line = 0, .end_col = 0 };
        if (cls.located()) {
            loc = .{
                .line = try d.nextLoc(),
                .col = try d.nextLoc(),
                .end_line = try d.nextLoc(),
                .end_col = try d.nextLoc(),
            };
        }
        try d.push(try d.build(cls, f, loc));
    }

    fn create(d: *Decoder, comptime T: type, v: T) Error!*T {
        const ptr = try d.gpa.create(T);
        ptr.* = v;
        return ptr;
    }

    fn newExpr(d: *Decoder, loc: Loc, kind: @FieldType(Expr, "kind")) Error!Slot {
        return .{ .expr = try d.create(Expr, .{
            .line = loc.line,
            .span = span(loc),
            .kind = kind,
        }) };
    }

    fn newStmt(d: *Decoder, loc: Loc, kind: @FieldType(Stmt, "kind")) Error!Slot {
        return .{ .stmt = try d.create(Stmt, .{
            .line = loc.line,
            .span = span(loc),
            .kind = kind,
        }) };
    }

    fn newPattern(d: *Decoder, loc: Loc, kind: @FieldType(ast.Pattern, "kind")) Error!Slot {
        return .{ .pattern = try d.create(ast.Pattern, .{
            .line = loc.line,
            .span = span(loc),
            .kind = kind,
        }) };
    }

    /// Converts each item of the list slot `s` with `get`.
    fn listOf(
        d: *Decoder,
        comptime T: type,
        s: Slot,
        comptime get: fn (*Decoder, Slot) Error!T,
    ) Error![]T {
        const items = switch (s) {
            .list => |l| l,
            else => return error.Malformed,
        };
        const out = try d.gpa.alloc(T, items.len);
        for (items, out) |item, *o| o.* = try get(d, item);
        assert(out.len == items.len);
        return out;
    }

    fn exprs(d: *Decoder, s: Slot) Error![]*Expr {
        return d.listOf(*Expr, s, getExpr);
    }

    fn someExprs(d: *Decoder, s: Slot, least: u32) Error![]*Expr {
        const list = try d.exprs(s);
        return if (list.len < least) error.Malformed else list;
    }

    fn someStmts(d: *Decoder, s: Slot) Error![]*Stmt {
        const list = try d.stmts(s);
        return if (list.len == 0) error.Malformed else list;
    }

    /// Converts a list that holds at least one item, as `listOf` does.
    fn someOf(
        d: *Decoder,
        comptime T: type,
        s: Slot,
        comptime get: fn (*Decoder, Slot) Error!T,
    ) Error![]T {
        const list = try d.listOf(T, s, get);
        return if (list.len == 0) error.Malformed else list;
    }

    fn stmts(d: *Decoder, s: Slot) Error![]*Stmt {
        return d.listOf(*Stmt, s, getStmt);
    }

    fn build(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
        assert(f.len == wire.fieldCount(cls));
        switch (cls) {
            .Module => return .{ .root = .{ .module = try d.stmts(f[0]) } },
            .Interactive => return .{ .root = .{ .interactive = try d.stmts(f[0]) } },
            .Expression => return .{ .root = .{ .expression = try getExpr(d, f[0]) } },
            .FunctionType => return error.Malformed,
            .Load, .Store, .Del, .And, .Or, .Add, .Sub, .Mult, .MatMult, .Div, .Mod, .Pow => {},
            .LShift, .RShift, .BitOr, .BitXor, .BitAnd, .FloorDiv, .Invert, .Not, .UAdd => {},
            .USub, .Eq, .NotEq, .Lt, .LtE, .Gt, .GtE, .Is, .IsNot, .In, .NotIn => {},
            .TypeIgnore => return error.Malformed,
            else => {
                const index = @backingInt(cls);
                if (index >= @backingInt(Cls.FunctionDef) and index <= @backingInt(Cls.Continue)) {
                    return buildStmt(d, cls, f, loc);
                }
                if (index >= @backingInt(Cls.BoolOp) and index <= @backingInt(Cls.Slice)) {
                    return buildExpr(d, cls, f, loc);
                }
                return buildOther(d, cls, f, loc);
            },
        }
        assert(f.len == 0);
        return .{ .single = cls };
    }
};

fn span(loc: Loc) ast.Span {
    return .{ .col = loc.col, .end_line = loc.end_line, .end_col = loc.end_col };
}

fn getExpr(d: *Decoder, s: Slot) Error!*Expr {
    _ = d;
    return switch (s) {
        .expr => |e| e,
        else => error.Malformed,
    };
}

fn getOptExpr(d: *Decoder, s: Slot) Error!?*Expr {
    if (s == .none) return null;
    return try getExpr(d, s);
}

fn getStmt(d: *Decoder, s: Slot) Error!*Stmt {
    _ = d;
    return switch (s) {
        .stmt => |x| x,
        else => error.Malformed,
    };
}

fn getStr(d: *Decoder, s: Slot) Error![]const u8 {
    _ = d;
    return switch (s) {
        .str => |x| x,
        else => error.Malformed,
    };
}

fn getOptStr(d: *Decoder, s: Slot) Error!?[]const u8 {
    if (s == .none) return null;
    return try getStr(d, s);
}

fn getInt(d: *Decoder, s: Slot) Error!i64 {
    _ = d;
    return switch (s) {
        .int => |x| x,
        else => error.Malformed,
    };
}

fn getSingle(d: *Decoder, s: Slot) Error!Cls {
    _ = d;
    return switch (s) {
        .single => |x| x,
        else => error.Malformed,
    };
}

fn binOp(cls: Cls) Error!ast.BinOp {
    return switch (cls) {
        .Add => .add,
        .Sub => .sub,
        .Mult => .mul,
        .MatMult => .matmul,
        .Div => .div,
        .FloorDiv => .floordiv,
        .Mod => .mod,
        .Pow => .pow,
        .LShift => .lshift,
        .RShift => .rshift,
        .BitOr => .bitor,
        .BitXor => .bitxor,
        .BitAnd => .bitand,
        else => error.Malformed,
    };
}

fn cmpOp(d: *Decoder, s: Slot) Error!ast.CmpOp {
    return switch (try getSingle(d, s)) {
        .Lt => .lt,
        .LtE => .le,
        .Gt => .gt,
        .GtE => .ge,
        .Eq => .eq,
        .NotEq => .ne,
        .Is => .is,
        .IsNot => .is_not,
        .In => .in,
        .NotIn => .not_in,
        else => error.Malformed,
    };
}

fn getBool(d: *Decoder, s: Slot) Error!bool {
    return switch (try getInt(d, s)) {
        0 => false,
        1 => true,
        else => error.Malformed,
    };
}

/// A function or class with type parameters becomes its annotation scope, as the parser
/// lowers it. A decorated definition's code starts at its first decorator.
fn definition(d: *Decoder, s: *Stmt, decorators: []*Expr, params: []ast.TypeParam) Error!Slot {
    if (decorators.len > 0) s.line = decorators[0].line;
    if (params.len == 0) return .{ .stmt = s };
    switch (s.kind) {
        .function => |*f| f.decorators = &.{},
        .class => |*c| c.decorators = &.{},
        else => unreachable,
    }
    return .{ .stmt = try typeparams.wrap(d.gpa, params, s, decorators) };
}

fn buildStmt(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .FunctionDef, .AsyncFunctionDef => {
            const decorators = try d.exprs(f[3]);
            const params = try d.listOf(ast.TypeParam, f[6], getTypeParam);
            const s = (try d.newStmt(loc, .{ .function = .{
                .name = try getStr(d, f[0]),
                .args = switch (f[1]) {
                    .arguments => |a| a,
                    else => return error.Malformed,
                },
                .body = try d.someStmts(f[2]),
                .decorators = decorators,
                .returns = try getOptExpr(d, f[4]),
                .is_async = cls == .AsyncFunctionDef,
            } })).stmt;
            return definition(d, s, decorators, params);
        },
        .ClassDef => {
            const decorators = try d.exprs(f[4]);
            const params = try d.listOf(ast.TypeParam, f[5], getTypeParam);
            const s = (try d.newStmt(loc, .{ .class = .{
                .name = try getStr(d, f[0]),
                .bases = try d.exprs(f[1]),
                .keywords = try d.listOf(ast.Keyword, f[2], getKeyword),
                .body = try d.someStmts(f[3]),
                .decorators = decorators,
            } })).stmt;
            return definition(d, s, decorators, params);
        },
        .Return => return d.newStmt(loc, .{ .@"return" = try getOptExpr(d, f[0]) }),
        .Delete => return d.newStmt(loc, .{ .delete = try d.someExprs(f[0], 1) }),
        .Assign => return d.newStmt(loc, .{ .assign = .{
            .targets = try d.someExprs(f[0], 1),
            .value = try getExpr(d, f[1]),
        } }),
        .TypeAlias => {
            // The statement lowers to its annotation scope, as the parser lowers it.
            const name = try getExpr(d, f[0]);
            if (name.kind != .name) return error.Malformed;
            const params = try d.listOf(ast.TypeParam, f[1], getTypeParam);
            const line = @max(loc.line, 1);
            return .{ .stmt = try typeparams.alias(d.gpa, name.kind.name, params, try getExpr(d, f[2]), line) };
        },
        .AugAssign => return d.newStmt(loc, .{ .aug_assign = .{
            .target = try getExpr(d, f[0]),
            .op = try binOp(try getSingle(d, f[1])),
            .value = try getExpr(d, f[2]),
        } }),
        .AnnAssign => return d.newStmt(loc, .{ .ann_assign = .{
            .target = try getExpr(d, f[0]),
            .annotation = try getExpr(d, f[1]),
            .value = try getOptExpr(d, f[2]),
            .simple = (try getInt(d, f[3])) != 0,
        } }),
        .For, .AsyncFor => return d.newStmt(loc, .{ .@"for" = .{
            .target = try getExpr(d, f[0]),
            .iter = try getExpr(d, f[1]),
            .body = try d.someStmts(f[2]),
            .else_body = try d.stmts(f[3]),
            .is_async = cls == .AsyncFor,
        } }),
        else => return buildStmtMore(d, cls, f, loc),
    }
}

fn buildStmtMore(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .While, .If => {
            const cond = try getExpr(d, f[0]);
            const body = try d.someStmts(f[1]);
            const else_body = try d.stmts(f[2]);
            if (cls == .If) return d.newStmt(loc, .{ .@"if" = .{
                .cond = cond,
                .body = body,
                .else_body = else_body,
            } });
            return d.newStmt(loc, .{ .@"while" = .{
                .cond = cond,
                .body = body,
                .else_body = else_body,
            } });
        },
        .With, .AsyncWith => return d.newStmt(loc, .{ .with = .{
            .items = try d.someOf(ast.WithItem, f[0], getWithItem),
            .body = try d.someStmts(f[1]),
            .is_async = cls == .AsyncWith,
        } }),
        .Match => return d.newStmt(loc, .{ .match = .{
            .subject = try getExpr(d, f[0]),
            .cases = try d.someOf(ast.Case, f[1], getCase),
        } }),
        .Raise => return d.newStmt(loc, .{ .raise = .{
            .exc = try getOptExpr(d, f[0]),
            .cause = try getOptExpr(d, f[1]),
        } }),
        .Try, .TryStar => {
            const handlers = try d.listOf(ast.Handler, f[1], getHandler);
            const else_body = try d.stmts(f[2]);
            const final = try d.stmts(f[3]);
            if (handlers.len == 0 and (else_body.len > 0 or final.len == 0)) return error.Malformed;
            return d.newStmt(loc, .{ .@"try" = .{
                .body = try d.someStmts(f[0]),
                .handlers = handlers,
                .else_body = else_body,
                .final = final,
                .star = cls == .TryStar,
            } });
        },
        .Assert => return d.newStmt(loc, .{ .assert = .{
            .cond = try getExpr(d, f[0]),
            .msg = try getOptExpr(d, f[1]),
        } }),
        .Import => return d.newStmt(loc, .{ .import = try d.someOf(ast.Alias, f[0], getAlias) }),
        .ImportFrom => return d.newStmt(loc, .{ .import_from = .{
            .module = try getOptStr(d, f[0]),
            .names = try d.someOf(ast.Alias, f[1], getAlias),
            .level = std.math.cast(u32, try getInt(d, f[2])) orelse return error.Malformed,
        } }),
        .Global => return d.newStmt(loc, .{ .global = try d.someOf([]const u8, f[0], getStr) }),
        .Nonlocal => return d.newStmt(loc, .{ .nonlocal = try d.someOf([]const u8, f[0], getStr) }),
        .Expr => return d.newStmt(loc, .{ .expr = try getExpr(d, f[0]) }),
        .Pass => return d.newStmt(loc, .pass),
        .Break => return d.newStmt(loc, .@"break"),
        .Continue => return d.newStmt(loc, .@"continue"),
        else => return error.Malformed,
    }
}

fn constant(d: *Decoder, s: Slot, loc: Loc) Error!Slot {
    const k: ast.Constant = switch (s) {
        .none => .none,
        .true => .true,
        .false => .false,
        .ellipsis => .ellipsis,
        .digits => |x| .{ .int = x },
        .float => |x| .{ .float = x },
        .str => |x| .{ .str = x },
        .bytes => |x| .{ .bytes = x },
        .complex => |c| {
            if (c[0] == 0 and !std.math.signbit(c[0])) {
                return d.newExpr(loc, .{ .constant = .{ .imag = c[1] } });
            }
            // A complex with a real part has no literal, so it compiles as the sum of two.
            const re = try getExpr(d, try d.newExpr(loc, .{ .constant = .{ .float = c[0] } }));
            const im = try getExpr(d, try d.newExpr(loc, .{ .constant = .{ .imag = c[1] } }));
            return d.newExpr(loc, .{ .binop = .{ .op = .add, .left = re, .right = im } });
        },
        .expr => |e| {
            // A tuple or frozenset constant, whose items took no position of their own.
            e.line = loc.line;
            e.span = span(loc);
            return s;
        },
        else => return error.Malformed,
    };
    return d.newExpr(loc, .{ .constant = k });
}

/// A tuple or frozenset constant as the expression that builds it.
fn constants(d: *Decoder, items: []Slot, frozen: bool) Error!Slot {
    const none: Loc = .{ .line = 0, .col = 0, .end_line = 0, .end_col = 0 };
    const elts = try d.gpa.alloc(*Expr, items.len);
    for (items, elts) |item, *e| e.* = try getExpr(d, try constant(d, item, none));
    const tuple = try d.newExpr(none, .{ .tuple = elts });
    if (!frozen) return tuple;
    const func = try getExpr(d, try d.newExpr(none, .{ .name = "frozenset" }));
    const args = try d.gpa.dupe(*Expr, &.{try getExpr(d, tuple)});
    return d.newExpr(none, .{ .call = .{ .func = func, .args = args, .keywords = &.{} } });
}

fn conversion(d: *Decoder, s: Slot) Error!u8 {
    return switch (try getInt(d, s)) {
        -1 => 0,
        's', 'r', 'a' => |c| @intCast(c),
        else => error.Malformed,
    };
}

/// The parts of a JoinedStr or a TemplateStr: str constants, and the one-field strings
/// that FormattedValue and Interpolation nodes become.
fn parts(d: *Decoder, s: Slot, template: bool) Error![]ast.FString {
    const values = try d.exprs(s);
    var out: std.ArrayList(ast.FString) = .empty;
    for (values) |v| switch (v.kind) {
        .constant => |k| switch (k) {
            .str => |t| try out.append(d.gpa, .{ .literal = .{
                .text = t,
                .line = v.line,
                .span = v.span,
            } }),
            else => return error.Malformed,
        },
        .joined => |x| if (template) return error.Malformed else try out.appendSlice(d.gpa, x),
        .template => |x| if (!template) return error.Malformed else try out.appendSlice(d.gpa, x),
        else => return error.Malformed,
    };
    return out.items;
}

fn field(d: *Decoder, value: Slot, source: []const u8, conv: Slot, spec: Slot) Error![]ast.FString {
    const one = try d.gpa.alloc(ast.FString, 1);
    one[0] = .{ .field = .{
        .value = try getExpr(d, value),
        .conversion = try conversion(d, conv),
        .spec = try getOptExpr(d, spec),
        .source = source,
    } };
    return one;
}

fn buildExpr(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .BoolOp => return d.newExpr(loc, .{ .boolop = .{
            .is_and = switch (try getSingle(d, f[0])) {
                .And => true,
                .Or => false,
                else => return error.Malformed,
            },
            .values = try d.someExprs(f[1], 2),
        } }),
        .NamedExpr => {
            const target = try getExpr(d, f[0]);
            if (target.kind != .name) return error.Malformed;
            return d.newExpr(loc, .{ .named = .{
                .target = target.kind.name,
                .value = try getExpr(d, f[1]),
            } });
        },
        .BinOp => return d.newExpr(loc, .{ .binop = .{
            .left = try getExpr(d, f[0]),
            .op = try binOp(try getSingle(d, f[1])),
            .right = try getExpr(d, f[2]),
        } }),
        .UnaryOp => return d.newExpr(loc, .{ .unary = .{
            .op = switch (try getSingle(d, f[0])) {
                .Invert => .invert,
                .Not => .not,
                .UAdd => .pos,
                .USub => .neg,
                else => return error.Malformed,
            },
            .operand = try getExpr(d, f[1]),
        } }),
        .Lambda => return d.newExpr(loc, .{ .lambda = .{
            .args = switch (f[0]) {
                .arguments => |a| a,
                else => return error.Malformed,
            },
            .body = try getExpr(d, f[1]),
        } }),
        .IfExp => return d.newExpr(loc, .{ .if_exp = .{
            .cond = try getExpr(d, f[0]),
            .body = try getExpr(d, f[1]),
            .else_body = try getExpr(d, f[2]),
        } }),
        .Dict => {
            const keys = try d.listOf(?*Expr, f[0], getOptExpr);
            const values = try d.exprs(f[1]);
            if (keys.len != values.len) return error.Malformed;
            return d.newExpr(loc, .{ .dict = .{ .keys = keys, .values = values } });
        },
        .Set => return d.newExpr(loc, .{ .set = try d.exprs(f[0]) }),
        .ListComp, .SetComp, .GeneratorExp => {
            const comp: Expr.Comp = .{
                .elt = try getExpr(d, f[0]),
                .generators = try d.someOf(ast.Comprehension, f[1], getComprehension),
            };
            return d.newExpr(loc, switch (cls) {
                .ListComp => .{ .list_comp = comp },
                .SetComp => .{ .set_comp = comp },
                else => .{ .generator = comp },
            });
        },
        else => return buildExprMore(d, cls, f, loc),
    }
}

fn buildExprMore(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .DictComp => return d.newExpr(loc, .{ .dict_comp = .{
            .key = try getExpr(d, f[0]),
            .value = try getExpr(d, f[1]),
            .generators = try d.someOf(ast.Comprehension, f[2], getComprehension),
        } }),
        .Await => return d.newExpr(loc, .{ .await = try getExpr(d, f[0]) }),
        .Yield => return d.newExpr(loc, .{ .yield = try getOptExpr(d, f[0]) }),
        .YieldFrom => return d.newExpr(loc, .{ .yield_from = try getExpr(d, f[0]) }),
        .Compare => {
            const ops = try d.someOf(ast.CmpOp, f[1], cmpOp);
            const rights = try d.exprs(f[2]);
            if (ops.len != rights.len) return error.Malformed;
            return d.newExpr(loc, .{ .compare = .{
                .left = try getExpr(d, f[0]),
                .ops = ops,
                .rights = rights,
            } });
        },
        .Call => return d.newExpr(loc, .{ .call = .{
            .func = try getExpr(d, f[0]),
            .args = try d.exprs(f[1]),
            .keywords = try d.listOf(ast.Keyword, f[2], getKeyword),
        } }),
        .FormattedValue => return d.newExpr(loc, .{ .joined = try field(d, f[0], "", f[1], f[2]) }),
        .Interpolation => {
            const one = try field(d, f[0], try getStr(d, f[1]), f[2], f[3]);
            return d.newExpr(loc, .{ .template = one });
        },
        .JoinedStr => return d.newExpr(loc, .{ .joined = try parts(d, f[0], false) }),
        .TemplateStr => return d.newExpr(loc, .{ .template = try parts(d, f[0], true) }),
        .Constant => return constant(d, f[0], loc),
        .Attribute => return d.newExpr(loc, .{ .attribute = .{
            .value = try getExpr(d, f[0]),
            .name = try getStr(d, f[1]),
        } }),
        .Subscript => return d.newExpr(loc, .{ .subscript = .{
            .value = try getExpr(d, f[0]),
            .index = try getExpr(d, f[1]),
        } }),
        .Starred => return d.newExpr(loc, .{ .starred = try getExpr(d, f[0]) }),
        .Name => return d.newExpr(loc, .{ .name = try getStr(d, f[0]) }),
        .List => return d.newExpr(loc, .{ .list = try d.exprs(f[0]) }),
        .Tuple => return d.newExpr(loc, .{ .tuple = try d.exprs(f[0]) }),
        .Slice => return d.newExpr(loc, .{ .slice = .{
            .lower = try getOptExpr(d, f[0]),
            .upper = try getOptExpr(d, f[1]),
            .step = try getOptExpr(d, f[2]),
        } }),
        else => return error.Malformed,
    }
}

fn buildOther(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .comprehension => return .{ .comprehension = try d.create(ast.Comprehension, .{
            .target = try getExpr(d, f[0]),
            .iter = try getExpr(d, f[1]),
            .ifs = try d.exprs(f[2]),
            .is_async = try getBool(d, f[3]),
        }) },
        .ExceptHandler => return .{ .handler = try d.create(ast.Handler, .{
            .type = try getOptExpr(d, f[0]),
            .name = try getOptStr(d, f[1]),
            .body = try d.someStmts(f[2]),
            .line = loc.line,
            .span = span(loc),
        }) },
        .arguments => {
            const a = try d.create(ast.Arguments, .{
                .posonly = try d.listOf(ast.Arg, f[0], getArg),
                .args = try d.listOf(ast.Arg, f[1], getArg),
                .vararg = try getOptArg(d, f[2]),
                .kwonly = try d.listOf(ast.Arg, f[3], getArg),
                .kw_defaults = try d.listOf(?*Expr, f[4], getOptExpr),
                .kwarg = try getOptArg(d, f[5]),
                .defaults = try d.exprs(f[6]),
            });
            if (a.kwonly.len != a.kw_defaults.len) return error.Malformed;
            if (a.defaults.len > a.posonly.len + a.args.len) return error.Malformed;
            return .{ .arguments = a };
        },
        .arg => {
            var annotation = try getOptExpr(d, f[1]);
            if (annotation) |a| if (a.kind == .starred) {
                annotation = try parser.Parser.unstar(d.gpa, a);
            };
            return .{ .arg = try d.create(ast.Arg, .{
                .name = try getStr(d, f[0]),
                .annotation = annotation,
                .line = loc.line,
                .span = span(loc),
            }) };
        },
        .keyword => return .{ .keyword = try d.create(ast.Keyword, .{
            .name = try getOptStr(d, f[0]),
            .value = try getExpr(d, f[1]),
            .line = loc.line,
            .span = span(loc),
        }) },
        .alias => return .{ .alias = try d.create(ast.Alias, .{
            .name = try getStr(d, f[0]),
            .asname = try getOptStr(d, f[1]),
            .line = loc.line,
            .span = span(loc),
        }) },
        .withitem => return .{ .withitem = try d.create(ast.WithItem, .{
            .context = try getExpr(d, f[0]),
            .vars = try getOptExpr(d, f[1]),
        }) },
        .match_case => return .{ .case = try d.create(ast.Case, .{
            .pattern = try getPattern(d, f[0]),
            .guard = try getOptExpr(d, f[1]),
            .body = try d.someStmts(f[2]),
        }) },
        .TypeVar, .ParamSpec, .TypeVarTuple => return buildTypeParam(d, cls, f, loc),
        else => return buildPattern(d, cls, f, loc),
    }
}

fn buildTypeParam(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    var default = try getOptExpr(d, f[f.len - 1]);
    if (default) |e| if (e.kind == .starred) {
        default = try parser.Parser.unstar(d.gpa, e);
    };
    return .{ .type_param = try d.create(ast.TypeParam, .{
        .name = try getStr(d, f[0]),
        .kind = switch (cls) {
            .TypeVar => .typevar,
            .ParamSpec => .paramspec,
            else => .typevartuple,
        },
        .bound = if (cls == .TypeVar) try getOptExpr(d, f[1]) else null,
        .default = default,
        .line = loc.line,
        .span = span(loc),
    }) };
}

fn buildPattern(d: *Decoder, cls: Cls, f: []Slot, loc: Loc) Error!Slot {
    switch (cls) {
        .MatchValue => return d.newPattern(loc, .{ .value = try getExpr(d, f[0]) }),
        .MatchSingleton => return d.newPattern(loc, .{ .singleton = switch (f[0]) {
            .none => .none,
            .true => .true,
            .false => .false,
            else => return error.Malformed,
        } }),
        .MatchSequence => return d.newPattern(loc, .{ .sequence = try patterns(d, f[0]) }),
        .MatchMapping => {
            const keys = try d.exprs(f[0]);
            const values = try patterns(d, f[1]);
            if (keys.len != values.len) return error.Malformed;
            return d.newPattern(loc, .{ .mapping = .{
                .keys = keys,
                .patterns = values,
                .rest = try getOptStr(d, f[2]),
            } });
        },
        .MatchClass => {
            const names = try d.listOf([]const u8, f[2], getStr);
            const values = try patterns(d, f[3]);
            if (names.len != values.len) return error.Malformed;
            return d.newPattern(loc, .{ .class = .{
                .cls = try getExpr(d, f[0]),
                .patterns = try patterns(d, f[1]),
                .names = names,
                .kw_patterns = values,
            } });
        },
        .MatchStar => return d.newPattern(loc, .{ .star = try getOptStr(d, f[0]) }),
        .MatchAs => {
            const name = try getOptStr(d, f[1]);
            if (f[0] == .none) return d.newPattern(loc, .{ .capture = name });
            return d.newPattern(loc, .{ .as = .{
                .pattern = try getPattern(d, f[0]),
                .name = name,
            } });
        },
        .MatchOr => {
            const alternatives = try patterns(d, f[0]);
            if (alternatives.len < 2) return error.Malformed;
            return d.newPattern(loc, .{ .alternatives = alternatives });
        },
        else => return error.Malformed,
    }
}

fn patterns(d: *Decoder, s: Slot) Error![]*ast.Pattern {
    return d.listOf(*ast.Pattern, s, getPattern);
}

fn getPattern(d: *Decoder, s: Slot) Error!*ast.Pattern {
    _ = d;
    return switch (s) {
        .pattern => |x| x,
        else => error.Malformed,
    };
}

fn getArg(d: *Decoder, s: Slot) Error!ast.Arg {
    _ = d;
    return switch (s) {
        .arg => |x| x.*,
        else => error.Malformed,
    };
}

fn getOptArg(d: *Decoder, s: Slot) Error!?ast.Arg {
    if (s == .none) return null;
    return try getArg(d, s);
}

fn getKeyword(d: *Decoder, s: Slot) Error!ast.Keyword {
    _ = d;
    return switch (s) {
        .keyword => |x| x.*,
        else => error.Malformed,
    };
}

fn getAlias(d: *Decoder, s: Slot) Error!ast.Alias {
    _ = d;
    return switch (s) {
        .alias => |x| x.*,
        else => error.Malformed,
    };
}

fn getComprehension(d: *Decoder, s: Slot) Error!ast.Comprehension {
    _ = d;
    return switch (s) {
        .comprehension => |x| x.*,
        else => error.Malformed,
    };
}

fn getHandler(d: *Decoder, s: Slot) Error!ast.Handler {
    _ = d;
    return switch (s) {
        .handler => |x| x.*,
        else => error.Malformed,
    };
}

fn getWithItem(d: *Decoder, s: Slot) Error!ast.WithItem {
    _ = d;
    return switch (s) {
        .withitem => |x| x.*,
        else => error.Malformed,
    };
}

fn getCase(d: *Decoder, s: Slot) Error!ast.Case {
    _ = d;
    return switch (s) {
        .case => |x| x.*,
        else => error.Malformed,
    };
}

fn getTypeParam(d: *Decoder, s: Slot) Error!ast.TypeParam {
    _ = d;
    return switch (s) {
        .type_param => |x| x.*,
        else => error.Malformed,
    };
}
