//! The compiled form of an awk program: a flat list of stack instructions with their
//! constants, the entry points of each BEGIN, END and pattern-action rule, and the user
//! functions. The compiler in `compile.zig` writes it and the machine in `vm.zig` runs it.
//!
//! Operands are values or references. A name compiles to a reference, and an operator
//! that needs a value reads through it, so assignment, `++`, `getline var` and array
//! arguments share one form.
const std = @import("std");
const assert = std.debug.assert;
const Bytes = []const u8;

pub const Op = enum(u8) {
    push_num,
    push_str,
    push_re,
    push_null,
    ref_global,
    ref_local,
    elem_global,
    elem_local,
    ref_field,
    /// Pushes a reference to field `a`, a whole number the program names.
    field_num,
    join,
    pop,
    assign,
    assign_op,
    pre_incr,
    pre_decr,
    post_incr,
    post_decr,
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    neg,
    plus,
    not,
    concat,
    lt,
    le,
    gt,
    ge,
    eq,
    ne,
    match,
    nomatch,
    in_array,
    and_jump,
    or_jump,
    to_bool,
    jump,
    jump_false,
    jump_true,
    call,
    builtin,
    ret,
    ret_none,
    print,
    printf,
    getline_main,
    getline_file,
    getline_cmd,
    next,
    nextfile,
    exit,
    exit_none,
    delete_elem,
    delete_all,
    forin_start,
    forin_next,
    forin_end,
    done,
};

/// One instruction. `a` and `b` hold an index, a count, a jump target or an operator.
pub const Inst = struct { op: Op, a: u32 = 0, b: u32 = 0 };

/// Where `print` and `printf` send their output.
pub const Redirect = enum(u32) { none, file, append, pipe };

pub const RuleKind = enum(u8) { always, expr, range };

/// A pattern-action rule: the code of its patterns, which leave a value, and of its
/// action, which ends in `done`.
pub const Rule = struct { kind: RuleKind, pat1: u32 = 0, pat2: u32 = 0, action: u32 };

pub const Func = struct { name: Bytes, params: u32 = 0, entry: u32 = 0, defined: bool = false };

pub const Program = struct {
    code: []const Inst,
    nums: []const f64,
    strs: []const Bytes,
    regexes: []const Bytes,
    globals: []const Bytes,
    begins: []const u32,
    ends: []const u32,
    rules: []const Rule,
    funcs: []const Func,
    /// Whether any rule reads input: a pattern rule or an END rule.
    reads: bool,
};

/// The special variables, at fixed global slots.
pub const specials = [_]Bytes{
    "NF",      "NR",         "FNR",    "FS",      "OFS",      "ORS",     "RS",   "SUBSEP",
    "CONVFMT", "OFMT",       "RSTART", "RLENGTH", "FILENAME", "ENVIRON", "ARGC", "ARGV",
    "RT",      "IGNORECASE",
};

pub const slot = struct {
    pub const nf: u32 = 0;
    pub const nr: u32 = 1;
    pub const fnr: u32 = 2;
    pub const fs: u32 = 3;
    pub const ofs: u32 = 4;
    pub const ors: u32 = 5;
    pub const rs: u32 = 6;
    pub const subsep: u32 = 7;
    pub const convfmt: u32 = 8;
    pub const ofmt: u32 = 9;
    pub const rstart: u32 = 10;
    pub const rlength: u32 = 11;
    pub const filename: u32 = 12;
    pub const environ: u32 = 13;
    pub const argc: u32 = 14;
    pub const argv: u32 = 15;
    pub const rt: u32 = 16;
    pub const ignorecase: u32 = 17;
};

comptime {
    assert(std.mem.eql(u8, specials[slot.argv], "ARGV"));
    assert(std.mem.eql(u8, specials[slot.ignorecase], "IGNORECASE"));
}

/// The builtin functions by their index in `lex.builtins`.
pub const fun = struct {
    pub const length: u32 = 0;
    pub const substr: u32 = 1;
    pub const index: u32 = 2;
    pub const split: u32 = 3;
    pub const sub: u32 = 4;
    pub const gsub: u32 = 5;
    pub const match: u32 = 6;
    pub const sprintf: u32 = 7;
    pub const gensub: u32 = 24;
};
