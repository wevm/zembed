//! Compiles a syntax tree to `Unit`s: bytecode, constants and names for each module, class
//! body, function and comprehension. The machine turns units into code objects on its heap.
//! Control flow follows CPython 3.9's compiler: `try` pushes a handler block at run time, and
//! `return`, `break` and `continue` run the cleanup of each block they leave inline.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const typeparams = @import("typeparams.zig");
const patcheck = @import("patcheck.zig");
const code = @import("code.zig");
const symtable = @import("symtable.zig");
const parser_mod = @import("parser.zig");
const astencode = @import("astencode.zig");

const Allocator = std.mem.Allocator;
const Op = code.Op;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Scope = symtable.Scope;

pub const Const = union(enum) {
    none,
    true,
    false,
    ellipsis,
    /// Digits with an optional base prefix, underscores removed.
    int: []const u8,
    float: f64,
    imag: f64,
    str: []const u8,
    /// An identifier as a string, such as a keyword argument's name, which the machine
    /// normalizes to NFKC as it does names (PEP 3131).
    name: []const u8,
    bytes: []const u8,
    code: *Unit,
    tuple: []Const,
};

pub const Line = struct { pc: u32, line: u32 };

pub const Unit = struct {
    name: []const u8,
    qualname: []const u8,
    flags: u32 = 0,
    argcount: u32 = 0,
    posonly: u32 = 0,
    kwonly: u32 = 0,
    first_line: u32,
    bytecode: []const u8 = &.{},
    consts: []const Const = &.{},
    names: []const []const u8 = &.{},
    varnames: []const []const u8 = &.{},
    cellvars: []const []const u8 = &.{},
    freevars: []const []const u8 = &.{},
    /// For each cell, the parameter index it starts from, or -1.
    cell_params: []const i32 = &.{},
    lines: []const Line = &.{},
    stacksize: u32 = 0,
    blocksize: u32 = 0,
};

pub const Error = error{ SyntaxError, IndentationError, OutOfMemory };

pub const Failure = struct {
    message: []const u8 = "",
    line: u32 = 0,
    /// The 1-based byte column on `line`, or 0 when only the line is known.
    col: u32 = 0,
    indentation: bool = false,
    /// An input: the module may await at its top level, as `PyCF_ALLOW_TOP_LEVEL_AWAIT` allows.
    top_await: bool = false,
};

/// Parses and compiles `source` as a module. On a syntax error `failure` holds the message.
pub fn compileModule(gpa: Allocator, source: []const u8, failure: *Failure) Error!*Unit {
    try checkEncoding(gpa, source, failure);
    var p = parser_mod.Parser.init(gpa, source);
    p.begin() catch |err| return fromParser(err, &p, failure);
    const tree = p.module() catch |err| return fromParser(err, &p, failure);
    return compileTree(gpa, tree, failure);
}

/// Compiles a module for `compile(..., "single")`: each top-level expression statement passes
/// its value to `sys.displayhook`, as an interactive prompt does.
pub fn compileInteractive(gpa: Allocator, source: []const u8, failure: *Failure) Error!*Unit {
    try checkEncoding(gpa, source, failure);
    var p = parser_mod.Parser.init(gpa, source);
    p.begin() catch |err| return fromParser(err, &p, failure);
    const tree = p.module() catch |err| return fromParser(err, &p, failure);
    singleStatement(&p, tree.body) catch |err| return fromParser(err, &p, failure);
    try displayHooks(gpa, tree);
    return compileTree(gpa, tree, failure);
}

/// Refuses a "single" source that holds more than one logical line, as CPython's parser does.
/// Statements after the first must follow a `;` of the same line, and none may follow a
/// compound statement.
fn singleStatement(p: *parser_mod.Parser, body: []const *Stmt) parser_mod.Error!void {
    const source = p.lex.src;
    assert(source.len <= std.math.maxInt(u32));
    for (body[@min(body.len, 1)..], 1..) |s, i| {
        const before = body[i - 1];
        assert(s.line >= before.line);
        const compound = switch (before.kind) {
            .function, .class, .@"if", .@"while", .@"for", .with, .@"try", .match => true,
            else => false,
        };
        if (compound) return singleFail(p, "invalid syntax", s.line);
        const from = lineOffset(source, before.span.end_line) + before.span.end_col;
        const to = lineOffset(source, s.line) + s.span.col;
        if (from > to or std.mem.indexOfScalar(u8, source[from..to], ';') == null) {
            const message = "multiple statements found while compiling a single statement";
            return singleFail(p, message, body[0].line);
        }
    }
}

fn singleFail(p: *parser_mod.Parser, message: []const u8, line: u32) parser_mod.Error {
    assert(message.len > 0);
    assert(line >= 1);
    p.lex.message = message;
    p.lex.error_line = line;
    return error.SyntaxError;
}

/// The byte offset in `source` where line `line`, counted from 1, starts.
fn lineOffset(source: []const u8, line: u32) u32 {
    assert(line >= 1);
    var seen: u32 = 1;
    var i: u32 = 0;
    while (seen < line and i < source.len) : (i += 1) {
        if (source[i] == '\n') seen += 1;
    }
    assert(i <= source.len);
    return i;
}

/// Passes the value of each expression statement outside a function or class body to
/// `sys.displayhook`, as CPython's interactive mode compiles it, compound bodies included.
fn displayHooks(gpa: Allocator, tree: ast.Module) Error!void {
    var work: std.ArrayList([]*Stmt) = .empty;
    try work.append(gpa, tree.body);
    assert(work.items.len == 1);
    while (work.pop()) |body| for (body) |s| switch (s.kind) {
        .@"if" => |x| try work.appendSlice(gpa, &.{ x.body, x.else_body }),
        .@"while" => |x| try work.appendSlice(gpa, &.{ x.body, x.else_body }),
        .@"for" => |x| try work.appendSlice(gpa, &.{ x.body, x.else_body }),
        .with => |x| try work.append(gpa, x.body),
        .@"try" => |x| {
            try work.appendSlice(gpa, &.{ x.body, x.else_body, x.final });
            for (x.handlers) |h| try work.append(gpa, h.body);
        },
        .match => |x| for (x.cases) |case| try work.append(gpa, case.body),
        .expr => |e| {
            const import = try newExpr(gpa, e.line, .{ .name = "__import__" });
            const sys = try newExpr(gpa, e.line, .{ .constant = .{ .str = "sys" } });
            const module = try newExpr(gpa, e.line, .{ .call = .{ .func = import, .args = try gpa.dupe(*Expr, &.{sys}), .keywords = &.{} } });
            const hook = try newExpr(gpa, e.line, .{ .attribute = .{ .value = module, .name = "displayhook" } });
            s.kind = .{ .expr = try newExpr(gpa, e.line, .{ .call = .{ .func = hook, .args = try gpa.dupe(*Expr, &.{e}), .keywords = &.{} } }) };
        },
        else => {},
    };
}

/// The modes of `compile` with `PyCF_ONLY_AST`.
pub const AstMode = enum { exec, eval, single, func_type };

/// Parses `source` into the tree `ast.parse` returns, which keeps what the compiler's tree
/// lowers. An eval source keeps its leading spaces, which CPython's parser refuses.
pub fn parseForAst(gpa: Allocator, source: []const u8, mode: AstMode, failure: *Failure) Error!astencode.Root {
    try checkEncoding(gpa, source, failure);
    var p = parser_mod.Parser.init(gpa, source);
    p.begin() catch |err| return fromParser(err, &p, failure);
    p.ast_mode = true;
    return parseRoot(&p, mode) catch |err| return fromParser(err, &p, failure);
}

fn parseRoot(p: *parser_mod.Parser, mode: AstMode) parser_mod.Error!astencode.Root {
    switch (mode) {
        .exec => return .{ .module = (try p.module()).body },
        .single => {
            const body = (try p.module()).body;
            try singleStatement(p, body);
            return .{ .interactive = body };
        },
        .eval, .func_type => {},
    }
    while (p.tok.kind == .newline) p.tok = try p.lex.next();
    if (p.tok.kind == .indent) {
        p.lex.message = "unexpected indent";
        p.lex.error_line = p.tok.line;
        return error.IndentationError;
    }
    const root: astencode.Root = if (mode == .eval)
        .{ .expression = try p.starExpressions() }
    else
        try p.funcType();
    while (p.tok.kind == .newline) p.tok = try p.lex.next();
    if (p.tok.kind != .end) {
        if (p.lex.message.len == 0) {
            p.lex.message = "invalid syntax";
            p.lex.error_line = p.tok.line;
        }
        return error.SyntaxError;
    }
    return root;
}

/// Compiles a tree that `ast` built, which `astdecode.zig` read from its program.
pub fn compileRoot(gpa: Allocator, root: astencode.Root, failure: *Failure) Error!*Unit {
    switch (root) {
        .module => |body| return compileTree(gpa, .{ .body = body }, failure),
        .interactive => |body| {
            const tree: ast.Module = .{ .body = body };
            try displayHooks(gpa, tree);
            return compileTree(gpa, tree, failure);
        },
        .expression => |e| {
            const s = try gpa.create(Stmt);
            s.* = .{ .line = e.line, .kind = .{ .expr = e } };
            const tree: ast.Module = .{ .body = try gpa.dupe(*Stmt, &.{s}) };
            return compileTreeAs(gpa, tree, failure, e);
        },
        .func_type => unreachable,
    }
}

fn newExpr(gpa: Allocator, line: u32, kind: @FieldType(Expr, "kind")) Error!*Expr {
    const e = try gpa.create(Expr);
    e.* = .{ .line = line, .kind = kind };
    return e;
}

/// A t-string (PEP 750) as `__template__(part, ...)`: each literal a str, each field a tuple
/// of its value, its source text, its conversion or None, and its formatted spec.
fn lowerTemplate(gpa: Allocator, e: *const Expr, parts: []const ast.FString) Error!*Expr {
    assert(e.kind == .template);
    var args: std.ArrayList(*Expr) = .empty;
    for (parts) |part| switch (part) {
        .literal => |l| try args.append(gpa, try newExpr(gpa, e.line, .{ .constant = .{ .str = l.text } })),
        .field => |f| {
            const conversion: ast.Constant = if (f.conversion == 0)
                .none
            else
                .{ .str = try gpa.dupe(u8, &.{f.conversion}) };
            const spec = f.spec orelse try newExpr(gpa, e.line, .{ .constant = .{ .str = "" } });
            const fields = try gpa.dupe(*Expr, &.{
                f.value,
                try newExpr(gpa, e.line, .{ .constant = .{ .str = f.source } }),
                try newExpr(gpa, e.line, .{ .constant = conversion }),
                spec,
            });
            try args.append(gpa, try newExpr(gpa, e.line, .{ .tuple = fields }));
        },
    };
    const func = try newExpr(gpa, e.line, .{ .name = "__template__" });
    assert(args.items.len == parts.len);
    return newExpr(gpa, e.line, .{ .call = .{ .func = func, .args = args.items, .keywords = &.{} } });
}

/// Compiles an expression for `eval`.
pub fn compileEval(gpa: Allocator, source: []const u8, failure: *Failure) Error!*Unit {
    try checkEncoding(gpa, source, failure);
    var p = parser_mod.Parser.init(gpa, source);
    p.begin() catch |err| return fromParser(err, &p, failure);
    while (p.tok.kind == .newline or p.tok.kind == .indent) {
        p.tok = p.lex.next() catch |err| return fromParser(err, &p, failure);
    }
    const e = p.starExpressions() catch |err| return fromParser(err, &p, failure);
    while (p.tok.kind == .newline) p.tok = p.lex.next() catch |err| return fromParser(err, &p, failure);
    if (p.tok.kind != .end) {
        failure.* = .{ .message = "invalid syntax", .line = p.tok.line };
        return error.SyntaxError;
    }
    const s = try gpa.create(Stmt);
    s.* = .{ .line = e.line, .kind = .{ .expr = e } };
    const tree: ast.Module = .{ .body = try gpa.dupe(*Stmt, &.{s}) };
    return compileTreeAs(gpa, tree, failure, e);
}

/// Whether a source may declare its encoding: it starts with a UTF-8 BOM, or `coding:` or
/// `coding=` occurs in its first two lines. `compile` and `exec` decode such bytes in the
/// prelude, which applies PEP 263's rules, and compile the text.
pub fn declaresEncoding(source: []const u8) bool {
    if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) return true;
    var start: usize = 0;
    var line: u32 = 0;
    while (line < 2 and start < source.len) : (line += 1) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        var at = start;
        while (std.mem.indexOfPos(u8, source[0..end], at, "coding")) |found| {
            const next = found + "coding".len;
            if (next < end and (source[next] == ':' or source[next] == '=')) return true;
            at = found + 1;
        }
        start = end + 1;
    }
    assert(line <= 2);
    return false;
}

/// Refuses a source that is not UTF-8, as CPython does without an encoding declaration, so
/// no string the source holds can end inside a code point. Lines end at LF, CRLF or a lone CR.
fn checkEncoding(gpa: Allocator, source: []const u8, failure: *Failure) Error!void {
    var i: usize = 0;
    var line: u32 = 1;
    while (i < source.len) {
        const c = source[i];
        if (c < 0x80) {
            if (c == '\n' or (c == '\r' and (i + 1 == source.len or source[i + 1] != '\n'))) line += 1;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const valid = len > 0 and i + len <= source.len and
            if (std.unicode.utf8Decode(source[i .. i + len])) |_| true else |_| false;
        if (!valid) {
            failure.* = .{
                .message = try gpa.print("Non-UTF-8 code starting with '\\x{x:0>2}' on line {d}, " ++
                    "but no encoding declared; see https://peps.python.org/pep-0263/ for details", .{ c, line }),
                .line = line,
            };
            return error.SyntaxError;
        }
        i += len;
    }
    assert(i == source.len);
    assert(line >= 1);
}

fn fromParser(err: anyerror, p: ?*parser_mod.Parser, failure: *Failure) Error { // tidy: vtable
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (p) |parser| {
        failure.* = .{ .message = parser.message(), .line = parser.errorLine(), .col = parser.errorCol() };
    } else failure.* = .{ .message = "invalid syntax", .line = 1 };
    failure.indentation = err == error.IndentationError;
    return error.SyntaxError;
}

fn compileTree(gpa: Allocator, tree: ast.Module, failure: *Failure) Error!*Unit {
    return compileTreeAs(gpa, tree, failure, null);
}

/// Compiles `tree`, whose code returns the value of `result` when an `eval` names one.
fn compileTreeAs(gpa: Allocator, tree: ast.Module, failure: *Failure, result: ?*Expr) Error!*Unit {
    var table: symtable.Table = .{ .gpa = gpa };
    table.build(tree) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        failure.* = .{ .message = table.message, .line = table.line };
        return error.SyntaxError;
    };
    var c: Compiler = .{ .gpa = gpa, .table = &table, .scope = table.top, .unit = undefined, .failure = failure };
    return c.module(tree, result) catch |err| {
        if (err == error.SyntaxError and failure.message.len == 0) failure.* = .{ .message = table.message, .line = table.line };
        return err;
    };
}

