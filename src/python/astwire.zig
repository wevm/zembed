//! The wire between the syntax tree in `ast.zig` and the node classes of the `ast` module.
//! A program is a flat list in postfix order: each value, then each list of `count` items,
//! then each node after its fields, with four location numbers after a located node. The
//! `_ast` module builds node objects from a program, and serializes a tree it compiles into
//! one, which `astdecode.zig` reads back.
const std = @import("std");
const assert = std.debug.assert;

/// The node classes of CPython 3.15's `ast` module. A program names a class by its index.
pub const Cls = enum(u8) {
    Module,
    Interactive,
    Expression,
    FunctionType,
    FunctionDef,
    AsyncFunctionDef,
    ClassDef,
    Return,
    Delete,
    Assign,
    TypeAlias,
    AugAssign,
    AnnAssign,
    For,
    AsyncFor,
    While,
    If,
    With,
    AsyncWith,
    Match,
    Raise,
    Try,
    TryStar,
    Assert,
    Import,
    ImportFrom,
    Global,
    Nonlocal,
    Expr,
    Pass,
    Break,
    Continue,
    BoolOp,
    NamedExpr,
    BinOp,
    UnaryOp,
    Lambda,
    IfExp,
    Dict,
    Set,
    ListComp,
    SetComp,
    DictComp,
    GeneratorExp,
    Await,
    Yield,
    YieldFrom,
    Compare,
    Call,
    FormattedValue,
    Interpolation,
    JoinedStr,
    TemplateStr,
    Constant,
    Attribute,
    Subscript,
    Starred,
    Name,
    List,
    Tuple,
    Slice,
    Load,
    Store,
    Del,
    And,
    Or,
    Add,
    Sub,
    Mult,
    MatMult,
    Div,
    Mod,
    Pow,
    LShift,
    RShift,
    BitOr,
    BitXor,
    BitAnd,
    FloorDiv,
    Invert,
    Not,
    UAdd,
    USub,
    Eq,
    NotEq,
    Lt,
    LtE,
    Gt,
    GtE,
    Is,
    IsNot,
    In,
    NotIn,
    comprehension,
    ExceptHandler,
    arguments,
    arg,
    keyword,
    alias,
    withitem,
    match_case,
    MatchValue,
    MatchSingleton,
    MatchSequence,
    MatchMapping,
    MatchClass,
    MatchStar,
    MatchAs,
    MatchOr,
    TypeIgnore,
    TypeVar,
    ParamSpec,
    TypeVarTuple,

    /// Whether the class carries `lineno`, `col_offset`, `end_lineno` and `end_col_offset`.
    pub fn located(cls: Cls) bool {
        const index = @backingInt(cls);
        if (index >= @backingInt(Cls.FunctionDef) and index <= @backingInt(Cls.Slice)) return true;
        return switch (cls) {
            .ExceptHandler, .arg, .keyword, .alias, .TypeVar, .ParamSpec, .TypeVarTuple => true,
            .MatchValue, .MatchSingleton, .MatchSequence, .MatchMapping, .MatchClass => true,
            .MatchStar, .MatchAs, .MatchOr => true,
            else => false,
        };
    }
};

/// The number of fields of each class, as its `_fields` names them.
pub fn fieldCount(cls: Cls) u32 {
    return switch (cls) {
        .Pass, .Break, .Continue => 0,
        .Load, .Store, .Del, .And, .Or, .Add, .Sub, .Mult, .MatMult, .Div, .Mod, .Pow => 0,
        .LShift, .RShift, .BitOr, .BitXor, .BitAnd, .FloorDiv, .Invert, .Not, .UAdd => 0,
        .USub, .Eq, .NotEq, .Lt, .LtE, .Gt, .GtE, .Is, .IsNot, .In, .NotIn => 0,
        .Interactive, .Expression, .Return, .Delete, .Global, .Nonlocal, .Expr, .Set => 1,
        .Await, .Yield, .YieldFrom, .JoinedStr, .TemplateStr, .MatchValue => 1,
        .MatchSingleton, .MatchSequence, .MatchStar, .MatchOr => 1,
        .Module, .FunctionType, .Match, .Raise, .Assert, .Import, .BoolOp, .NamedExpr => 2,
        .UnaryOp, .Lambda, .Dict, .ListComp, .SetComp, .GeneratorExp, .Constant => 2,
        .Starred, .Name, .List, .Tuple, .keyword, .alias, .withitem, .MatchAs => 2,
        .TypeIgnore, .ParamSpec, .TypeVarTuple => 2,
        .Assign, .TypeAlias, .AugAssign, .While, .If, .With, .AsyncWith, .BinOp, .IfExp => 3,
        .DictComp, .Compare, .Call, .FormattedValue, .Attribute, .Subscript, .Slice => 3,
        .ExceptHandler, .arg, .match_case, .MatchMapping, .TypeVar => 3,
        .AnnAssign, .Try, .TryStar, .ImportFrom, .Interpolation, .comprehension => 4,
        .MatchClass => 4,
        .For, .AsyncFor => 5,
        .ClassDef => 6,
        .FunctionDef, .AsyncFunctionDef, .arguments => 7,
    };
}

comptime {
    assert(@typeInfo(Cls).@"enum".field_names.len < 128);
    assert(Cls.located(.Slice));
    assert(!Cls.located(.Load));
}

/// Opcodes below zero. A class index is zero or more.
pub const op_int: i64 = -1;
pub const op_list: i64 = -2;
/// Decoding only: an int constant whose decimal digits follow as a str.
pub const op_digits: i64 = -3;
/// Decoding only: a complex constant whose real and imaginary parts follow as floats.
pub const op_complex: i64 = -4;
/// Decoding only: a tuple constant of `count` constants, which precede it.
pub const op_tuple: i64 = -5;
/// Decoding only: a frozenset constant of `count` constants, which precede it.
pub const op_frozenset: i64 = -6;
/// Encoding only: an identifier that is not ASCII, which `_ast` normalizes to NFKC.
pub const op_ident: i64 = -7;

pub const Loc = struct { line: u32, col: u32, end_line: u32, end_col: u32 };

pub const Value = union(enum) {
    none,
    true,
    false,
    ellipsis,
    int: i64,
    /// An int literal's text, with its base prefix and no underscores.
    digits: []const u8,
    float: f64,
    imag: f64,
    complex: struct { real: f64, imag: f64 },
    str: []const u8,
    /// An identifier that is not ASCII.
    ident: []const u8,
    bytes: []const u8,
};

pub const Item = union(enum) {
    node: struct { cls: Cls, loc: ?Loc },
    list: u32,
    value: Value,
};
