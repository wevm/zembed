//! The syntax tree the parser builds and the compiler reads. Nodes live in the compiler's
//! scratch arena for one source and never reach the heap.
const std = @import("std");

/// The deepest expression nesting the parser, the symbol table and the compiler walk. Each
/// walks a node's children by recursion, so the bound keeps them within the host's stack.
pub const max_nest = 1000;
/// The parser's message past `max_nest`, which raises MemoryError as CPython's parser does.
pub const too_complex = "Parser stack overflowed - Python source too complex to parse";
/// The symbol table's and the compiler's message past `max_nest`, which raises RecursionError.
pub const too_deep = "maximum recursion depth exceeded during compilation";

/// The rest of a node's source position after its `line`: CPython's `col_offset`,
/// `end_lineno` and `end_col_offset`, with columns as UTF-8 byte offsets within their line.
/// Nodes the compiler builds keep zeros, which no source position has as an end line.
pub const Span = struct { col: u32 = 0, end_line: u32 = 0, end_col: u32 = 0 };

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
    line: u32 = 0,
    span: Span = .{},
};

pub const Arg = struct {
    name: []const u8,
    annotation: ?*Expr = null,
    line: u32 = 0,
    span: Span = .{},
};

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
    literal: Literal,
    field: Field,

    /// Decoded text, with the position CPython gives the constant that holds it.
    pub const Literal = struct { text: []const u8, line: u32 = 0, span: Span = .{} };

    /// `source` is the expression's text, which a t-string's interpolation keeps. The
    /// position runs from the field's `{` through its `}`. The text of a `{x=}` field is in
    /// the literal before it.
    pub const Field = struct {
        value: *Expr,
        conversion: u8,
        spec: ?*Expr,
        source: []const u8 = "",
        line: u32 = 0,
        span: Span = .{},
    };
};

pub const Expr = struct {
    line: u32,
    span: Span = .{},
    /// The source wrapped the expression in parentheses, which makes an annotated target
    /// not simple. A node that starts with it starts at the outermost `(`.
    parens: bool = false,
    paren_line: u32 = 0,
    paren_col: u32 = 0,
    /// A string constant whose first literal has a `u` prefix, CPython's `kind='u'`.
    u_kind: bool = false,
    kind: union(enum) {
        name: []const u8,
        constant: Constant,
        joined: []FString,
        /// A t-string (PEP 750), which the compiler lowers to a call of `__template__`.
        template: []FString,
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
        /// An `evaluator` is a lazy bound, constraint or default of a type parameter.
        lambda: struct { args: *Arguments, body: *Expr, evaluator: bool = false },
        if_exp: struct { cond: *Expr, body: *Expr, else_body: *Expr },
        named: struct { target: []const u8, value: *Expr },
        yield: ?*Expr,
        yield_from: *Expr,
        await: *Expr,
    },

    pub const Comp = struct { elt: *Expr, generators: []Comprehension };
};

pub const Alias = struct {
    name: []const u8,
    asname: ?[]const u8,
    line: u32 = 0,
    span: Span = .{},
};
pub const WithItem = struct { context: *Expr, vars: ?*Expr };
pub const Handler = struct {
    type: ?*Expr,
    name: ?[]const u8,
    body: []*Stmt,
    line: u32,
    span: Span = .{},
};

/// One parameter of a type parameter list (PEP 695).
pub const TypeParam = struct {
    name: []const u8,
    kind: Kind,
    /// A bound, or a tuple of constraints, for a type variable.
    bound: ?*Expr = null,
    default: ?*Expr = null,
    line: u32,
    span: Span = .{},

    pub const Kind = enum { typevar, typevartuple, paramspec };
};

pub const Pattern = struct {
    line: u32,
    span: Span = .{},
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
    span: Span = .{},
    /// A `lazy import` or `lazy from` statement (PEP 810).
    lazy: bool = false,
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
            /// Kept only by a tree for `ast`. The parser lowers a list for the compiler.
            type_params: []TypeParam = &.{},
        },
        /// `type X = value`, which binds the name to None, as the lowering does today.
        type_alias: struct { name: *Expr, params: []TypeParam, value: *Expr },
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
        /// Kept only by a tree for `ast`. The parser lowers a list for the compiler.
        type_params: []TypeParam = &.{},
        /// The lowered value function of a `type` statement, an annotation scope.
        evaluator: bool = false,
    };
};

pub const Module = struct { body: []*Stmt };
