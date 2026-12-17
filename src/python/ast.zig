//! The syntax tree the parser builds and the compiler reads. Nodes live in the compiler's
//! scratch arena for one source and never reach the heap.
const std = @import("std");

pub const BinOp = enum { add, sub, mul, matmul, div, floordiv, mod, pow, lshift, rshift, bitor, bitxor, bitand };
pub const UnaryOp = enum { neg, pos, invert, not };
pub const CmpOp = enum { lt, le, gt, ge, eq, ne, is, is_not, in, not_in };

pub const Constant = union(enum) {
    none,
    true,
    false,
    ellipsis,
    /// The literal's digits, with its base prefix and underscores.
    int: []const u8,
    float: f64,
    imag: f64,
    str: []const u8,
    bytes: []const u8,
};

pub const Comprehension = struct {
    target: *Expr,
    iter: *Expr,
    ifs: []*Expr,
    is_async: bool,
};

pub const Keyword = struct {
    /// Null for `**mapping`.
    name: ?[]const u8,
    value: *Expr,
};

pub const Arg = struct { name: []const u8, annotation: ?*Expr = null, line: u32 = 0 };

pub const Arguments = struct {
    posonly: []Arg = &.{},
    args: []Arg = &.{},
    vararg: ?Arg = null,
    kwonly: []Arg = &.{},
    /// One per keyword-only parameter, null where it has no default.
    kw_defaults: []?*Expr = &.{},
    kwarg: ?Arg = null,
    /// Defaults of the last positional parameters.
    defaults: []*Expr = &.{},
};

pub const FString = union(enum) {
    literal: []const u8,
    field: struct { value: *Expr, conversion: u8, spec: ?*Expr, debug: []const u8 },
};

pub const Expr = struct {
    line: u32,
    kind: union(enum) {
        name: []const u8,
        constant: Constant,
        joined: []FString,
        binop: struct { op: BinOp, left: *Expr, right: *Expr },
        unary: struct { op: UnaryOp, operand: *Expr },
        boolop: struct { is_and: bool, values: []*Expr },
        compare: struct { left: *Expr, ops: []CmpOp, rights: []*Expr },
        call: struct { func: *Expr, args: []*Expr, keywords: []Keyword },
        attribute: struct { value: *Expr, name: []const u8 },
        subscript: struct { value: *Expr, index: *Expr },
        slice: struct { lower: ?*Expr, upper: ?*Expr, step: ?*Expr },
        starred: *Expr,
        list: []*Expr,
        tuple: []*Expr,
        set: []*Expr,
        /// A null key marks `**mapping`.
        dict: struct { keys: []?*Expr, values: []*Expr },
        list_comp: Comp,
        set_comp: Comp,
        generator: Comp,
        dict_comp: struct { key: *Expr, value: *Expr, generators: []Comprehension },
        lambda: struct { args: *Arguments, body: *Expr },
        if_exp: struct { cond: *Expr, body: *Expr, else_body: *Expr },
        named: struct { target: []const u8, value: *Expr },
        yield: ?*Expr,
        yield_from: *Expr,
        await: *Expr,
    },

    pub const Comp = struct { elt: *Expr, generators: []Comprehension };
};

pub const Alias = struct { name: []const u8, asname: ?[]const u8 };
pub const WithItem = struct { context: *Expr, vars: ?*Expr };
pub const Handler = struct { type: ?*Expr, name: ?[]const u8, body: []*Stmt, line: u32 };

pub const Pattern = struct {
    line: u32,
    kind: union(enum) {
        value: *Expr,
        singleton: Constant,
        capture: ?[]const u8,
        sequence: []*Pattern,
        /// A star capture in a sequence, null for `*_`.
        star: ?[]const u8,
        mapping: struct { keys: []*Expr, patterns: []*Pattern, rest: ?[]const u8 },
        class: struct { cls: *Expr, patterns: []*Pattern, names: [][]const u8, kw_patterns: []*Pattern },
        as: struct { pattern: ?*Pattern, name: ?[]const u8 },
        alternatives: []*Pattern,
    },
};

pub const Case = struct { pattern: *Pattern, guard: ?*Expr, body: []*Stmt };

pub const Stmt = struct {
    line: u32,
    kind: union(enum) {
        expr: *Expr,
        assign: struct { targets: []*Expr, value: *Expr },
        aug_assign: struct { target: *Expr, op: BinOp, value: *Expr },
        ann_assign: struct { target: *Expr, annotation: *Expr, value: ?*Expr, simple: bool },
        function: Function,
        class: struct {
            name: []const u8,
            bases: []*Expr,
            keywords: []Keyword,
            body: []*Stmt,
            decorators: []*Expr,
        },
        @"return": ?*Expr,
        delete: []*Expr,
        pass,
        @"break",
        @"continue",
        @"if": struct { cond: *Expr, body: []*Stmt, else_body: []*Stmt },
        @"while": struct { cond: *Expr, body: []*Stmt, else_body: []*Stmt },
        @"for": struct { target: *Expr, iter: *Expr, body: []*Stmt, else_body: []*Stmt, is_async: bool },
        with: struct { items: []WithItem, body: []*Stmt, is_async: bool },
        raise: struct { exc: ?*Expr, cause: ?*Expr },
        @"try": struct {
            body: []*Stmt,
            handlers: []Handler,
            else_body: []*Stmt,
            final: []*Stmt,
            star: bool,
        },
        assert: struct { cond: *Expr, msg: ?*Expr },
        import: []Alias,
        import_from: struct { module: ?[]const u8, names: []Alias, level: u32 },
        global: [][]const u8,
        nonlocal: [][]const u8,
        match: struct { subject: *Expr, cases: []Case },
    },

    pub const Function = struct {
        name: []const u8,
        args: *Arguments,
        body: []*Stmt,
        decorators: []*Expr,
        returns: ?*Expr,
        is_async: bool,
    };
};

pub const Module = struct { body: []*Stmt };