/// CPython's `CO_MAXBLOCKS`: the deepest nesting of loops, `try` and `with` in one function.
const max_static_blocks = 21;

const Block = union(enum) {
    loop: struct { start: u32, breaks: std.ArrayList(u32), is_for: bool },
    /// A `try` body with a `finally`, whose statements run on every way out.
    finally_try: []*Stmt,
    /// A handler body with a saved exception and a runtime block.
    handler: bool,
    /// A `finally` body entered by an exception, with the exception on the stack.
    finally_end,
    /// A `with` body: leaving it calls `__exit__`.
    with: bool,
    /// A handler that bound `as name`, which the way out deletes.
    handler_cleanup: ?[]const u8,
    /// A `pop_block` the way out must run, for a block that needs no other cleanup.
    setup,
    /// A value a `return` keeps on the stack while a `finally` body runs inline, which a
    /// `break` or `continue` in that body drops.
    pop_value,
    /// An `except*` clause body, which no `break`, `continue` or `return` may leave.
    star_handler: ?[]const u8,
};

/// The stack effect of `op`, taken or not when it jumps, for the frame analysis of
/// `f_lineno` jumps.
pub const stackEffect = Compiler.effect;

const Compiler = struct {
    gpa: Allocator,
    table: *symtable.Table,
    scope: *Scope,
    unit: *Unit,
    failure: *Failure,
    buf: std.ArrayList(u8) = .empty,
    consts: std.ArrayList(Const) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    lines: std.ArrayList(Line) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    depth: i32 = 0,
    max_depth: i32 = 0,
    runtime_blocks: u32 = 0,
    max_blocks: u32 = 0,
    line: u32 = 1,
    qualname: []const u8 = "",
    /// The scope that names this one's qualified name, which skips class bodies' locals.
    in_class_name: []const u8 = "",
    /// The expression nesting being compiled, bounded by `ast.max_nest`.
    nest: u32 = 0,
    /// The innermost inlined comprehension being compiled into this scope's code, whose
    /// names resolve through it (PEP 709).
    inlined: ?*Scope = null,
    /// The position of a `pass` statement's `nop` that the next instruction may replace.
    pass_nop: ?u32 = null,
    /// The attribute names of the nearest enclosing class body, outside this scope, to which
    /// a store to `self.name` here adds `name`, as CPython collects `__static_attributes__`.
    static_attrs: ?*std.ArrayList([]const u8) = null,
    /// A class body's own `__static_attributes__`, which the scopes inside it fill.
    class_attrs: ?*std.ArrayList([]const u8) = null,
    /// The `try` statements around the code being compiled, where imports stay eager.
    in_try: u32 = 0,

    /// Whether `await`, `async for` and `async with` may appear here: in an async function, or
    /// at the top level of a module compiled with `PyCF_ALLOW_TOP_LEVEL_AWAIT`.
    fn awaitAllowed(c: *const Compiler) bool {
        if (c.unit.flags & (code.flags.coroutine | code.flags.async_generator) != 0) return true;
        return c.scope.kind == .module and c.failure.top_await;
    }

    /// Refuses an `async for` or `async with` where `awaitAllowed` fails, as CPython does.
    fn asyncStmt(c: *Compiler, what: []const u8, line: u32) Error!void {
        assert(what.len > 0);
        if (c.awaitAllowed()) return;
        return c.fail(if (std.mem.eql(u8, what, "for")) "'async for' outside async function" else "'async with' outside async function", line);
    }

    fn fail(c: *Compiler, text: []const u8, line: u32) Error {
        if (c.failure.message.len == 0) c.failure.* = .{ .message = text, .line = line };
        return error.SyntaxError;
    }

    pub fn effect(op: Op, arg: u32, jump: bool) i32 {
        const n: i32 = @intCast(arg & 0xFFFF);
        return switch (op) {
            .nop, .store_classdict, .jump, .delete_fast, .delete_deref, .delete_global, .delete_name, .unary_op, .get_iter, .get_yield_from_iter, .get_awaitable, .get_aiter, .setup_finally, .pop_block, .list_to_tuple, .async_gen_wrap, .generator_check, .swap, .print_expr => if (op == .print_expr) -1 else 0,
            .pop_top, .store_fast, .store_cell, .store_deref, .store_global, .store_name, .delete_attr, .pop_jump_if_false, .pop_jump_if_true, .return_value, .import_star, .list_append, .set_add, .list_extend, .set_update, .dict_update, .dict_merge, .pop_jump_if_none, .pop_jump_if_not_none => -1,
            .copy, .load_const, .load_fast, .load_fast_and_clear, .swap_cell, .load_deref, .load_closure, .load_global, .load_name, .load_classderef, .load_from_classdict, .load_from_classdict_or_deref, .load_build_class, .load_assertion_error, .get_len, .match_mapping, .match_sequence, .match_keys, .get_anext, .before_with, .before_async_with => 1,
            .load_attr, .yield_value, .return_const, .setup_class => 0,
            .load_method => 1,
            .store_attr, .map_add, .delete_subscr => -2,
            .binary_op, .inplace_op, .compare_op, .is_op, .contains_op, .binary_subscr, .import_from => if (op == .import_from) 1 else -1,
            .store_subscr => -3,
            .build_slice => 1 - n,
            .build_tuple, .build_list, .build_set, .build_string => 1 - n,
            .build_map => 1 - 2 * n,
            .format_value => if (arg & 1 != 0) -1 else 0,
            .unpack_sequence => n - 1,
            .unpack_ex => @as(i32, @intCast(arg & 0xFF)) + @as(i32, @intCast(arg >> 8)),
            .for_iter => if (jump) -1 else 1,
            .send => if (jump) -1 else 0,
            .call => -n,
            .call_kw => -n - 1,
            .call_ex => -1 - n,
            .call_method => -n - 1,
            .make_function => -@as(i32, @popCount(arg)),
            .raise => -n,
            .reraise => -1,
            .push_exc_info => 1,
            .pop_except => -1,
            .check_exc_match => 0,
            .check_eg_match => -1,
            .exc_args => 3,
            .import_name => -1,
            .match_class => -2,
            .with_exit => -1,
        };
    }

    /// Each code object starts with a `nop` on its first line, line 0 for a module, where
    /// CPython places RESUME, so `f_lineno` and `co_lines` agree at a traced call.
    fn prologue(c: *Compiler) Error!void {
        if (c.buf.items.len != 0) return;
        const first: u32 = if (c.unit.flags & code.flags.module != 0) 0 else c.unit.first_line;
        try c.lines.append(c.gpa, .{ .pc = 0, .line = first });
        var word: [code.inst_size]u8 = @splat(0);
        word[0] = @backingInt(Op.nop);
        try c.buf.appendSlice(c.gpa, &word);
        assert(c.buf.items.len == code.inst_size);
    }

    fn emit(c: *Compiler, op: Op, arg: u32) Error!void {
        try c.prologue();
        if (c.pass_nop) |at| {
            c.pass_nop = null;
            // The instruction takes the place of a `pass` nop on its line, whose entry in the
            // line table now marks it.
            const last = c.lines.items[c.lines.items.len - 1];
            const last_word = at + code.inst_size == c.buf.items.len;
            if (last_word and last.pc == at and last.line == c.line) {
                c.buf.shrinkRetainingCapacity(at);
            }
        }
        if (c.lines.items.len == 0 or c.lines.items[c.lines.items.len - 1].line != c.line) {
            try c.lines.append(c.gpa, .{ .pc = @intCast(c.buf.items.len), .line = c.line });
        }
        if (!op.hasArg()) assert(arg == 0);
        var word: [code.inst_size]u8 = @splat(0);
        word[0] = @backingInt(op);
        std.mem.writeInt(u32, word[code.arg_offset..][0..4], arg, .little);
        try c.buf.appendSlice(c.gpa, &word);
        c.depth += effect(op, arg, false);
        if (op.isJump()) {
            const taken = c.depth - effect(op, arg, false) + effect(op, arg, true);
            c.max_depth = @max(c.max_depth, taken);
        }
        if (op == .setup_finally) {
            c.runtime_blocks += 1;
            c.max_blocks = @max(c.max_blocks, c.runtime_blocks);
            // The handler starts with the exception and its saved state on the stack.
            c.max_depth = @max(c.max_depth, c.depth + 3);
        }
        if (op == .pop_block or op == .pop_except) c.runtime_blocks -|= 1;
        if (op == .push_exc_info) {
            c.runtime_blocks += 1;
            c.max_blocks = @max(c.max_blocks, c.runtime_blocks);
        }
        c.max_depth = @max(c.max_depth, c.depth);
    }

    fn op0(c: *Compiler, op: Op) Error!void {
        return c.emit(op, 0);
    }

    /// The position of the next instruction. A jump may target it, so a `pass` nop before it
    /// stays.
    fn here(c: *Compiler) u32 {
        c.pass_nop = null;
        return @intCast(c.buf.items.len);
    }

    /// Emits a `nop` that carries a `pass` statement's line, as CPython does, so tracing
    /// reports the line. When the previous instruction carries the line, or the next one does
    /// and no jump targets the `nop`, CPython drops it and so does `emit`, which keeps loops
    /// such as `for x in r: pass` free of it. A `nop` that stays charges one unit of fuel.
    fn passStmt(c: *Compiler) Error!void {
        try c.prologue();
        assert(c.lines.items.len > 0);
        if (c.lines.items[c.lines.items.len - 1].line == c.line) return;
        const at: u32 = @intCast(c.buf.items.len);
        try c.op0(.nop);
        c.pass_nop = at;
        assert(c.buf.items.len == at + code.inst_size);
    }

    /// Emit a jump whose target `patch` sets later, and return its position.
    fn jumpFrom(c: *Compiler, op: Op) Error!u32 {
        const at = c.here();
        try c.emit(op, 0);
        return at;
    }

    /// Jump with the top value kept when its truth is `when`, else pop it and fall through.
    /// The truth test runs on a copy, so a `__bool__` call that resumes the jump with its
    /// result never replaces the value the expression keeps.
    fn jumpKeeping(c: *Compiler, when: bool) Error!u32 {
        try c.emit(.copy, 1);
        const at = try c.jumpFrom(if (when) .pop_jump_if_true else .pop_jump_if_false);
        try c.op0(.pop_top);
        return at;
    }

    /// Gives each jump to the implicit return that starts at `exit` and ends the code its own
    /// copy on the jump's line, as CPython duplicates small exit blocks, so a traced return
    /// reports the line the frame left from, such as a loop test.
    fn splitExits(c: *Compiler, exit: u32) Error!void {
        const end = c.here();
        assert(exit < end);
        const exit_line = lineAt(c.lines.items, exit);
        var pc: u32 = 0;
        while (pc < exit) {
            const op: Op = @fromBackingInt(c.buf.items[pc]);
            const jumps = switch (op) {
                .jump, .pop_jump_if_false, .pop_jump_if_true, .pop_jump_if_none, .pop_jump_if_not_none, .for_iter => true,
                else => false,
            };
            if (jumps and c.jumpEnd(code.readArg(c.buf.items, pc)) == exit) {
                const line = lineAt(c.lines.items, pc);
                if (line != exit_line) {
                    c.line = line;
                    c.depth = 0;
                    const stub = c.here();
                    var at = exit;
                    while (at < end) {
                        const tail: Op = @fromBackingInt(c.buf.items[at]);
                        try c.emit(tail, if (tail.hasArg()) code.readArg(c.buf.items, at) else 0);
                        at += tail.size();
                    }
                    c.patchTo(pc, stub);
                }
            }
            pc += op.size();
        }
        assert(pc == exit);
    }

    /// Follows unconditional jumps and the `pop_block` of a finished try body from `target`,
    /// as CPython threads jumps. A return after them leaves the frame, so skipping a
    /// `pop_block` changes nothing.
    fn jumpEnd(c: *const Compiler, target: u32) u32 {
        var at = target;
        var hops: u32 = 0;
        while (hops < 64 and at < c.buf.items.len) : (hops += 1) {
            const op: Op = @fromBackingInt(c.buf.items[at]);
            const next = switch (op) {
                .jump => code.readArg(c.buf.items, at),
                .pop_block => at + code.inst_size,
                else => break,
            };
            if (next == at) break;
            at = next;
        }
        assert(hops <= 64);
        return at;
    }

    fn patch(c: *Compiler, at: u32) void {
        c.patchTo(at, c.here());
    }

    fn patchTo(c: *Compiler, at: u32, target: u32) void {
        assert(Op.isJump(@fromBackingInt(c.buf.items[at])));
        std.mem.writeInt(u32, c.buf.items[at + code.arg_offset ..][0..4], target, .little);
    }

    fn lineAt(lines: []const Line, pc: u32) u32 {
        assert(lines.len > 0);
        var line = lines[0].line;
        for (lines) |entry| {
            if (entry.pc > pc) break;
            line = entry.line;
        }
        return line;
    }

    fn constIndex(c: *Compiler, value: Const) Error!u32 {
        for (c.consts.items, 0..) |existing, i| {
            if (sameConst(existing, value)) return @intCast(i);
        }
        try c.consts.append(c.gpa, value);
        return @intCast(c.consts.items.len - 1);
    }

    fn sameConst(a: Const, b: Const) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .none, .true, .false, .ellipsis => true,
            .int => |x| std.mem.eql(u8, x, b.int),
            .float => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.float)),
            .imag => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.imag)),
            .str => |x| std.mem.eql(u8, x, b.str),
            .name => |x| std.mem.eql(u8, x, b.name),
            .bytes => |x| std.mem.eql(u8, x, b.bytes),
            .code => |x| x == b.code,
            .tuple => false,
        };
    }

    fn loadConst(c: *Compiler, value: Const) Error!void {
        try c.emit(.load_const, try c.constIndex(value));
    }

    fn nameIndex(c: *Compiler, name: []const u8) Error!u32 {
        for (c.names.items, 0..) |existing, i| if (std.mem.eql(u8, existing, name)) return @intCast(i);
        try c.names.append(c.gpa, name);
        return @intCast(c.names.items.len - 1);
    }

    /// Private names in a class body are mangled to `_Class__name`.
    fn mangle(c: *Compiler, name: []const u8) Error![]const u8 {
        if (c.in_class_name.len == 0) return name;
        if (name.len < 3 or !std.mem.startsWith(u8, name, "__")) return name;
        if (std.mem.endsWith(u8, name, "__") or std.mem.indexOfScalar(u8, name, '.') != null) return name;
        const cls = std.mem.trimStart(u8, c.in_class_name, "_");
        if (cls.len == 0) return name;
        return std.mem.concat(c.gpa, u8, &.{ "_", cls, name });
    }

    const Access = enum { load, store, delete };

    fn nameOp(c: *Compiler, raw: []const u8, access: Access) Error!void {
        if (c.inlined) |comp| return c.inlinedNameOp(comp, try c.mangle(raw), access);
        const name = try c.mangle(raw);
        const b = c.scope.binding(name);
        const s = c.scope;
        switch (b) {
            .local => {
                const index = s.localIndex(name).?;
                try c.emit(switch (access) {
                    .load => .load_fast,
                    .store => .store_fast,
                    .delete => .delete_fast,
                }, index);
            },
            .cell, .free => {
                const index = s.derefIndex(name).?;
                if (access == .load and s.kind == .class) {
                    try c.emit(.load_classderef, (try c.nameIndex(name)) | (index << 16));
                    return;
                }
                // A type parameter's own scope binds it in a cell, which the class cannot shadow.
                const own = b == .cell or std.mem.eql(u8, name, "__classdict__");
                if (access == .load and s.class_annotate and !own) {
                    const classdict = s.derefIndex("__classdict__").?;
                    try c.emit(.load_from_classdict_or_deref, index | (classdict << 16));
                    return;
                }
                try c.emit(switch (access) {
                    .load => .load_deref,
                    .store => .store_deref,
                    .delete => .delete_deref,
                }, index);
            },
            .global_implicit => if (access == .load and s.class_annotate) {
                try c.emit(.load_from_classdict, (try c.nameIndex(name)) | (s.derefIndex("__classdict__").? << 16));
            } else try c.emit(switch (access) {
                .load => .load_global,
                .store => .store_global,
                .delete => .delete_global,
            }, try c.nameIndex(name)),
            .global_explicit => try c.emit(switch (access) {
                .load => .load_global,
                .store => .store_global,
                .delete => .delete_global,
            }, try c.nameIndex(name)),
            .name => try c.emit(switch (access) {
                .load => .load_name,
                .store => .store_name,
                .delete => .delete_name,
            }, try c.nameIndex(name)),
        }
    }

    /// Compiles a name of the inlined comprehension `comp` (PEP 709): its own locals and cells
    /// and the names it shares with enclosing scopes live in the host frame's slots, as
    /// CPython's `push_inlined_comprehension_state` arranges.
    fn inlinedNameOp(c: *Compiler, comp: *Scope, name: []const u8, access: Access) Error!void {
        assert(comp.inlined);
        assert(comp.host() == c.scope);
        var s = comp;
        var b = s.binding(name);
        // A free name resolves where an enclosing inlined scope or the host binds it.
        while (s.inlined and b == .free) {
            s = s.parent.?;
            b = s.binding(name);
        }
        const host = c.scope;
        const deref = host.derefIndex(name);
        const slot: Op = switch (b) {
            .local => if (hostCell(host, name)) .load_deref else return c.emit(switch (access) {
                .load => .load_fast,
                .store => .store_fast,
                .delete => .delete_fast,
            }, host.localIndex(name).?),
            .cell, .free => .load_deref,
            // A class's name that a closure of an enclosing function also binds.
            .name => if (deref != null) .load_deref else .load_name,
            // A module's comprehension reads its other names as the module does.
            .global_implicit => if (host.kind == .module) .load_name else .load_global,
            .global_explicit => .load_global,
        };
        try c.emit(switch (slot) {
            .load_deref => switch (access) {
                .load => .load_deref,
                .store => .store_deref,
                .delete => .delete_deref,
            },
            .load_name => switch (access) {
                .load => .load_name,
                .store => .store_name,
                .delete => .delete_name,
            },
            else => switch (access) {
                .load => .load_global,
                .store => .store_global,
                .delete => .delete_global,
            },
        }, if (slot == .load_deref) deref.? else try c.nameIndex(name));
    }

    /// Whether the host keeps `name` in a cell, which a local of an inlined comprehension of
    /// that name then also uses: a fresh cell while the comprehension runs, as CPython's
    /// shared slot holds the comprehension's value, so `locals()` reports it.
    fn hostCell(host: *const Scope, name: []const u8) bool {
        assert(!host.inlined);
        const b = host.binding(name);
        return b == .cell or b == .free;
    }

    fn finish(c: *Compiler, unit: *Unit) Error!void {
        unit.bytecode = try c.buf.toOwnedSlice(c.gpa);
        unit.consts = try c.consts.toOwnedSlice(c.gpa);
        unit.names = try c.names.toOwnedSlice(c.gpa);
        unit.lines = try c.lines.toOwnedSlice(c.gpa);
        unit.stacksize = @intCast(c.max_depth + 4);
        unit.blocksize = c.max_blocks + 1;
        const s = c.scope;
        unit.varnames = s.varnames.items;
        unit.cellvars = s.cellvars.items;
        unit.freevars = s.freevars.items;
        const params = try c.gpa.alloc(i32, s.cellvars.items.len);
        const nparams = unit.argcount + unit.kwonly +
            @as(u32, @intFromBool(unit.flags & code.flags.varargs != 0)) +
            @intFromBool(unit.flags & code.flags.varkeywords != 0);
        for (s.cellvars.items, params) |name, *dest| {
            dest.* = -1;
            if (s.localIndex(name)) |i| {
                if (i < nparams) dest.* = @intCast(i);
            }
        }
        unit.cell_params = params;
        if (s.cellvars.items.len == 0 and s.freevars.items.len == 0 and s.kind != .module and s.kind != .class)
            unit.flags |= 0;
    }

    fn module(c: *Compiler, tree: ast.Module, result: ?*Expr) Error!*Unit {
        const unit = try c.gpa.create(Unit);
        unit.* = .{ .name = "<module>", .qualname = "<module>", .first_line = 1, .flags = code.flags.module };
        c.unit = unit;
        try c.prologue();
        if (result) |e| {
            assert(tree.body.len == 1);
            try c.expr(e);
        } else {
            try c.bodyAnnotate(tree.body, "__annotate__", 1);
            try c.body(tree.body, true);
            try c.loadConst(.none);
        }
        try c.op0(.return_value);
        try c.finish(unit);
        return unit;
    }

    /// The simple-name annotations a module or class body holds, in source order, outside
    /// nested functions and classes.
    fn collectAnnotations(gpa: Allocator, list: []*Stmt, out: *std.ArrayList(*Stmt)) Error!void {
        var stack: std.ArrayList([]*Stmt) = .empty;
        try stack.append(gpa, list);
        // Bodies are walked depth first with an explicit stack, so later siblings follow.
        var pending: std.ArrayList(*Stmt) = .empty;
        while (stack.pop()) |items| {
            var i: usize = items.len;
            while (i > 0) {
                i -= 1;
                try pending.append(gpa, items[i]);
            }
            while (pending.pop()) |s| switch (s.kind) {
                .ann_assign => |an| if (an.simple and an.target.kind == .name) try out.append(gpa, s),
                .@"if" => |x| try pushBodies(gpa, &pending, &.{ x.body, x.else_body }),
                .@"for" => |x| try pushBodies(gpa, &pending, &.{ x.body, x.else_body }),
                .@"while" => |x| try pushBodies(gpa, &pending, &.{ x.body, x.else_body }),
                .with => |x| try pushBodies(gpa, &pending, &.{x.body}),
                .@"try" => |x| {
                    try pushBodies(gpa, &pending, &.{x.final});
                    try pushBodies(gpa, &pending, &.{x.else_body});
                    var h: usize = x.handlers.len;
                    while (h > 0) {
                        h -= 1;
                        try pushBodies(gpa, &pending, &.{x.handlers[h].body});
                    }
                    try pushBodies(gpa, &pending, &.{x.body});
                },
                .match => |m| {
                    var k: usize = m.cases.len;
                    while (k > 0) {
                        k -= 1;
                        try pushBodies(gpa, &pending, &.{m.cases[k].body});
                    }
                },
                else => {},
            };
        }
    }

    /// Push `bodies` onto `pending` so the first statement of the first body pops first.
    fn pushBodies(gpa: Allocator, pending: *std.ArrayList(*Stmt), bodies: []const []*Stmt) Error!void {
        var b: usize = bodies.len;
        while (b > 0) {
            b -= 1;
            var i: usize = bodies[b].len;
            while (i > 0) {
                i -= 1;
                try pending.append(gpa, bodies[b][i]);
            }
        }
    }

    /// Store the body's `__annotate__` under `store_as`, when the body annotates a name.
    fn bodyAnnotate(c: *Compiler, list: []*Stmt, store_as: []const u8, line: u32) Error!void {
        const scope = c.scope.annotate orelse return;
        var anns: std.ArrayList(*Stmt) = .empty;
        try collectAnnotations(c.gpa, list, &anns);
        assert(anns.items.len > 0);
        const unit = try c.gpa.create(Unit);
        const qualname = try c.qualify("__annotate__");
        unit.* = .{ .name = "__annotate__", .qualname = qualname, .first_line = line };
        unit.argcount = 1;
        unit.flags = code.flags.optimized | code.flags.newlocals;
        var sub: Compiler = .{
            .gpa = c.gpa,
            .table = c.table,
            .scope = scope,
            .unit = unit,
            .failure = c.failure,
            .qualname = qualname,
            .in_class_name = c.in_class_name,
            .static_attrs = c.class_attrs orelse c.static_attrs,
            .line = line,
        };
        try sub.prologue();
        _ = try sub.constIndex(.none);
        try sub.nameOp("format", .load);
        try sub.loadConst(.{ .int = "2" });
        try sub.emit(.compare_op, @backingInt(code.CmpOp.gt));
        const ok = try sub.jumpFrom(.pop_jump_if_false);
        try sub.nameOp("NotImplementedError", .load);
        try sub.emit(.raise, 1);
        sub.patch(ok);
        for (anns.items) |s| {
            const an = s.kind.ann_assign;
            sub.line = s.line;
            try sub.loadConst(.{ .str = try c.mangle(an.target.kind.name) });
            try sub.expr(an.annotation);
        }
        try sub.emit(.build_map, @intCast(anns.items.len));
        try sub.op0(.return_value);
        try sub.finish(unit);
        try c.closure(scope, unit, 0);
        try c.nameOp(store_as, .store);
    }

    // A module or class body stores a leading string literal as `__doc__`.
    fn body(c: *Compiler, list: []*Stmt, doc: bool) Error!void {
        var rest = list;
        if (doc and list.len > 0) {
            if (docString(list[0])) |text| {
                c.line = list[0].line;
                try c.loadConst(.{ .str = try cleanDoc(c.gpa, text) });
                try c.nameOp("__doc__", .store);
                rest = list[1..];
            }
        }
        for (rest) |s| try c.stmt(s);
    }

    fn docString(s: *Stmt) ?[]const u8 {
        if (s.kind != .expr) return null;
        const e = s.kind.expr;
        if (e.kind != .constant or e.kind.constant != .str) return null;
        return e.kind.constant.str;
    }

    /// The docstring `text` as CPython's compiler stores it: tabs expanded to columns of eight,
    /// the first line's leading spaces removed, and the margin that the later lines with text
    /// share removed from every later line. The tree keeps the text as written.
    fn cleanDoc(gpa: std.mem.Allocator, text: []const u8) Error![]const u8 {
        const tabs = std.mem.count(u8, text, "\t");
        const doc = if (tabs == 0) text else expand: {
            const out = try gpa.alloc(u8, text.len + tabs * 7);
            var n: usize = 0;
            var col: usize = 0;
            for (text) |b| {
                if (b == '\t') {
                    const pad = 8 - col % 8;
                    @memset(out[n..][0..pad], ' ');
                    n += pad;
                    col += pad;
                    continue;
                }
                out[n] = b;
                n += 1;
                // A column holds one character, so a UTF-8 continuation byte adds none.
                if (b == '\n' or b == '\r') col = 0 else if (b & 0xc0 != 0x80) col += 1;
            }
            assert(n <= out.len);
            break :expand out[0..n];
        };
        const first_end = std.mem.indexOfScalar(u8, doc, '\n') orelse doc.len;
        var margin: usize = std.math.maxInt(usize);
        var i = first_end;
        while (i < doc.len) {
            assert(doc[i] == '\n');
            i += 1;
            const start = i;
            while (i < doc.len and doc[i] == ' ') i += 1;
            if (i < doc.len and doc[i] != '\n') margin = @min(margin, i - start);
            while (i < doc.len and doc[i] != '\n') i += 1;
        }
        if (margin == std.math.maxInt(usize)) margin = 0;
        var lead: usize = 0;
        while (lead < first_end and doc[lead] == ' ') lead += 1;
        if (lead == 0 and margin == 0) return doc;
        const out = try gpa.alloc(u8, doc.len);
        var n = first_end - lead;
        @memcpy(out[0..n], doc[lead..first_end]);
        i = first_end;
        while (i < doc.len) {
            out[n] = '\n';
            n += 1;
            i += 1;
            var skipped: usize = 0;
            while (skipped < margin and i < doc.len and doc[i] == ' ') : (skipped += 1) i += 1;
            const end = std.mem.indexOfScalarPos(u8, doc, i, '\n') orelse doc.len;
            @memcpy(out[n..][0 .. end - i], doc[i..end]);
            n += end - i;
            i = end;
        }
        assert(n <= doc.len);
        return out[0..n];
    }

    fn stmts(c: *Compiler, list: []*Stmt) Error!void {
        if (list.len != 0 and c.staticBlocks() > max_static_blocks) {
            return c.fail("too many statically nested blocks", list[0].line);
        }
        for (list) |s| try c.stmt(s);
    }

    /// The blocks around the current statement as CPython counts them: a named handler
    /// pushes one block, where this compiler keeps two.
    fn staticBlocks(c: *const Compiler) usize {
        var n: usize = 0;
        for (c.blocks.items) |b| {
            if (b != .handler_cleanup) n += 1;
        }
        assert(n <= c.blocks.items.len);
        return n;
    }

    fn stmt(c: *Compiler, s: *Stmt) Error!void {
        c.line = s.line;
        const start_depth = c.depth;
        switch (s.kind) {
            .expr => |e| {
                try c.expr(e);
                try c.op0(.pop_top);
            },
            .assign => |a| {
                if (try c.swapAssign(a.targets, a.value)) return;
                try c.expr(a.value);
                for (a.targets, 0..) |t, i| {
                    if (i + 1 < a.targets.len) try c.emit(.copy, 1);
                    try c.store(t);
                }
            },
            .aug_assign => |a| try c.augAssign(a.target, a.op, a.value),
            .ann_assign => |a| try c.annAssign(a),
            .type_alias => |t| {
                try c.loadConst(.none);
                try c.store(t.name);
            },
            .function => |f| try c.functionDef(@intFromPtr(s), f, s.line),
            .class => |cl| try c.classDef(s, cl),
            .@"return" => |v| try c.returnStmt(v, s.line),
            .delete => |list| for (list) |t| try c.delete(t),
            .pass => try c.passStmt(),
            .@"break" => try c.breakStmt(s.line),
            .@"continue" => try c.continueStmt(s.line),
            .@"if" => |i| try c.ifStmt(i.cond, i.body, i.else_body),
            .@"while" => |w| try c.whileStmt(w.cond, w.body, w.else_body),
            .@"for" => |f| {
                if (f.is_async) try c.asyncStmt("for", s.line);
                try c.forStmt(f);
            },
            .with => |w| {
                if (w.is_async) try c.asyncStmt("with", s.line);
                try c.withStmt(w.items, w.body, w.is_async, 0);
            },
            .raise => |r| {
                var n: u32 = 0;
                if (r.exc) |e| {
                    try c.expr(e);
                    n = 1;
                    if (r.cause) |cause| {
                        try c.expr(cause);
                        n = 2;
                    }
                }
                try c.emit(.raise, n);
            },
            .@"try" => |t| try c.tryStmt(t),
            .assert => |a| {
                const ok = try c.jumpIf(a.cond, true);
                try c.op0(.load_assertion_error);
                if (a.msg) |m| {
                    try c.expr(m);
                    try c.emit(.call, 1);
                }
                try c.emit(.raise, 1);
                for (ok.items) |at| c.patch(at);
            },
            .import => |names| try c.importStmt(names, try c.importFlags(s)),
            .import_from => |f| {
                if (s.lazy and f.module != null and std.mem.eql(u8, f.module.?, "__future__")) {
                    return c.fail("lazy from __future__ import is not allowed", s.line);
                }
                const flags = try c.importFlags(s);
                if (s.lazy and f.names.len == 1 and std.mem.eql(u8, f.names[0].name, "*")) {
                    return c.fail("lazy from ... import * is not allowed", s.line);
                }
                try c.importFrom(f.module, f.names, f.level, flags);
            },
            .global, .nonlocal => {},
            .match => |m| try c.matchStmt(m.subject, m.cases),
        }
        assert(c.depth == start_depth);
    }

    fn annAssign(c: *Compiler, a: anytype) Error!void {
        if (a.value) |v| {
            try c.expr(v);
            try c.store(a.target);
        }
        // A simple name's annotation belongs to the body's `__annotate__` (PEP 649).
        if (a.simple and a.target.kind == .name) {} else if (a.target.kind == .attribute and a.value == null) {
            try c.expr(a.target.kind.attribute.value);
            try c.op0(.pop_top);
        } else if (a.target.kind == .subscript and a.value == null) {
            try c.expr(a.target.kind.subscript.value);
            try c.op0(.pop_top);
            try c.expr(a.target.kind.subscript.index);
            try c.op0(.pop_top);
        }
    }

    fn augAssign(c: *Compiler, target: *Expr, op: ast.BinOp, value: *Expr) Error!void {
        const bop: u32 = @backingInt(binOp(op));
        switch (target.kind) {
            .name => |n| {
                try c.nameOp(n, .load);
                try c.expr(value);
                try c.emit(.inplace_op, bop);
                try c.nameOp(n, .store);
            },
            .attribute => |a| {
                try c.expr(a.value);
                try c.emit(.copy, 1);
                try c.emit(.load_attr, try c.nameIndex(try c.mangle(a.name)));
                try c.expr(value);
                try c.emit(.inplace_op, bop);
                try c.emit(.swap, 2);
                try c.emit(.store_attr, try c.nameIndex(try c.mangle(a.name)));
            },
            .subscript => |sub| {
                try c.expr(sub.value);
                try c.expr(sub.index);
                try c.emit(.copy, 2);
                try c.emit(.copy, 2);
                try c.op0(.binary_subscr);
                try c.expr(value);
                try c.emit(.inplace_op, bop);
                // Stack: container, index, result. store_subscr takes value, container, index.
                try c.emit(.swap, 3);
                try c.emit(.swap, 2);
                try c.op0(.store_subscr);
            },
            else => return c.fail("illegal expression for augmented assignment", target.line),
        }
    }

    fn binOp(op: ast.BinOp) code.BinOp {
        return switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .matmul => .matmul,
            .div => .truediv,
            .floordiv => .floordiv,
            .mod => .mod,
            .pow => .pow,
            .lshift => .lshift,
            .rshift => .rshift,
            .bitor => .@"or",
            .bitxor => .xor,
            .bitand => .@"and",
        };
    }

    /// Stores the sorted names that methods assign through `self` as `__static_attributes__`.
    fn staticAttributes(c: *Compiler, names: [][]const u8) Error!void {
        std.mem.sort([]const u8, names, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.less);
        const items = try c.gpa.alloc(Const, names.len);
        for (names, items) |n, *dest| dest.* = .{ .str = n };
        try c.loadConst(.{ .tuple = items });
        try c.nameOp("__static_attributes__", .store);
        assert(items.len == names.len);
    }

    /// Records `self.name = ...` in the enclosing class's `__static_attributes__`.
    fn noteStaticAttribute(c: *Compiler, value: *Expr, name: []const u8) Error!void {
        const list = c.static_attrs orelse return;
        if (value.kind != .name or !std.mem.eql(u8, value.kind.name, "self")) return;
        for (list.items) |seen| if (std.mem.eql(u8, seen, name)) return;
        try list.append(c.gpa, name);
        assert(list.items.len > 0);
    }

    fn store(c: *Compiler, t: *Expr) Error!void {
        switch (t.kind) {
            .name => |n| try c.nameOp(n, .store),
            .attribute => |a| {
                try c.noteStaticAttribute(a.value, a.name);
                try c.expr(a.value);
                try c.emit(.store_attr, try c.nameIndex(try c.mangle(a.name)));
            },
            .subscript => |s| {
                try c.expr(s.value);
                try c.expr(s.index);
                try c.op0(.store_subscr);
            },
            .tuple, .list => |items| try c.unpack(items, t.line),
            .starred => return c.fail("starred assignment target must be in a list or tuple", t.line),
            else => return c.fail("cannot assign to expression", t.line),
        }
    }

    /// Compiles `a, b = x, y` and `a, b, c = x, y, z` with the values on the stack and a
    /// `swap`, as CPython does, instead of building and unpacking a tuple. The values are
    /// all evaluated before the first store, as with the tuple. Returns false for any other
    /// assignment.
    fn swapAssign(c: *Compiler, targets: []*Expr, value: *Expr) Error!bool {
        if (targets.len != 1) return false;
        const names = switch (targets[0].kind) {
            .tuple, .list => |items| items,
            else => return false,
        };
        const values = switch (value.kind) {
            .tuple => |items| items,
            else => return false,
        };
        if (names.len != values.len or names.len < 2 or names.len > 3) return false;
        for (names) |t| if (t.kind == .starred) return false;
        for (values) |v| if (v.kind == .starred) return false;
        for (values) |v| try c.expr(v);
        try c.emit(.swap, @intCast(values.len));
        for (names) |t| try c.store(t);
        return true;
    }

    fn unpack(c: *Compiler, items: []*Expr, line: u32) Error!void {
        var star: ?usize = null;
        for (items, 0..) |item, i| {
            if (item.kind == .starred) {
                if (star != null) return c.fail("multiple starred expressions in assignment", line);
                star = i;
            }
        }
        if (star) |i| {
            const after = items.len - i - 1;
            if (i > 255 or after > 0xFFFFFF) return c.fail("too many expressions in star-unpacking assignment", line);
            try c.emit(.unpack_ex, @intCast(i | (after << 8)));
        } else try c.emit(.unpack_sequence, @intCast(items.len));
        for (items) |item| {
            try c.store(if (item.kind == .starred) item.kind.starred else item);
        }
    }

    fn delete(c: *Compiler, t: *Expr) Error!void {
        switch (t.kind) {
            .name => |n| try c.nameOp(n, .delete),
            .attribute => |a| {
                try c.expr(a.value);
                try c.emit(.delete_attr, try c.nameIndex(try c.mangle(a.name)));
            },
            .subscript => |s| {
                try c.expr(s.value);
                try c.expr(s.index);
                try c.op0(.delete_subscr);
            },
            .tuple, .list => |items| for (items) |item| try c.delete(item),
            else => return c.fail("cannot delete expression", t.line),
        }
    }

    fn ifStmt(c: *Compiler, cond: *Expr, then: []*Stmt, else_body: []*Stmt) Error!void {
        const skip = try c.jumpIf(cond, false);
        try c.stmts(then);
        if (else_body.len == 0) {
            for (skip.items) |at| c.patch(at);
            return;
        }
        const end = try c.jumpFrom(.jump);
        for (skip.items) |at| c.patch(at);
        try c.stmts(else_body);
        c.patch(end);
    }

    /// Emit a test of `cond` that jumps when its truth equals `when`, and return the jumps.
    fn jumpIf(c: *Compiler, cond: *Expr, when: bool) Error!std.ArrayList(u32) {
        var jumps: std.ArrayList(u32) = .empty;
        switch (cond.kind) {
            .unary => |u| if (u.op == .not) return c.jumpIf(u.operand, !when),
            .boolop => |b| {
                if (b.is_and != when) {
                    // `a and b` jumping on false: any false operand jumps.
                    for (b.values) |v| {
                        var inner = try c.jumpIf(v, when);
                        try jumps.appendSlice(c.gpa, inner.items);
                        inner.deinit(c.gpa);
                    }
                    return jumps;
                }
                // `a and b` jumping on true: all must be true.
                var fails: std.ArrayList(u32) = .empty;
                for (b.values[0 .. b.values.len - 1]) |v| {
                    const inner = try c.jumpIf(v, !when);
                    try fails.appendSlice(c.gpa, inner.items);
                }
                var last = try c.jumpIf(b.values[b.values.len - 1], when);
                try jumps.appendSlice(c.gpa, last.items);
                last.deinit(c.gpa);
                for (fails.items) |at| c.patch(at);
                return jumps;
            },
            else => {},
        }
        try c.expr(cond);
        try jumps.append(c.gpa, try c.jumpFrom(if (when) .pop_jump_if_true else .pop_jump_if_false));
        return jumps;
    }

    fn whileStmt(c: *Compiler, cond: *Expr, loop_body: []*Stmt, else_body: []*Stmt) Error!void {
        const start = c.here();
        const exits = try c.jumpIf(cond, false);
        try c.blocks.append(c.gpa, .{ .loop = .{ .start = start, .breaks = .empty, .is_for = false } });
        try c.stmts(loop_body);
        try c.emit(.jump, start);
        var block = c.blocks.pop().?;
        for (exits.items) |at| c.patch(at);
        try c.stmts(else_body);
        for (block.loop.breaks.items) |at| c.patch(at);
        block.loop.breaks.deinit(c.gpa);
    }

    fn forStmt(c: *Compiler, f: anytype) Error!void {
        try c.expr(f.iter);
        if (f.is_async) return c.asyncFor(f);
        try c.op0(.get_iter);
        const start = c.here();
        const exit = try c.jumpFrom(.for_iter);
        try c.store(f.target);
        try c.blocks.append(c.gpa, .{ .loop = .{ .start = start, .breaks = .empty, .is_for = true } });
        try c.stmts(f.body);
        try c.emit(.jump, start);
        var block = c.blocks.pop().?;
        c.patch(exit);
        c.depth -= 1;
        try c.stmts(f.else_body);
        for (block.loop.breaks.items) |at| c.patch(at);
        block.loop.breaks.deinit(c.gpa);
    }

    fn asyncFor(c: *Compiler, f: anytype) Error!void {
        try c.op0(.get_aiter);
        const start = c.here();
        // try: target = await anext(it) except StopAsyncIteration: break
        const handler = try c.jumpFrom(.setup_finally);
        try c.op0(.get_anext);
        try c.awaitTop();
        try c.op0(.pop_block);
        try c.store(f.target);
        try c.blocks.append(c.gpa, .{ .loop = .{ .start = start, .breaks = .empty, .is_for = true } });
        try c.stmts(f.body);
        try c.emit(.jump, start);
        var block = c.blocks.pop().?;
        const base = c.depth - 1;
        c.patch(handler);
        // Stack: iterator, exception.
        c.depth = base + 2;
        try c.op0(.push_exc_info);
        try c.emit(.load_global, try c.nameIndex("StopAsyncIteration"));
        try c.op0(.check_exc_match);
        const other = try c.jumpFrom(.pop_jump_if_false);
        try c.op0(.pop_top);
        try c.op0(.pop_except);
        try c.op0(.pop_top);
        try c.stmts(f.else_body);
        const done = try c.jumpFrom(.jump);
        c.patch(other);
        c.depth = base + 3;
        try c.op0(.reraise);
        c.depth = base;
        c.patch(done);
        for (block.loop.breaks.items) |at| c.patch(at);
        block.loop.breaks.deinit(c.gpa);
    }

    /// Yield the top value. An async generator wraps it, so its `asend` tells the value apart
    /// from the yields of an `await` inside it.
    fn yieldTop(c: *Compiler) Error!void {
        if (c.unit.flags & code.flags.async_generator != 0) try c.op0(.async_gen_wrap);
        try c.op0(.yield_value);
    }

    fn awaitTop(c: *Compiler) Error!void {
        try c.op0(.get_awaitable);
        try c.loadConst(.none);
        const loop = c.here();
        const exit = try c.jumpFrom(.send);
        try c.op0(.yield_value);
        try c.emit(.jump, loop);
        c.patch(exit);
        c.depth -= 1;
    }

    // Run the cleanup of every block between here and the innermost loop (or the function's
    // top for `return`), innermost first. `preserve` keeps a return value on top.
    fn unwind(c: *Compiler, to_loop: bool, preserve: bool) Error!?usize {
        var i = c.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = c.blocks.items[i];
            switch (b) {
                .loop => |l| {
                    if (to_loop) return i;
                    if (l.is_for) {
                        if (preserve) try c.emit(.swap, 2);
                        try c.op0(.pop_top);
                    }
                },
                .finally_try => |final| {
                    try c.op0(.pop_block);
                    // The finally body runs with the blocks outside it.
                    const saved = c.blocks.items[i..];
                    const copy = try c.gpa.dupe(Block, saved);
                    c.blocks.items.len = i;
                    if (preserve) try c.blocks.append(c.gpa, .pop_value);
                    try c.stmts(final);
                    if (preserve) _ = c.blocks.pop();
                    try c.blocks.appendSlice(c.gpa, copy);
                },
                .handler => {
                    if (preserve) try c.emit(.swap, 2);
                    try c.op0(.pop_except);
                },
                .finally_end => {
                    if (preserve) try c.emit(.swap, 2);
                    try c.op0(.pop_top);
                    if (preserve) try c.emit(.swap, 2);
                    try c.op0(.pop_except);
                },
                .handler_cleanup => |name| {
                    try c.op0(.pop_block);
                    if (name) |n| {
                        try c.loadConst(.none);
                        try c.nameOp(n, .store);
                        try c.nameOp(n, .delete);
                    }
                },
                .with => |is_async| {
                    try c.op0(.pop_block);
                    if (preserve) try c.emit(.swap, 2);
                    // An `async with` left by break, continue or return awaits `__aexit__`.
                    if (is_async) try c.withExitAsync() else try c.op0(.with_exit);
                },
                .setup => try c.op0(.pop_block),
                .star_handler => return c.fail(
                    "'break', 'continue' and 'return' cannot appear in an except* block",
                    c.line,
                ),
                .pop_value => {
                    if (preserve) try c.emit(.swap, 2);
                    try c.op0(.pop_top);
                },
            }
        }
        if (to_loop) return null;
        return null;
    }

    fn returnStmt(c: *Compiler, value: ?*Expr, line: u32) Error!void {
        if (c.scope.kind != .function and c.scope.kind != .comprehension) return c.fail("'return' outside function", line);
        if (value) |v| {
            if (c.scope.generator and c.scope.coroutine and c.unit.flags & code.flags.async_generator != 0)
                return c.fail("'return' with value in async generator", line);
            try c.expr(v);
        } else try c.loadConst(.none);
        const depth = c.depth;
        _ = try c.unwind(false, true);
        try c.op0(.return_value);
        c.depth = depth - 1;
    }

    fn breakStmt(c: *Compiler, line: u32) Error!void {
        const depth = c.depth;
        defer c.depth = depth;
        const index = try c.unwind(true, false) orelse return c.fail("'break' outside loop", line);
        const loop = &c.blocks.items[index].loop;
        if (loop.is_for) try c.op0(.pop_top);
        try loop.breaks.append(c.gpa, try c.jumpFrom(.jump));
    }

    fn continueStmt(c: *Compiler, line: u32) Error!void {
        const depth = c.depth;
        defer c.depth = depth;
        const index = try c.unwind(true, false) orelse return c.fail("'continue' not properly in loop", line);
        try c.emit(.jump, c.blocks.items[index].loop.start);
    }

    fn tryStmt(c: *Compiler, t: anytype) Error!void {
        c.in_try += 1;
        defer c.in_try -= 1;
        if (t.final.len != 0) return c.tryFinally(t);
        return c.tryExcept(t.body, t.handlers, t.else_body, t.star);
    }

    fn tryFinally(c: *Compiler, t: anytype) Error!void {
        const handler = try c.jumpFrom(.setup_finally);
        try c.blocks.append(c.gpa, .{ .finally_try = t.final });
        if (t.handlers.len != 0) {
            try c.tryExcept(t.body, t.handlers, t.else_body, t.star);
        } else try c.stmts(t.body);
        _ = c.blocks.pop();
        try c.op0(.pop_block);
        try c.stmts(t.final);
        const base = c.depth;
        const end = try c.jumpFrom(.jump);
        c.patch(handler);
        c.depth = base + 1;
        try c.op0(.push_exc_info);
        try c.blocks.append(c.gpa, .finally_end);
        try c.stmts(t.final);
        _ = c.blocks.pop();
        try c.op0(.reraise);
        c.depth = base;
        c.patch(end);
    }

    fn tryExcept(c: *Compiler, try_body: []*Stmt, handlers: []ast.Handler, else_body: []*Stmt, star: bool) Error!void {
        if (star) return c.tryExceptStar(try_body, handlers, else_body);
        const handler = try c.jumpFrom(.setup_finally);
        try c.blocks.append(c.gpa, .setup);
        try c.stmts(try_body);
        _ = c.blocks.pop();
        try c.op0(.pop_block);
        try c.stmts(else_body);
        const base = c.depth;
        const end = try c.jumpFrom(.jump);
        c.patch(handler);
        c.depth = base + 1;
        try c.op0(.push_exc_info);
        var ends: std.ArrayList(u32) = .empty;
        for (handlers, 0..) |h, i| {
            c.line = h.line;
            var next: ?u32 = null;
            if (h.type) |ty| {
                try c.expr(ty);
                try c.op0(.check_exc_match);
                next = try c.jumpFrom(.pop_jump_if_false);
            } else if (i + 1 != handlers.len) {
                return c.fail("default 'except:' must be last", h.line);
            }
            if (h.name) |n| {
                try c.nameOp(n, .store);
                const cleanup = try c.jumpFrom(.setup_finally);
                try c.blocks.append(c.gpa, .{ .handler = true });
                try c.blocks.append(c.gpa, .{ .handler_cleanup = n });
                try c.stmts(h.body);
                _ = c.blocks.pop();
                _ = c.blocks.pop();
                try c.op0(.pop_block);
                try c.loadConst(.none);
                try c.nameOp(n, .store);
                try c.nameOp(n, .delete);
                try c.op0(.pop_except);
                try ends.append(c.gpa, try c.jumpFrom(.jump));
                // An exception inside the handler deletes the name, then propagates.
                c.patch(cleanup);
                c.depth = base + 2;
                try c.loadConst(.none);
                try c.nameOp(n, .store);
                try c.nameOp(n, .delete);
                try c.op0(.reraise);
                c.depth = base + 2;
            } else {
                try c.op0(.pop_top);
                try c.blocks.append(c.gpa, .{ .handler = false });
                try c.stmts(h.body);
                _ = c.blocks.pop();
                try c.op0(.pop_except);
                try ends.append(c.gpa, try c.jumpFrom(.jump));
                c.depth = base + 2;
            }
            if (next) |at| c.patch(at);
        }
        try c.op0(.reraise);
        c.depth = base;
        for (ends.items) |at| c.patch(at);
        c.patch(end);
    }

    /// `try` with `except*` clauses, as CPython compiles it. The stack under the handlers holds
    /// the saved exception, the caught one, a list of what the handlers raised and the rest no
    /// clause matched yet. Each clause splits the rest, and its body runs with the match as
    /// the handled exception. The block then raises again what joins the raised list and the
    /// final rest, or nothing.
    fn tryExceptStar(c: *Compiler, try_body: []*Stmt, handlers: []ast.Handler, else_body: []*Stmt) Error!void {
        assert(handlers.len > 0);
        const handler = try c.jumpFrom(.setup_finally);
        try c.blocks.append(c.gpa, .setup);
        try c.stmts(try_body);
        _ = c.blocks.pop();
        try c.op0(.pop_block);
        try c.stmts(else_body);
        const base = c.depth;
        const end = try c.jumpFrom(.jump);
        c.patch(handler);
        c.depth = base + 1;
        try c.op0(.push_exc_info);
        try c.emit(.copy, 1);
        try c.emit(.build_list, 0);
        try c.emit(.swap, 2);
        for (handlers) |h| try c.starHandler(h, base + 4);
        assert(c.depth == base + 4);
        // The rest joins the raised list, and the join replaces the caught exception.
        try c.emit(.list_append, 1);
        try c.emit(.check_eg_match, 1);
        try c.emit(.copy, 1);
        const raise_it = try c.jumpFrom(.pop_jump_if_not_none);
        try c.op0(.pop_top);
        try c.op0(.pop_except);
        const out = try c.jumpFrom(.jump);
        c.patch(raise_it);
        c.depth = base + 2;
        try c.emit(.swap, 2);
        try c.op0(.pop_except);
        try c.op0(.reraise);
        c.depth = base;
        c.patch(out);
        c.patch(end);
    }

    /// One `except*` clause over the rest at depth `level`. A body that raises appends its
    /// exception to the raised list three places below the exception, and the next clause
    /// goes on with the rest.
    fn starHandler(c: *Compiler, h: ast.Handler, level: i32) Error!void {
        assert(c.depth == level);
        c.line = h.line;
        const ty = h.type orelse return c.fail("expected one or more exception types", h.line);
        try c.expr(ty);
        try c.emit(.check_eg_match, 0);
        try c.emit(.unpack_sequence, 2);
        try c.emit(.copy, 1);
        const no_match = try c.jumpFrom(.pop_jump_if_none);
        try c.op0(.push_exc_info);
        if (h.name) |n| try c.nameOp(n, .store) else try c.op0(.pop_top);
        const cleanup = try c.jumpFrom(.setup_finally);
        try c.blocks.append(c.gpa, .{ .star_handler = h.name });
        try c.stmts(h.body);
        _ = c.blocks.pop();
        try c.op0(.pop_block);
        if (h.name) |n| try c.clearName(n);
        try c.op0(.pop_except);
        const done = try c.jumpFrom(.jump);
        c.patch(cleanup);
        c.depth = level + 2;
        if (h.name) |n| try c.clearName(n);
        try c.emit(.list_append, 3);
        try c.op0(.pop_except);
        const raised = try c.jumpFrom(.jump);
        c.patch(no_match);
        c.depth = level + 1;
        try c.op0(.pop_top);
        c.patch(done);
        c.patch(raised);
        assert(c.depth == level);
    }

    /// Unbind a handler's `as` name, as the end of its block does.
    fn clearName(c: *Compiler, name: []const u8) Error!void {
        try c.loadConst(.none);
        try c.nameOp(name, .store);
        try c.nameOp(name, .delete);
    }

    fn withStmt(c: *Compiler, items: []ast.WithItem, with_body: []*Stmt, is_async: bool, index: usize) Error!void {
        const item = items[index];
        try c.expr(item.context);
        if (is_async) {
            try c.op0(.before_async_with);
            try c.awaitTop();
        } else try c.op0(.before_with);
        if (item.vars) |v| try c.store(v) else try c.op0(.pop_top);
        const handler = try c.jumpFrom(.setup_finally);
        try c.blocks.append(c.gpa, .{ .with = is_async });
        if (index + 1 < items.len) {
            try c.withStmt(items, with_body, is_async, index + 1);
        } else try c.stmts(with_body);
        _ = c.blocks.pop();
        try c.op0(.pop_block);
        if (is_async) {
            try c.withExitAsync();
        } else try c.op0(.with_exit);
        const base = c.depth;
        const end = try c.jumpFrom(.jump);
        c.patch(handler);
        // Stack: exit, exception.
        c.depth = base + 2;
        try c.op0(.push_exc_info);
        try c.emit(.copy, 3);
        try c.emit(.exc_args, 2);
        try c.emit(.call, 3);
        if (is_async) try c.awaitTop();
        const suppress = try c.jumpFrom(.pop_jump_if_true);
        try c.op0(.reraise);
        c.depth = base + 3;
        c.patch(suppress);
        try c.op0(.pop_top);
        try c.op0(.pop_except);
        try c.op0(.pop_top);
        c.patch(end);
    }

    fn withExitAsync(c: *Compiler) Error!void {
        try c.loadConst(.none);
        try c.loadConst(.none);
        try c.loadConst(.none);
        try c.emit(.call, 3);
        try c.awaitTop();
        try c.op0(.pop_top);
    }

    /// The flags of an import statement's `import_name`: an explicit `lazy` import, or one at
    /// module level outside a `try`, which `sys.set_lazy_imports("all")` and
    /// `__lazy_modules__` may make lazy (PEP 810).
    fn importFlags(c: *Compiler, s: *const Stmt) Error!u32 {
        const at_module = c.scope.kind == .module;
        if (s.lazy) {
            const from = s.kind == .import_from;
            if (c.scope.kind == .class) return c.fail(if (from)
                "lazy from ... import not allowed inside classes"
            else
                "lazy import not allowed inside classes", s.line);
            if (!at_module) return c.fail(if (from)
                "lazy from ... import not allowed inside functions"
            else
                "lazy import not allowed inside functions", s.line);
            if (c.in_try > 0) return c.fail(if (from)
                "lazy from ... import not allowed inside try/except blocks"
            else
                "lazy import not allowed inside try/except blocks", s.line);
            return code.import_lazy;
        }
        return if (at_module and c.in_try == 0) code.import_eligible else 0;
    }

    fn importStmt(c: *Compiler, names: []ast.Alias, flags: u32) Error!void {
        for (names) |alias| {
            try c.loadConst(.{ .int = "0" });
            try c.loadConst(.none);
            try c.emit(.import_name, try c.nameIndex(alias.name) | flags);
            if (alias.asname) |as| {
                var rest = alias.name;
                while (std.mem.indexOfScalar(u8, rest, '.')) |dot| {
                    rest = rest[dot + 1 ..];
                    const next_dot = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
                    try c.emit(.import_from, try c.nameIndex(rest[0..next_dot]));
                    try c.emit(.swap, 2);
                    try c.op0(.pop_top);
                }
                try c.nameOp(as, .store);
            } else {
                const dot = std.mem.indexOfScalar(u8, alias.name, '.') orelse alias.name.len;
                try c.nameOp(alias.name[0..dot], .store);
            }
        }
    }

    fn importFrom(c: *Compiler, module_name: ?[]const u8, names: []ast.Alias, level: u32, flags: u32) Error!void {
        var digits: [12]u8 = undefined;
        const level_text = std.fmt.bufPrint(&digits, "{d}", .{level}) catch unreachable;
        try c.loadConst(.{ .int = try c.gpa.dupe(u8, level_text) });
        const list = try c.gpa.alloc(Const, names.len);
        for (names, list) |alias, *dest| dest.* = .{ .str = alias.name };
        try c.loadConst(.{ .tuple = list });
        const star = names.len == 1 and std.mem.eql(u8, names[0].name, "*");
        // A star import binds every name now, so it stays eager.
        try c.emit(.import_name, try c.nameIndex(module_name orelse "") | if (star) 0 else flags);
        if (star) {
            try c.op0(.import_star);
            return;
        }
        for (names) |alias| {
            try c.emit(.import_from, try c.nameIndex(alias.name));
            try c.nameOp(alias.asname orelse alias.name, .store);
        }
        try c.op0(.pop_top);
    }

    fn decorators(c: *Compiler, list: []*Expr) Error!void {
        for (list) |d| try c.expr(d);
    }

    fn applyDecorators(c: *Compiler, count: usize) Error!void {
        for (0..count) |_| try c.emit(.call, 1);
    }

    fn functionDef(c: *Compiler, key: usize, f: Stmt.Function, line: u32) Error!void {
        try c.decorators(f.decorators);
        const scope = c.table.lookup(key);
        try c.makeFunction(scope, f.args, f.body, null, f.name, f.returns, line, f.is_async);
        // The decorators sit below the function, so each call wraps the result.
        if (f.decorators.len > 0) {
            for (0..f.decorators.len) |_| try c.emit(.call, 1);
        }
        try c.nameOp(f.name, .store);
    }

    fn qualify(c: *Compiler, name: []const u8) Error![]const u8 {
        if (c.scope.kind == .module) return name;
        // A name the enclosing scope declares `global` qualifies as a module-level name.
        if (c.scope.binding(try c.mangle(name)) == .global_explicit) return name;
        // An annotation scope adds nothing to the qualified names inside it (PEP 695).
        if (std.mem.lastIndexOf(u8, c.qualname, typeparams.scope_prefix)) |at| {
            const last = std.mem.indexOfScalar(u8, c.qualname[at..], '.') == null;
            if (last and c.scope.kind != .class) {
                return std.mem.concat(c.gpa, u8, &.{ c.qualname[0..at], name });
            }
        }
        if (c.scope.kind == .class) return std.mem.concat(c.gpa, u8, &.{ c.qualname, ".", name });
        return std.mem.concat(c.gpa, u8, &.{ c.qualname, ".<locals>.", name });
    }

    /// Compile a function body in a fresh compiler and push the function object.
    fn makeFunction(
        c: *Compiler,
        scope: *Scope,
        args: *ast.Arguments,
        fbody: []*Stmt,
        lambda_body: ?*Expr,
        name: []const u8,
        returns: ?*Expr,
        line: u32,
        is_async: bool,
    ) Error!void {
        var flag: u32 = 0;
        if (args.defaults.len > 0) {
            // Constant defaults load as one tuple, as CPython folds them.
            if (try c.constTuple(args.defaults)) |k| try c.loadConst(k) else {
                for (args.defaults) |d| try c.expr(d);
                try c.emit(.build_tuple, @intCast(args.defaults.len));
            }
            flag |= 1;
        }
        var kwcount: u32 = 0;
        for (args.kwonly, args.kw_defaults) |a, d| if (d) |e| {
            try c.loadConst(.{ .str = try c.mangle(a.name) });
            try c.expr(e);
            kwcount += 1;
        };
        if (kwcount > 0) {
            try c.emit(.build_map, kwcount);
            flag |= 2;
        }
        if (try c.annotations(scope, args, returns, line)) flag |= 4;
        const unit = try c.gpa.create(Unit);
        const qualname = try c.qualify(name);
        unit.* = .{ .name = name, .qualname = qualname, .first_line = line };
        unit.argcount = @intCast(args.posonly.len + args.args.len);
        unit.posonly = @intCast(args.posonly.len);
        unit.kwonly = @intCast(args.kwonly.len);
        unit.flags = code.flags.optimized | code.flags.newlocals;
        if (args.vararg != null) unit.flags |= code.flags.varargs;
        if (args.kwarg != null) unit.flags |= code.flags.varkeywords;
        if (scope.generator) unit.flags |= code.flags.generator;
        if (is_async) unit.flags |= if (scope.generator) code.flags.async_generator else code.flags.coroutine;
        if (is_async and scope.generator) unit.flags &= ~code.flags.generator;
        var sub: Compiler = .{
            .gpa = c.gpa,
            .table = c.table,
            .scope = scope,
            .unit = unit,
            .failure = c.failure,
            .qualname = qualname,
            .in_class_name = c.in_class_name,
            .static_attrs = c.class_attrs orelse c.static_attrs,
            .line = line,
        };
        try sub.prologue();
        if (lambda_body) |e| {
            try sub.expr(e);
            if (scope.generator) {
                try sub.op0(.pop_top);
                try sub.loadConst(.none);
            }
            try sub.op0(.return_value);
        } else {
            if (fbody.len > 0) if (docString(fbody[0])) |doc| {
                _ = try sub.constIndex(.{ .str = try cleanDoc(c.gpa, doc) });
                unit.flags |= code.flags.has_docstring;
            };
            try sub.stmts(fbody);
            const exit = sub.here();
            try sub.loadConst(.none);
            try sub.op0(.return_value);
            try sub.splitExits(exit);
        }
        try sub.finish(unit);
        try c.closure(scope, unit, flag);
    }

    fn closure(c: *Compiler, scope: *Scope, unit: *Unit, base_flag: u32) Error!void {
        var flag = base_flag;
        if (scope.freevars.items.len > 0) {
            for (scope.freevars.items) |name| {
                const index = c.scope.derefIndex(name) orelse return c.fail("internal: missing closure cell", unit.first_line);
                try c.emit(.load_closure, index);
            }
            try c.emit(.build_tuple, @intCast(scope.freevars.items.len));
            flag |= 8;
        }
        try c.loadConst(.{ .code = unit });
        try c.emit(.make_function, flag);
    }

    /// Push the function's `__annotate__` (PEP 649), which builds the annotations dict when
    /// read, and return whether there is one.
    fn annotations(c: *Compiler, fscope: *Scope, args: *ast.Arguments, returns: ?*Expr, line: u32) Error!bool {
        const scope = fscope.annotate orelse return false;
        const unit = try c.gpa.create(Unit);
        const qualname = try c.qualify("__annotate__");
        unit.* = .{ .name = "__annotate__", .qualname = qualname, .first_line = line };
        unit.argcount = 1;
        unit.flags = code.flags.optimized | code.flags.newlocals;
        var sub: Compiler = .{
            .gpa = c.gpa,
            .table = c.table,
            .scope = scope,
            .unit = unit,
            .failure = c.failure,
            .qualname = qualname,
            .in_class_name = c.in_class_name,
            .static_attrs = c.class_attrs orelse c.static_attrs,
            .line = line,
        };
        try sub.prologue();
        _ = try sub.constIndex(.none);
        // Formats past VALUE_WITH_FAKE_GLOBALS are for `annotationlib` to emulate.
        try sub.nameOp("format", .load);
        try sub.loadConst(.{ .int = "2" });
        try sub.emit(.compare_op, @backingInt(code.CmpOp.gt));
        const ok = try sub.jumpFrom(.pop_jump_if_false);
        try sub.nameOp("NotImplementedError", .load);
        try sub.emit(.raise, 1);
        sub.patch(ok);
        // Parameters in declaration order: positional, `*args`, keyword-only, `**kwargs`.
        var count: u32 = 0;
        const vararg: []ast.Arg = if (args.vararg) |*v| @as(*[1]ast.Arg, v)[0..] else &.{};
        const kwarg: []ast.Arg = if (args.kwarg) |*v| @as(*[1]ast.Arg, v)[0..] else &.{};
        const groups = [_][]ast.Arg{ args.posonly, args.args, vararg, args.kwonly, kwarg };
        for (groups) |group| for (group) |a| if (a.annotation) |e| {
            try sub.loadConst(.{ .str = try c.mangle(a.name) });
            try sub.expr(e);
            count += 1;
        };
        if (returns) |r| {
            try sub.loadConst(.{ .str = "return" });
            try sub.expr(r);
            count += 1;
        }
        assert(count > 0);
        try sub.emit(.build_map, count);
        try sub.op0(.return_value);
        try sub.finish(unit);
        try c.closure(scope, unit, 0);
        return true;
    }

    fn classDef(c: *Compiler, s: *Stmt, cl: anytype) Error!void {
        try c.decorators(cl.decorators);
        const scope = c.table.lookup(@intFromPtr(s));
        try c.op0(.load_build_class);
        const unit = try c.gpa.create(Unit);
        const qualname = try c.qualify(cl.name);
        unit.* = .{ .name = cl.name, .qualname = qualname, .first_line = s.line, .flags = code.flags.class_body };
        const attrs = try c.gpa.create(std.ArrayList([]const u8));
        attrs.* = .empty;
        var sub: Compiler = .{
            .gpa = c.gpa,
            .table = c.table,
            .scope = scope,
            .unit = unit,
            .failure = c.failure,
            .qualname = qualname,
            .in_class_name = cl.name,
            .line = s.line,
            .static_attrs = c.class_attrs orelse c.static_attrs,
            .class_attrs = attrs,
        };
        try sub.prologue();
        try sub.nameOp("__name__", .load);
        try sub.nameOp("__module__", .store);
        try sub.loadConst(.{ .str = qualname });
        try sub.nameOp("__qualname__", .store);
        try sub.loadConst(.{ .int = try c.gpa.print("{d}", .{s.line}) });
        try sub.nameOp("__firstlineno__", .store);
        if (scope.classdict_cell) try sub.emit(.store_classdict, scope.derefIndex("__classdict__").?);
        try sub.bodyAnnotate(cl.body, "__annotate_func__", s.line);
        try sub.body(cl.body, true);
        // The epilogue follows each exit, so its return reports the line that ran last.
        const exit = sub.here();
        try sub.staticAttributes(attrs.items);
        if (scope.class_cell) {
            try sub.emit(.load_closure, scope.derefIndex("__class__").?);
            try sub.emit(.copy, 1);
            try sub.nameOp("__classcell__", .store);
        } else try sub.loadConst(.none);
        try sub.op0(.return_value);
        try sub.splitExits(exit);
        try sub.finish(unit);
        try c.closure(scope, unit, 0);
        try c.loadConst(.{ .str = cl.name });
        try c.callArgs(cl.bases, cl.keywords, 2);
        try c.op0(.setup_class);
        for (0..cl.decorators.len) |_| try c.emit(.call, 1);
        try c.nameOp(cl.name, .store);
    }

    fn matchStmt(c: *Compiler, subject: *Expr, cases: []ast.Case) Error!void {
        if (try patcheck.cases(c.gpa, cases)) |problem| return c.fail(problem.message, problem.line);
        try c.expr(subject);
        var ends: std.ArrayList(u32) = .empty;
        for (cases, 0..) |case, i| {
            c.line = case.pattern.line;
            const last = i + 1 == cases.len;
            if (!last) try c.emit(.copy, 1);
            var fails: std.ArrayList(u32) = .empty;
            try c.pattern(case.pattern, &fails);
            if (case.guard) |g| {
                const guard_fails = try c.jumpIf(g, false);
                try fails.appendSlice(c.gpa, guard_fails.items);
            }
            if (!last) try c.op0(.pop_top);
            const base = c.depth;
            try c.stmts(case.body);
            try ends.append(c.gpa, try c.jumpFrom(.jump));
            // A failed pattern consumed its copy and leaves the subject for the next case.
            c.depth = if (last) base else base + 1;
            for (fails.items) |at| c.patch(at);
        }
        for (ends.items) |at| c.patch(at);
    }

    // Match the top against `p`. On success the top is consumed. On failure the code jumps to a
    // `fails` target with the top consumed as well, so both paths leave the stack below it.
    fn pattern(c: *Compiler, p: *ast.Pattern, fails: *std.ArrayList(u32)) Error!void {
        switch (p.kind) {
            .capture => |n| if (n) |name| try c.nameOp(name, .store) else try c.op0(.pop_top),
            .value => |e| {
                try c.expr(e);
                try c.emit(.compare_op, @backingInt(code.CmpOp.eq));
                try fails.append(c.gpa, try c.jumpFrom(.pop_jump_if_false));
            },
            .singleton => |k| {
                try c.loadConst(switch (k) {
                    .none => .none,
                    .true => .true,
                    else => .false,
                });
                try c.emit(.is_op, 0);
                try fails.append(c.gpa, try c.jumpFrom(.pop_jump_if_false));
            },
            .as => |a| {
                if (a.pattern) |inner| {
                    try c.emit(.copy, 1);
                    try c.patternKeep(inner, fails);
                }
                if (a.name) |n| try c.nameOp(n, .store) else try c.op0(.pop_top);
            },
            .alternatives => |alts| try c.patternOr(alts, fails),
            .sequence => |items| try c.patternSequence(items, fails),
            .mapping => |m| try c.patternMapping(m, fails),
            .class => |k| try c.patternClass(k, fails),
            .star => return c.fail("can't use starred name here", p.line),
        }
    }

    // Like `pattern`, but a failure leaves one extra item: the caller's subject copy.
    fn patternKeep(c: *Compiler, p: *ast.Pattern, fails: *std.ArrayList(u32)) Error!void {
        var inner: std.ArrayList(u32) = .empty;
        try c.pattern(p, &inner);
        if (inner.items.len == 0) return;
        const ok = try c.jumpFrom(.jump);
        for (inner.items) |at| c.patch(at);
        try c.op0(.pop_top);
        try fails.append(c.gpa, try c.jumpFrom(.jump));
        c.depth += 1;
        c.patch(ok);
    }

    fn patternOr(c: *Compiler, alts: []*ast.Pattern, fails: *std.ArrayList(u32)) Error!void {
        var oks: std.ArrayList(u32) = .empty;
        for (alts, 0..) |alt, i| {
            const last = i + 1 == alts.len;
            if (!last) try c.emit(.copy, 1);
            var inner: std.ArrayList(u32) = .empty;
            try c.pattern(alt, &inner);
            if (!last) {
                try c.op0(.pop_top);
                try oks.append(c.gpa, try c.jumpFrom(.jump));
                // A failed alternative leaves the subject copy for the next one.
                c.depth += 1;
                for (inner.items) |at| c.patch(at);
            } else try fails.appendSlice(c.gpa, inner.items);
        }
        for (oks.items) |at| c.patch(at);
    }

    fn patternSequence(c: *Compiler, items: []*ast.Pattern, fails: *std.ArrayList(u32)) Error!void {
        var star: ?usize = null;
        for (items, 0..) |item, i| if (item.kind == .star) {
            star = i;
        };
        try c.op0(.match_sequence);
        try c.failKeeping(fails);
        try c.op0(.get_len);
        try c.loadConst(.{ .int = try c.gpa.print("{d}", .{items.len - @intFromBool(star != null)}) });
        try c.emit(.compare_op, @backingInt(if (star != null) code.CmpOp.ge else code.CmpOp.eq));
        try c.failKeeping(fails);
        if (star) |i| {
            try c.emit(.unpack_ex, @intCast(i | ((items.len - i - 1) << 8)));
        } else try c.emit(.unpack_sequence, @intCast(items.len));
        for (items, 0..) |item, i| {
            const remaining: u32 = @intCast(items.len - i - 1);
            if (item.kind == .star) {
                if (item.kind.star) |n| try c.nameOp(n, .store) else try c.op0(.pop_top);
                continue;
            }
            var inner: std.ArrayList(u32) = .empty;
            try c.pattern(item, &inner);
            if (inner.items.len == 0) continue;
            const ok = try c.jumpFrom(.jump);
            for (inner.items) |at| c.patch(at);
            for (0..remaining) |_| try c.op0(.pop_top);
            try fails.append(c.gpa, try c.jumpFrom(.jump));
            c.depth += @intCast(remaining);
            c.patch(ok);
        }
    }

    // Jump to a failure when the bool on top is false, consuming the subject below it.
    fn failKeeping(c: *Compiler, fails: *std.ArrayList(u32)) Error!void {
        const ok = try c.jumpFrom(.pop_jump_if_true);
        try c.op0(.pop_top);
        try fails.append(c.gpa, try c.jumpFrom(.jump));
        c.depth += 1;
        c.patch(ok);
    }

    fn patternMapping(c: *Compiler, m: anytype, fails: *std.ArrayList(u32)) Error!void {
        try c.op0(.match_mapping);
        try c.failKeeping(fails);
        for (m.keys) |k| try c.expr(k);
        try c.emit(.build_tuple, @intCast(m.keys.len));
        try c.op0(.match_keys);
        // Stack: subject, keys, values or None. The jump pops its test, so it tests a copy.
        try c.emit(.copy, 1);
        const ok = try c.jumpFrom(.pop_jump_if_not_none);
        try c.op0(.pop_top);
        try c.op0(.pop_top);
        try c.op0(.pop_top);
        try fails.append(c.gpa, try c.jumpFrom(.jump));
        c.depth += 3;
        c.patch(ok);
        try c.emit(.unpack_sequence, @intCast(m.keys.len));
        for (m.patterns, 0..) |item, i| {
            const remaining: u32 = @intCast(m.patterns.len - i - 1);
            var inner: std.ArrayList(u32) = .empty;
            try c.pattern(item, &inner);
            if (inner.items.len == 0) continue;
            const pass = try c.jumpFrom(.jump);
            for (inner.items) |at| c.patch(at);
            for (0..remaining + 2) |_| try c.op0(.pop_top);
            try fails.append(c.gpa, try c.jumpFrom(.jump));
            c.depth += @intCast(remaining + 2);
            c.patch(pass);
        }
        // Stack: subject, keys.
        if (m.rest) |rest| {
            // The rest is a copy of the subject without the matched keys, as CPython builds it.
            try c.emit(.build_map, 0);
            try c.emit(.swap, 3);
            try c.emit(.dict_update, 2);
            var left: u32 = @intCast(m.keys.len);
            try c.emit(.unpack_sequence, left);
            while (left > 0) : (left -= 1) {
                try c.emit(.copy, 1 + left);
                try c.emit(.swap, 2);
                try c.op0(.delete_subscr);
            }
            try c.nameOp(rest, .store);
        } else {
            try c.op0(.pop_top);
            try c.op0(.pop_top);
        }
    }

    fn patternClass(c: *Compiler, k: anytype, fails: *std.ArrayList(u32)) Error!void {
        try c.expr(k.cls);
        const names = try c.gpa.alloc(Const, k.names.len);
        for (k.names, names) |n, *dest| dest.* = .{ .str = n };
        try c.loadConst(.{ .tuple = names });
        try c.emit(.match_class, @intCast(k.patterns.len));
        // Stack: tuple of attributes or None. The jump pops its test, so it tests a copy.
        try c.emit(.copy, 1);
        const ok = try c.jumpFrom(.pop_jump_if_not_none);
        try c.op0(.pop_top);
        try fails.append(c.gpa, try c.jumpFrom(.jump));
        c.depth += 1;
        c.patch(ok);
        const total = k.patterns.len + k.kw_patterns.len;
        try c.emit(.unpack_sequence, @intCast(total));
        var i: usize = 0;
        for ([_][]*ast.Pattern{ k.patterns, k.kw_patterns }) |group| for (group) |item| {
            const remaining: u32 = @intCast(total - i - 1);
            i += 1;
            var inner: std.ArrayList(u32) = .empty;
            try c.pattern(item, &inner);
            if (inner.items.len == 0) continue;
            const pass = try c.jumpFrom(.jump);
            for (inner.items) |at| c.patch(at);
            for (0..remaining) |_| try c.op0(.pop_top);
            try fails.append(c.gpa, try c.jumpFrom(.jump));
            c.depth += @intCast(remaining);
            c.patch(pass);
        };
    }

    fn expr(c: *Compiler, e: *Expr) Error!void {
        c.nest += 1;
        defer c.nest -= 1;
        if (c.nest > ast.max_nest) return c.fail(ast.too_deep, e.line);
        const saved_line = c.line;
        c.line = e.line;
        defer c.line = saved_line;
        switch (e.kind) {
            .name => |n| try c.nameOp(n, .load),
            .constant => |k| try c.loadConst(constant(k)),
            .joined => |parts| try c.joined(parts),
            .template => |parts| try c.expr(try lowerTemplate(c.gpa, e, parts)),
            .binop => |b| {
                if (try c.fold(e)) |folded| return c.loadConst(folded);
                try c.expr(b.left);
                try c.expr(b.right);
                try c.emit(.binary_op, @backingInt(binOp(b.op)));
            },
            .unary => |u| {
                if (u.op == .neg and u.operand.kind == .constant) {
                    switch (u.operand.kind.constant) {
                        .int => |digits| return c.loadConst(.{ .int = try std.mem.concat(c.gpa, u8, &.{ "-", digits }) }),
                        .float => |f| return c.loadConst(.{ .float = -f }),
                        else => {},
                    }
                }
                try c.expr(u.operand);
                try c.emit(.unary_op, @backingInt(switch (u.op) {
                    .neg => code.UnaryOp.neg,
                    .pos => code.UnaryOp.pos,
                    .invert => code.UnaryOp.invert,
                    .not => code.UnaryOp.not,
                }));
            },
            .boolop => |b| {
                var ends: std.ArrayList(u32) = .empty;
                for (b.values, 0..) |v, i| {
                    try c.expr(v);
                    if (i + 1 < b.values.len) {
                        try ends.append(c.gpa, try c.jumpKeeping(!b.is_and));
                    }
                }
                for (ends.items) |at| c.patch(at);
            },
            .compare => |cmp| try c.compare(cmp.left, cmp.ops, cmp.rights),
            .call => |k| try c.call(k.func, k.args, k.keywords),
            .attribute => |a| {
                try c.expr(a.value);
                try c.emit(.load_attr, try c.nameIndex(try c.mangle(a.name)));
            },
            .subscript => |s| {
                try c.expr(s.value);
                try c.expr(s.index);
                try c.op0(.binary_subscr);
            },
            .slice => |s| {
                if (s.lower) |x| try c.expr(x) else try c.loadConst(.none);
                if (s.upper) |x| try c.expr(x) else try c.loadConst(.none);
                if (s.step) |x| {
                    try c.expr(x);
                    try c.emit(.build_slice, 3);
                } else try c.emit(.build_slice, 2);
            },
            .starred => return c.fail("can't use starred expression here", e.line),
            .list => |items| try c.sequence(items, .build_list),
            .tuple => |items| try c.sequence(items, .build_tuple),
            .set => |items| try c.sequence(items, .build_set),
            .dict => |d| try c.dict(d.keys, d.values),
            .list_comp, .set_comp, .generator => |comp| try c.comprehension(e, comp.generators, comp.elt, null),
            .dict_comp => |comp| try c.comprehension(e, comp.generators, comp.key, comp.value),
            .lambda => |l| try c.makeFunction(c.table.lookup(@intFromPtr(e)), l.args, &.{}, l.body, "<lambda>", null, e.line, false),
            .if_exp => |i| {
                const otherwise = try c.jumpIf(i.cond, false);
                try c.expr(i.body);
                const end = try c.jumpFrom(.jump);
                for (otherwise.items) |at| c.patch(at);
                c.depth -= 1;
                try c.expr(i.else_body);
                c.patch(end);
            },
            .named => |n| {
                try c.expr(n.value);
                try c.emit(.copy, 1);
                try c.nameOpNamed(n.target);
            },
            .yield => |v| {
                if (c.scope.kind != .function and c.scope.kind != .comprehension) return c.fail("'yield' outside function", e.line);
                if (v) |x| try c.expr(x) else try c.loadConst(.none);
                try c.yieldTop();
            },
            .yield_from => |v| {
                if (c.unit.flags & code.flags.coroutine != 0 or c.unit.flags & code.flags.async_generator != 0)
                    return c.fail("'yield from' inside async function", e.line);
                try c.expr(v);
                try c.op0(.get_yield_from_iter);
                try c.loadConst(.none);
                const loop = c.here();
                const exit = try c.jumpFrom(.send);
                try c.op0(.yield_value);
                try c.emit(.jump, loop);
                c.patch(exit);
                c.depth -= 1;
            },
            .await => |v| {
                if (!c.awaitAllowed()) {
                    const outside = c.scope.kind == .module or c.scope.kind == .class;
                    return c.fail(if (outside) "'await' outside function" else "'await' outside async function", e.line);
                }
                try c.expr(v);
                try c.awaitTop();
            },
        }
    }

    // Named expressions bind in the enclosing function, even inside a comprehension.
    fn nameOpNamed(c: *Compiler, name: []const u8) Error!void {
        try c.nameOp(name, .store);
    }

    fn constant(k: ast.Constant) Const {
        return switch (k) {
            .none => .none,
            .true => .true,
            .false => .false,
            .ellipsis => .ellipsis,
            .int => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .imag => |v| .{ .imag = v },
            .str => |v| .{ .str = v },
            .bytes => |v| .{ .bytes = v },
        };
    }

    // Fold a constant tuple expression, as CPython's optimizer folds `(1, 2)`.
    fn fold(c: *Compiler, e: *Expr) Error!?Const {
        _ = c;
        _ = e;
        return null;
    }

    fn joined(c: *Compiler, parts: []ast.FString) Error!void {
        if (parts.len == 0) return c.loadConst(.{ .str = "" });
        for (parts) |part| switch (part) {
            .literal => |l| try c.loadConst(.{ .str = l.text }),
            .field => |f| {
                try c.expr(f.value);
                const conv: u32 = switch (f.conversion) {
                    's' => 1,
                    'r' => 2,
                    'a' => 3,
                    else => 0,
                };
                if (f.spec) |spec| try c.expr(spec);
                try c.emit(.format_value, @as(u32, @intFromBool(f.spec != null)) | (conv << 1));
            },
        };
        if (parts.len != 1 or parts[0] != .field) try c.emit(.build_string, @intCast(parts.len));
    }

    fn compare(c: *Compiler, left: *Expr, ops: []ast.CmpOp, rights: []*Expr) Error!void {
        try c.expr(left);
        if (ops.len == 1) {
            try c.expr(rights[0]);
            return c.compareOp(ops[0]);
        }
        var cleanups: std.ArrayList(u32) = .empty;
        for (ops[0 .. ops.len - 1], rights[0 .. rights.len - 1]) |op, r| {
            try c.expr(r);
            try c.emit(.swap, 2);
            try c.emit(.copy, 2);
            try c.compareOp(op);
            try cleanups.append(c.gpa, try c.jumpKeeping(false));
        }
        try c.expr(rights[rights.len - 1]);
        try c.compareOp(ops[ops.len - 1]);
        const end = try c.jumpFrom(.jump);
        for (cleanups.items) |at| c.patch(at);
        // Stack: the kept operand, the false result.
        c.depth += 1;
        try c.emit(.swap, 2);
        try c.op0(.pop_top);
        c.patch(end);
    }

    fn compareOp(c: *Compiler, op: ast.CmpOp) Error!void {
        switch (op) {
            .lt => try c.emit(.compare_op, @backingInt(code.CmpOp.lt)),
            .le => try c.emit(.compare_op, @backingInt(code.CmpOp.le)),
            .gt => try c.emit(.compare_op, @backingInt(code.CmpOp.gt)),
            .ge => try c.emit(.compare_op, @backingInt(code.CmpOp.ge)),
            .eq => try c.emit(.compare_op, @backingInt(code.CmpOp.eq)),
            .ne => try c.emit(.compare_op, @backingInt(code.CmpOp.ne)),
            .is => try c.emit(.is_op, 0),
            .is_not => try c.emit(.is_op, 1),
            .in => try c.emit(.contains_op, 0),
            .not_in => try c.emit(.contains_op, 1),
        }
    }

    fn hasStar(items: []*Expr) bool {
        for (items) |item| if (item.kind == .starred) return true;
        return false;
    }

    fn sequence(c: *Compiler, items: []*Expr, build: Op) Error!void {
        if (!hasStar(items)) {
            if (build == .build_tuple) {
                if (try c.constTuple(items)) |k| return c.loadConst(k);
            }
            // A long display builds its collection item by item, as CPython's
            // `starunpack_helper` does past its stack guideline, so the stack stays small.
            if (items.len <= 30) {
                for (items) |item| try c.expr(item);
                return c.emit(build, @intCast(items.len));
            }
            const kind: Op = if (build == .build_set) .build_set else .build_list;
            try c.emit(kind, 0);
            if (build != .build_set) {
                if (try c.constTuple(items)) |k| {
                    try c.loadConst(k);
                    try c.emit(.list_extend, 1);
                    if (build == .build_tuple) try c.op0(.list_to_tuple);
                    return;
                }
            }
            for (items) |item| {
                try c.expr(item);
                try c.emit(if (kind == .build_set) .set_add else .list_append, 1);
            }
            if (build == .build_tuple) try c.op0(.list_to_tuple);
            return;
        }
        // Build a list, extend it with each starred item, then convert.
        const kind: Op = if (build == .build_set) .build_set else .build_list;
        var pending: u32 = 0;
        var built = false;
        for (items) |item| {
            if (item.kind == .starred) {
                if (!built) {
                    try c.emit(kind, pending);
                    built = true;
                } else if (pending > 0) unreachable;
                pending = 0;
                try c.expr(item.kind.starred);
                try c.emit(if (kind == .build_set) .set_update else .list_extend, 1);
            } else if (built) {
                try c.expr(item);
                try c.emit(if (kind == .build_set) .set_add else .list_append, 1);
            } else {
                try c.expr(item);
                pending += 1;
            }
        }
        if (build == .build_tuple) try c.op0(.list_to_tuple);
    }

    fn constTuple(c: *Compiler, items: []*Expr) Error!?Const {
        if (items.len == 0) return .{ .tuple = &.{} };
        const out = try c.gpa.alloc(Const, items.len);
        for (items, out) |item, *dest| {
            if (item.kind != .constant) return null;
            dest.* = constant(item.kind.constant);
        }
        return .{ .tuple = out };
    }

    fn dict(c: *Compiler, keys: []?*Expr, values: []*Expr) Error!void {
        var pending: u32 = 0;
        var built = false;
        for (keys, values) |k, v| {
            if (k) |key| {
                try c.expr(key);
                try c.expr(v);
                pending += 1;
                // A long display merges its pairs 16 at a time, so the stack stays small.
                if (pending == 16) {
                    try c.emit(.build_map, pending);
                    if (built) try c.emit(.dict_update, 1);
                    built = true;
                    pending = 0;
                }
                continue;
            }
            if (!built) {
                try c.emit(.build_map, pending);
                built = true;
            } else if (pending > 0) {
                try c.emit(.build_map, pending);
                try c.emit(.dict_update, 1);
            }
            pending = 0;
            try c.expr(v);
            try c.emit(.dict_update, 1);
        }
        if (!built) return c.emit(.build_map, pending);
        if (pending > 0) {
            try c.emit(.build_map, pending);
            try c.emit(.dict_update, 1);
        }
    }

    fn call(c: *Compiler, func: *Expr, args: []*Expr, kws: []ast.Keyword) Error!void {
        if (func.kind == .attribute and !hasStar(args) and kws.len == 0) {
            const a = func.kind.attribute;
            try c.expr(a.value);
            try c.emit(.load_method, try c.nameIndex(try c.mangle(a.name)));
            for (args) |arg| try c.expr(arg);
            return c.emit(.call_method, @intCast(args.len));
        }
        try c.expr(func);
        try c.callArgs(args, kws, 0);
    }

    /// Emit a call with `extra` positional arguments already pushed above the callable.
    fn callArgs(c: *Compiler, args: []*Expr, kws: []ast.Keyword, extra: u32) Error!void {
        var double_star = false;
        for (kws) |k| if (k.name == null) {
            double_star = true;
        };
        if (!hasStar(args) and !double_star) {
            for (args) |arg| try c.expr(arg);
            const n: u32 = @intCast(args.len + kws.len + extra);
            if (kws.len == 0) return c.emit(.call, n);
            const names = try c.gpa.alloc(Const, kws.len);
            for (kws, names) |k, *dest| {
                try c.expr(k.value);
                dest.* = .{ .name = k.name.? };
            }
            try c.loadConst(.{ .tuple = names });
            return c.emit(.call_kw, n);
        }
        // Collect positionals into a tuple and keywords into a dict.
        try c.emit(.build_list, extra);
        for (args) |arg| {
            if (arg.kind == .starred) {
                try c.expr(arg.kind.starred);
                try c.emit(.list_extend, 1);
            } else {
                try c.expr(arg);
                try c.emit(.list_append, 1);
            }
        }
        try c.op0(.list_to_tuple);
        if (kws.len == 0) return c.emit(.call_ex, 0);
        try c.emit(.build_map, 0);
        for (kws) |k| {
            if (k.name) |name| {
                try c.loadConst(.{ .name = name });
                try c.expr(k.value);
                try c.emit(.build_map, 1);
            } else try c.expr(k.value);
            try c.op0(.dict_merge);
        }
        try c.emit(.call_ex, 1);
    }

    fn comprehension(c: *Compiler, e: *Expr, gens: []ast.Comprehension, elt: *Expr, value: ?*Expr) Error!void {
        const scope = c.table.lookup(@intFromPtr(e));
        if (scope.inlined) return c.inlineComprehension(e, scope, gens, elt, value);
        const unit = try c.gpa.create(Unit);
        const qualname = try c.qualify(scope.name);
        unit.* = .{ .name = scope.name, .qualname = qualname, .first_line = e.line, .argcount = 1 };
        unit.flags = code.flags.optimized | code.flags.newlocals;
        const is_gen = e.kind == .generator;
        if (!is_gen) try c.asyncComprehensionAllowed(scope, e.line);
        if (is_gen) unit.flags |= if (scope.coroutine) code.flags.async_generator else code.flags.generator;
        if (!is_gen and scope.coroutine) unit.flags |= code.flags.coroutine;
        var sub: Compiler = .{
            .gpa = c.gpa,
            .table = c.table,
            .scope = scope,
            .unit = unit,
            .failure = c.failure,
            .qualname = qualname,
            .in_class_name = c.in_class_name,
            .static_attrs = c.class_attrs orelse c.static_attrs,
            .line = e.line,
        };
        try sub.prologue();
        if (!is_gen) {
            try sub.emit(switch (e.kind) {
                .list_comp => .build_list,
                .set_comp => .build_set,
                else => .build_map,
            }, 0);
        }
        try sub.comprehensionLoop(e, gens, 0, elt, value);
        if (is_gen) try sub.loadConst(.none);
        try sub.op0(.return_value);
        try sub.finish(unit);
        try c.closure(scope, unit, 0);
        try c.expr(gens[0].iter);
        try c.op0(if (gens[0].is_async) .get_aiter else .get_iter);
        try c.emit(.call, 1);
        if (scope.coroutine and !is_gen) try c.awaitTop();
    }

    /// Refuses an awaiting list, set or dict comprehension outside an async function, another
    /// comprehension, or top-level await, as CPython's compiler does.
    fn asyncComprehensionAllowed(c: *Compiler, scope: *const Scope, line: u32) Error!void {
        assert(scope.kind == .comprehension);
        assert(!scope.generator);
        if (!scope.coroutine) return;
        if (c.unit.flags & (code.flags.coroutine | code.flags.async_generator) != 0) return;
        if (c.inlined != null or c.scope.kind == .comprehension) return;
        if (c.scope.kind == .module and c.failure.top_await) return;
        return c.fail("asynchronous comprehension outside of an asynchronous function", line);
    }

    /// A frame slot that an inlined comprehension saves on entry and restores on exit.
    const Saved = struct { slot: u32, cell: bool };

    /// Compiles a list, set or dict comprehension into the enclosing code, as CPython 3.12
    /// does (PEP 709): no function object and no frame, so tracing reports no call or return
    /// for it. Each local or cell it binds is saved on the stack around the loop and restored
    /// after it, also when an exception leaves it. This charges different fuel from a call of
    /// a comprehension function: the entry and exit instructions replace `make_function`,
    /// `call` and `return_value`, and each iteration runs the same instructions as before.
    fn inlineComprehension(
        c: *Compiler,
        e: *Expr,
        scope: *Scope,
        gens: []ast.Comprehension,
        elt: *Expr,
        value: ?*Expr,
    ) Error!void {
        assert(scope.inlined);
        assert(e.kind != .generator);
        try c.asyncComprehensionAllowed(scope, e.line);
        try c.expr(gens[0].iter);
        try c.op0(if (gens[0].is_async) .get_aiter else .get_iter);
        var saved: std.ArrayList(Saved) = .empty;
        for (scope.bindings.keys(), scope.bindings.values()) |name, b| {
            if (std.mem.eql(u8, name, ".0")) continue;
            const cell = b == .cell or (b == .local and hostCell(c.scope, name));
            if (cell) {
                try saved.append(c.gpa, .{ .slot = c.scope.derefIndex(name).?, .cell = true });
            } else if (b == .local) {
                try saved.append(c.gpa, .{ .slot = c.scope.localIndex(name).?, .cell = false });
            }
        }
        for (saved.items) |s| try c.emit(if (s.cell) .swap_cell else .load_fast_and_clear, s.slot);
        const n: u32 = @intCast(saved.items.len);
        var cleanup: u32 = 0;
        if (n > 0) {
            try c.emit(.swap, n + 1);
            cleanup = try c.jumpFrom(.setup_finally);
        }
        try c.emit(switch (e.kind) {
            .list_comp => .build_list,
            .set_comp => .build_set,
            else => .build_map,
        }, 0);
        try c.emit(.swap, 2);
        const outer = c.inlined;
        c.inlined = scope;
        try c.comprehensionLoop(e, gens, 0, elt, value);
        c.inlined = outer;
        if (n == 0) return;
        try c.op0(.pop_block);
        const base = c.depth;
        const end = try c.jumpFrom(.jump);
        // An exception leaves the incomplete result under it, which the handler drops.
        c.patch(cleanup);
        c.depth = base + 1;
        try c.emit(.swap, 2);
        try c.op0(.pop_top);
        try c.restoreSaved(saved.items);
        try c.op0(.reraise);
        c.depth = base;
        c.patch(end);
        try c.restoreSaved(saved.items);
    }

    /// Restores the slots `inlineComprehension` saved, which lie under the top value.
    fn restoreSaved(c: *Compiler, saved: []const Saved) Error!void {
        assert(saved.len > 0);
        const depth = c.depth;
        try c.emit(.swap, @intCast(saved.len + 1));
        var i = saved.len;
        while (i > 0) {
            i -= 1;
            try c.emit(if (saved[i].cell) .store_cell else .store_fast, saved[i].slot);
        }
        assert(c.depth == depth - @as(i32, @intCast(saved.len)));
    }

    fn comprehensionLoop(c: *Compiler, e: *Expr, gens: []ast.Comprehension, index: usize, elt: *Expr, value: ?*Expr) Error!void {
        const g = gens[index];
        if (index == 0) {
            // An inlined comprehension finds its first iterator on the stack.
            if (c.inlined == null) try c.emit(.load_fast, 0);
        } else {
            try c.expr(g.iter);
            try c.op0(if (g.is_async) .get_aiter else .get_iter);
        }
        if (g.is_async) return c.asyncComprehension(e, gens, index, elt, value);
        const start = c.here();
        const exit = try c.jumpFrom(.for_iter);
        try c.store(g.target);
        var skips: std.ArrayList(u32) = .empty;
        for (g.ifs) |cond| {
            const s = try c.jumpIf(cond, false);
            try skips.appendSlice(c.gpa, s.items);
        }
        if (index + 1 < gens.len) {
            try c.comprehensionLoop(e, gens, index + 1, elt, value);
        } else try c.comprehensionElement(e, gens.len, elt, value);
        for (skips.items) |at| c.patchTo(at, start);
        try c.emit(.jump, start);
        c.patch(exit);
        c.depth -= 1;
    }

    fn comprehensionElement(c: *Compiler, e: *Expr, depth: usize, elt: *Expr, value: ?*Expr) Error!void {
        const below: u32 = @intCast(depth + 1);
        switch (e.kind) {
            .generator => {
                try c.expr(elt);
                try c.yieldTop();
                try c.op0(.pop_top);
            },
            .list_comp => {
                try c.expr(elt);
                try c.emit(.list_append, below);
            },
            .set_comp => {
                try c.expr(elt);
                try c.emit(.set_add, below);
            },
            else => {
                try c.expr(elt);
                try c.expr(value.?);
                try c.emit(.map_add, below);
            },
        }
    }

    fn asyncComprehension(c: *Compiler, e: *Expr, gens: []ast.Comprehension, index: usize, elt: *Expr, value: ?*Expr) Error!void {
        const g = gens[index];
        const start = c.here();
        const handler = try c.jumpFrom(.setup_finally);
        try c.op0(.get_anext);
        try c.awaitTop();
        try c.op0(.pop_block);
        try c.store(g.target);
        var skips: std.ArrayList(u32) = .empty;
        for (g.ifs) |cond| {
            const s = try c.jumpIf(cond, false);
            try skips.appendSlice(c.gpa, s.items);
        }
        if (index + 1 < gens.len) {
            try c.comprehensionLoop(e, gens, index + 1, elt, value);
        } else try c.comprehensionElement(e, gens.len, elt, value);
        for (skips.items) |at| c.patchTo(at, start);
        try c.emit(.jump, start);
        const base = c.depth - 1;
        c.patch(handler);
        c.depth = base + 2;
        try c.op0(.push_exc_info);
        try c.emit(.load_global, try c.nameIndex("StopAsyncIteration"));
        try c.op0(.check_exc_match);
        const other = try c.jumpFrom(.pop_jump_if_false);
        try c.op0(.pop_top);
        try c.op0(.pop_except);
        try c.op0(.pop_top);
        const done = try c.jumpFrom(.jump);
        c.patch(other);
        c.depth = base + 3;
        try c.op0(.reraise);
        c.depth = base;
        c.patch(done);
    }
};
