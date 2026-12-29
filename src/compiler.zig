//! A single pass from tokens to bytecode builds no syntax tree. The parser uses
//! recursive descent with precedence climbing, bounded at `max_depth` nested constructs.
//! TypeScript modules accept a bounded subset for cell data and calls. Types erase in
//! place. JSX and declarations that require new runtime semantics fall outside it.
//!
//! Names resolve when scopes close. Each identifier use records a `Ref` on the innermost open
//! scope and emits a `ref_*` placeholder. When a scope closes, a ref whose name the scope
//! declares binds to that declaration, and every other ref moves to the enclosing scope. A ref
//! that leaves a function becomes one of its captures. A ref that leaves the outermost scope is
//! a global. So a use may come before its declaration, as with hoisted functions and with
//! closures over later `let` bindings.
//!
//! Captured declarations live in boxes, which a scope creates on each entry, so each iteration
//! of a loop body binds fresh ones and `for (let ...)` copies its boxes before each update, as
//! ECMA-262 CreatePerIterationEnvironment requires. Uncaptured declarations live in frame
//! slots. A scope reaches its box setup and its hoisted functions through a jump to an entry
//! block emitted at its end.
//!
//! A `let` read before its declaration on a later loop iteration can return the previous
//! value instead of throwing a ReferenceError when no closure captures it.
//!
//! A build with `modules` compiles ES modules for `module.zig`'s linker (`compileModule`). A
//! module's top-level bindings live in boxes its closure captures, which the linker makes,
//! so an import is the exporting module's own box, and the top-level functions exist before
//! any module runs. A module awaits at top level only when its code awaits outside any
//! function ([[HasTLA]]).
//!
//! ECMA-262 requires a field initializer to take
//! its class's `[Await]`, so inside async code `x = await` misses its operand and fails to
//! parse. The decorators proposal rejects `@d() () class C {}` since a decorator takes
//! at most one call. A decorator receives its own element's function when a later element
//! repeats the key, static extra initializers run after static private methods install, and
//! each decorator gets its own access object.

const std = @import("std");
const bigint = @import("bigint.zig");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const peephole = @import("peephole.zig");
const heap_mod = @import("heap.zig");
const lexer = @import("lexer.zig");
const regexp = @import("regexp.zig");
const number = @import("number.zig");

const Op = bc.Op;
const Heap = heap_mod.Heap;
const Value = heap_mod.Value;
const Token = lexer.Token;

pub const max_depth = 256;

pub const Error = error{ OutOfMemory, NeedGc, Syntax };

pub const Kind = enum {
    module,
    script,
    classic_script,
    typescript_module,
    async_script,
    typescript_async_script,

    pub fn isScript(kind: Kind) bool {
        return kind != .module and kind != .typescript_module;
    }
};

const typescript = blk: {
    const root = @import("root");
    break :blk !@hasDecl(root, "zembed_typescript") or root.zembed_typescript;
};

/// Where and why compilation failed. `at` is a byte offset into the source.
pub const Diagnostic = struct {
    message: []const u8 = "",
    at: u32 = 0,
    /// The engine reports a regular expression literal's error with no position.
    bare: bool = false,
    /// The error's constructor name: a module that imports fails to link with a ReferenceError.
    name: []const u8 = "SyntaxError",
};

/// What a name declares. `assign` declares nothing: a pattern in an assignment expression
/// stores into each target instead.
/// `private` is a class's private name, a hidden binding of the class scope that holds the
/// symbol its evaluation made.
const DeclKind = enum { let, @"const", @"var", param, function, this, internal, assign, private };

const Decl = struct {
    name: []const u8,
    kind: DeclKind,
    ordinary_function: bool = false,
    function_name: bool = false,
    init_at: u32 = std.math.maxInt(u32),
    captured: bool = false,
    used: bool = false,
    /// A binding in the realm's object or declarative environment instead of a frame slot.
    global: bool = false,
};

const Access = enum { get, set, typeof, base, delete };

const Ref = struct {
    name: []const u8,
    access: Access,
    func: *Func,
    /// The code offset of the placeholder, or for a capture, `maxInt(u32)`.
    at: u32,
    /// For a capture moving outward, the index of the capture in `func`.
    cap: u16 = 0,
    is_cap: bool = false,
    lhs: u32 = none,
};

const Lookup = struct { scope: *Scope, env: *Scope, name: []const u8, skip: u32, miss: u32 };

const Scope = struct {
    func: *Func,
    parent: ?*Scope,
    /// Indices into `func.decls`.
    decls: std.ArrayList(u16) = .empty,
    /// Each named declaration's index into `func.decls`, so a lookup costs one probe.
    names: std.StringHashMapUnmanaged(u16) = .empty,
    /// Indices into `Compiler.refs` waiting to resolve here.
    refs: std.ArrayList(u32) = .empty,
    /// Code offset of the entry jump, or `none`.
    entry: u32 = none,
    /// The stack depth at the scope's entry, where the entry block runs. A body's is empty.
    depth: u32 = 0,
    hoisted: std.ArrayList(Hoisted) = .empty,
    block_functions: std.ArrayList(BlockFunction) = .empty,
    eval_sites: std.ArrayList(*Func) = .empty,
    with_object: ?[]const u8 = null,
    eval_object: bool = false,
    /// Whether this scope is the function's outermost.
    is_body: bool = false,
    /// Whether this scope holds the `var` and function declarations of a body whose parameters
    /// have expressions, which ECMA-262 10.2.11 step 28 keeps apart from the parameters.
    holds_vars: bool = false,
    /// The `var` names declared inside this scope that live in an outer one, so a later
    /// lexical declaration here can reject them (ECMA-262 14.2.1).
    vars: std.StringHashMapUnmanaged(void) = .empty,
    /// A catch clause's parameter when it is one plain name, which a `var` in the clause may
    /// repeat (ECMA-262 B.3.4).
    catch_param: ?u16 = null,
};

const Hoisted = struct { decl: u16, func: u16 };

/// A class body's private names: those it declares, and those it uses, which must resolve in
/// it or an enclosing class (ECMA-262 15.7.1, AllPrivateIdentifiersValid).
const Privates = struct {
    /// The class scope, which declares each private name's binding.
    scope: *Scope,
    declared: std.ArrayList(PrivateDecl) = .empty,
    used: std.ArrayList(PrivateUse) = .empty,
};
/// `kind` is 0 for a field or method, 1 for a getter, and 2 for a setter.
const PrivateDecl = struct { name: []const u8, kind: u8, is_static: bool };
const PrivateUse = struct { name: []const u8, at: u32 };

const Utf16Context = struct {
    pub fn hash(_: Utf16Context, key: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
    }
    pub fn eql(_: Utf16Context, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

const none = std.math.maxInt(u32);

/// Whether this build compiles ES modules for a linker. A host that loads modules declares
/// `pub const zembed_modules = true` in its root, and a Code Mode cell does not, so the cell's
/// wasm carries none of it.
pub const modules = blk: {
    const root = @import("root");
    break :blk @hasDecl(root, "zembed_modules") and root.zembed_modules;
};

/// The import and export entries of a module (ECMA-262 16.2.1.6, ParseModule).
/// Each binding is a declaration of
/// the top function, whose index is its place in the module's environment.
const Meta = struct {
    /// Whether the source has an `import` or `export` declaration, so it needs a linker.
    linked: bool = false,
    requests: std.ArrayList(Request) = .empty,
    imports: std.ArrayList(ImportEntry) = .empty,
    /// Local exports by name, which `resolveExports` checks and sorts into the lists below.
    pending: std.ArrayList(PendingExport) = .empty,
    locals: std.ArrayList(LocalExport) = .empty,
    indirect: std.ArrayList(IndirectExport) = .empty,
    stars: std.ArrayList(u16) = .empty,
    /// The hidden declaration that holds `import.meta`, once the source reads it.
    meta_decl: ?u16 = null,
    /// The top level's function declarations, which the linker makes before any module runs.
    functions: std.ArrayList(Hoisted) = .empty,
};

/// Whether a top-level declaration named `name` belongs to a module's environment: hidden
/// names start with `%`.
fn isEnvName(name: []const u8) bool {
    return name.len > 0 and name[0] != '%';
}

fn isEnv(decl: Decl) bool {
    const kind_ok = switch (decl.kind) {
        .let, .@"const", .@"var", .function => true,
        else => false,
    };
    return kind_ok and isEnvName(decl.name);
}

/// A module request: the specifier and the `type` attribute, or an attribute zembed does not
/// serve, which fails at load.
const Phase = enum { evaluation, deferred, source };
const Request = struct { specifier: []const u16, type: ?[]const u16, unsupported: bool, phase: Phase };
/// `name` null imports the namespace.
const ImportEntry = struct { decl: u16, request: u16, name: ?[]const u16 };
const PendingExport = struct { name: []const u16, local: []const u8, at: u32 };
const LocalExport = struct { name: []const u16, decl: u16 };
/// `import_name` null re-exports the namespace (`export * as name from`).
const IndirectExport = struct { name: []const u16, request: u16, import_name: ?[]const u16 };

const Cap = struct {
    name: []const u8,
    readonly: bool = false,
    function_name: bool = false,
    blocks_var: bool = false,
    catch_binding: bool = false,
    /// The parent's declaration (`from_cap` false) or the parent's capture index.
    source: u16 = 0,
    from_cap: bool = false,
    resolved: bool = false,
};

const Const = union(enum) {
    number: f64,
    template_site,
    /// A BigInt literal's magnitude, its limbs little-endian and trimmed.
    bigint: []const u32,
    string: []const u16,
    func: u16,
    regexp: struct { source: []const u16, program: []const u8 },
};

const Jumps = std.ArrayList(u32);

/// `Func.args_at` of a function whose prologue keeps no room for `arguments`.
const no_args: u32 = std.math.maxInt(u32);

const Loop = struct {
    breaks: Jumps = .empty,
    continues: Jumps = .empty,
    /// The operand stack depth to unwind to on `break` and `continue`.
    depth: u32,
    /// The extra values a `continue` keeps, such as a for-of iterator.
    keep: u32,
    tries: u32,
    /// The try blocks a `continue` stays inside, when more than a `break` leaves: a
    /// `for await` loop runs inside the try blocks that close its iterator.
    continue_tries: ?u32 = null,
    is_switch: bool = false,
    /// A labeled statement that is not a loop: only `break label` leaves it.
    is_label: bool = false,
    /// The labels written before the statement.
    labels: []const []const u8 = &.{},
};

const Try = struct {
    finally: ?*Jumps,
    depth: u32,
};

const BlockFunction = struct { block: *Scope, name: []const u8, store: u32 };

const Func = struct {
    parent: ?*Func,
    non_strict: bool = false,
    strict_region: bool = false,
    index: u16,
    name: []const u16 = &.{},
    code: std.ArrayList(u8) = .empty,
    consts: std.ArrayList(Const) = .empty,
    /// Each string and number constant's index, so `addConst` shares one constant per value
    /// without scanning the table. A number's key is its bits as four units, so 0 and -0, and
    /// NaNs with other payloads, stay distinct. A number whose key equals a string's is not
    /// shared. One map, with one lookup and one insert, keeps the code each core module links.
    const_strings: std.HashMapUnmanaged([]const u16, u16, Utf16Context, 80) = .empty,
    decls: std.ArrayList(Decl) = .empty,
    caps: std.ArrayList(Cap) = .empty,
    lines: std.ArrayList(u32) = .empty,
    loops: std.ArrayList(*Loop) = .empty,
    tries: std.ArrayList(Try) = .empty,
    /// Labels read before a statement, which the next loop, switch, or labeled block takes.
    labels: std.ArrayList([]const u8) = .empty,
    nparams: u16 = 0,
    is_arrow: bool = false,
    is_async: bool = false,
    /// Whether the parser is in the parameters of an arrow where `await` is reserved, which
    /// take the enclosing `[Await]` (ECMA-262 15.3, `ArrowParameters[?Yield, ?Await]`).
    await_head: bool = false,
    /// Whether `await` is no identifier here although the function is not async: in a class
    /// static block (ECMA-262 15.7.1, ClassStaticBlockStatementList takes `[+Await]`), or in
    /// a field initializer that takes the class's `[Await]`. An arrow's body takes `[~Await]`,
    /// so an arrow inside a static block reads `await` as an identifier.
    static_block: bool = false,
    /// Whether the parser is in the function's own parameters, where neither `yield` nor
    /// `await` is an expression (ECMA-262 15.5.1 and 15.8.1, Contains YieldExpression).
    in_params: bool = false,
    is_generator: bool = false,
    is_named: bool = false,
    /// Where the prologue keeps room for `arguments` (`get_args` and its init), and the
    /// declaration once a reference makes it.
    args_at: u32 = no_args,
    args_decl: ?u16 = null,
    lookups: std.ArrayList(Lookup) = .empty,
    /// The prologue's room for `new.target`, which `useNewTarget` fills, or `no_args`.
    new_target_at: u32 = no_args,
    new_target_decl: ?u16 = null,
    has_rest: bool = false,
    /// Whether every parameter is a plain name without a default (IsSimpleParameterList).
    simple: bool = true,
    /// A class's field initializer, where `arguments` is an early error (ECMA-262 15.7.1).
    is_initializer: bool = false,
    is_method: bool = false,
    /// A class constructor, and one whose class has a heritage.
    is_class: bool = false,
    is_derived: bool = false,
    lexical_super: bool = false,
    lexical_call: bool = false,
    length: u16 = 0,
    pos: u32 = 0,
    /// The function's source text, for `Function.prototype.toString`.
    text_start: u32 = 0,
    text_end: u32 = 0,
    depth: u32 = 0,
    max_depth: u32 = 0,
    body: ?*Scope = null,
    this_decl: ?u16 = null,
    /// Where the code writes a capture with `set_cap`, which `patchConstCaps` turns into a
    /// throw once the capture resolves to a `const`.
    cap_writes: std.ArrayList(u32) = .empty,
    /// Where `typeof name` reads a capture with `get_cap`, which `globalizeCap` turns into
    /// `typeof_global`, so an undeclared global reads as `"undefined"`.
    cap_typeofs: std.ArrayList(u32) = .empty,
};

pub const Compiler = struct {
    gpa: std.mem.Allocator,
    heap: *Heap,
    lex: lexer.Lexer,
    tok: Token,
    prev_end: u32 = 0,
    func: *Func = undefined,
    scope: *Scope = undefined,
    funcs: std.ArrayList(*Func) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    diag: *Diagnostic,
    nesting: u32 = 0,
    arena: std.heap.ArenaAllocator,
    /// The source index each function records.
    source: u32 = 0,
    /// Without an image hook, report the first unavailable module after a clean parse.
    import_name: ?[]const u8 = null,
    image_import: bool = false,
    image_bindings: std.ArrayList(ImageBinding) = .empty,
    is_module: bool = false,
    typed: bool = false,
    // A return annotation at the start of a ternary arm competes with its colon.
    arm_start: ?u32 = null,
    for_separator: ?u32 = null,
    // Lookahead restores the lexer but never refunds its work.
    type_work: u32 = 0,
    // Half-open source interval where no `<` can start type arguments, even after rewind.
    comparisons: if (typescript) struct { start: u32 = 0, end: u32 = 0 } else struct {} = .{},
    /// Whether this compiles a script, whose top-level `var` and function declarations
    /// become properties of the global object.
    is_script: bool = false,
    sloppy_eval: bool = false,
    eval_scope: u32 = 0,
    with_depth: u32 = 0,
    eval_environment: ?u16 = null,
    /// The private names of each class body being parsed, innermost last.
    privates: std.ArrayList(*Privates) = .empty,
    /// The decoded text of the current token when it is an identifier with escapes.
    word: []const u8 = "",
    /// The name a function expression starting at `at` takes, from `const name = ...`.
    hint: ?struct { name: []const u8, at: u32 } = null,
    /// The function that took `hint`'s name, which `namedValue` keeps only when it is the whole value.
    hinted: ?struct { func: *Func, end: u32 } = null,
    /// What a dynamic function's compilation checks and records, or null for other source.
    dynamic: ?Dynamic = null,
    /// The heap cell that holds the source of code compiled at run time, which each function
    /// records for its text, or 0.
    text_cell: u32 = 0,
    /// Whether the top function returns the value of the last expression statement it ran,
    /// as eval code does.
    completion: bool = false,
    /// Whether a cell's top-level statements set `%completion`: an expression statement sets
    /// its value unless it assigns, and any other statement clears it, as IPython shows only a
    /// final expression. Nested statements leave it alone, so a loop's body sets no value.
    cell_value: bool = false,
    /// The token that starts the top-level statement being parsed in a cell.
    top_start: u32 = 0,
    /// The nesting of a top-level expression statement's operands, and whether its last
    /// operand at that nesting assigned.
    top_nesting: u32 = 0,
    top_assigned: bool = false,
    /// A module's import and export entries, which `compileModule` writes for the linker.
    meta: if (modules) Meta else struct {} = .{},
    /// The names an `export` declaration binds at the module's top level, while it parses.
    exporting: ?*std.ArrayList([]const u8) = null,
    /// The key of the module being compiled, which `import()` resolves against.
    referrer: ?[]const u8 = null,
    /// Whether the statement about to parse is a module item, where `import` and `export`
    /// declarations may stand (ECMA-262 16.2, ModuleItem).
    item: bool = false,
    /// The string cells this compilation wrote, by their narrow or wide code units, so a name or
    /// constant that many functions use is one cell. The heap does not move while it compiles.
    strings: [2]std.StringHashMapUnmanaged(u32) = .{ .empty, .empty },

    fn sloppy(c: *Compiler) bool {
        return c.func.non_strict;
    }

    fn reservedName(c: *Compiler, name: []const u8) bool {
        if (c.sloppy()) {
            if (same(name, "yield") and (c.func.is_generator or
                (c.func.is_arrow and c.func.in_params and c.func.parent != null and c.func.parent.?.is_generator))) return true;
            for (strict_words) |word| if (same(name, word)) return false;
        }
        return isReserved(name);
    }

    fn alloc(c: *Compiler) std.mem.Allocator {
        return c.arena.allocator();
    }

    /// Returns a string cell with the text of `at`, the newest cell on the heap: one this
    /// compilation wrote earlier with the same text, which frees `at`, or else `at`. Strings
    /// are immutable and compare by their text, so a shared cell reads as a copy does.
    fn share(c: *Compiler, at: u32) Error!u32 {
        const heap = c.heap;
        const h = heap.header(at);
        assert(h.kind == .string);
        assert(at + h.size == heap.top);
        const is_wide = h.flags & heap_mod.wide != 0;
        const units = heap.bytes[at + 16 ..][0..if (is_wide) h.len * 2 else h.len];
        const entry = try c.strings[@intFromBool(is_wide)].getOrPut(c.alloc(), units);
        if (!entry.found_existing) {
            entry.value_ptr.* = at;
            return at;
        }
        heap.top = at;
        assert(entry.value_ptr.* < at);
        return entry.value_ptr.*;
    }

    /// A message with arguments, kept in the arena until compilation ends. A message too long
    /// for 256 bytes is cut.
    fn printMessage(c: *Compiler, comptime fmt: []const u8, args: anytype) []const u8 {
        const buf = c.alloc().alloc(u8, 256) catch return "out of memory";
        return std.fmt.bufPrint(buf, fmt, args) catch buf;
    }

    fn failBare(c: *Compiler, message: []const u8) Error {
        if (c.diag.message.len == 0) c.diag.* = .{ .message = message, .bare = true };
        assert(c.diag.message.len > 0);
        return error.Syntax;
    }

    pub fn fail(c: *Compiler, at: u32, message: []const u8) Error {
        if (c.diag.message.len == 0) {
            c.diag.* = .{ .message = message, .at = at };
        }
        assert(c.diag.message.len > 0);
        return error.Syntax;
    }

    fn enter(c: *Compiler) Error!void {
        c.nesting += 1;
        if (c.nesting > max_depth) return c.fail(c.tok.start, "too many nested expressions");
        assert(c.nesting <= max_depth);
    }

    fn leave(c: *Compiler) void {
        assert(c.nesting > 0);
        c.nesting -= 1;
    }

    pub fn emit(c: *Compiler, op: Op) Error!void {
        assert(bc.format(op) == .none);
        try c.func.code.append(c.alloc(), @backingInt(op));
        c.track(op, 0);
    }

    pub fn emitU8(c: *Compiler, op: Op, operand: u8) Error!void {
        assert(bc.format(op) == .u8);
        try c.func.code.appendSlice(c.alloc(), &.{ @backingInt(op), operand });
        c.track(op, operand);
    }

    pub fn emitU16(c: *Compiler, op: Op, operand: u16) Error!void {
        assert(bc.format(op) == .u16);
        var buf: [3]u8 = .{ @backingInt(op), 0, 0 };
        std.mem.writeInt(u16, buf[1..3], operand, .little);
        try c.func.code.appendSlice(c.alloc(), &buf);
        c.track(op, operand);
    }

    pub fn emitU16U8(c: *Compiler, op: Op, operand: u16, extra: u8) Error!void {
        assert(bc.format(op) == .u16_u8);
        var buf: [4]u8 = .{ @backingInt(op), 0, 0, extra };
        std.mem.writeInt(u16, buf[1..3], operand, .little);
        try c.func.code.appendSlice(c.alloc(), &buf);
        c.track(op, 0);
    }

    /// Emits `await`. An async generator runs as a generator that yields a marker for each
    /// value it awaits, which `builtins.js` awaits before resuming it.
    pub fn emitAwait(c: *Compiler) Error!void {
        if (!c.func.is_generator) return c.emit(.await);
        assert(c.func.is_async);
        try c.emitU8(.async_iter, async_await);
        try c.emit(.yield);
    }

    /// Emits a jump and returns the offset of its operand, to patch.
    pub fn emitJump(c: *Compiler, op: Op) Error!u32 {
        assert(bc.format(op) == .i32);
        try c.func.code.appendSlice(c.alloc(), &.{ @backingInt(op), 0, 0, 0, 0 });
        c.track(op, 0);
        return @intCast(c.func.code.items.len - 4);
    }

    /// Points the jump operand at `operand` to the current offset.
    pub fn patch(c: *Compiler, operand: u32) void {
        c.patchTo(operand, @intCast(c.func.code.items.len));
    }

    fn patchTo(c: *Compiler, operand: u32, target: u32) void {
        assert(operand + 4 <= c.func.code.items.len);
        const rel: i32 = @as(i32, @intCast(target)) - @as(i32, @intCast(operand + 4));
        std.mem.writeInt(i32, c.func.code.items[operand..][0..4], rel, .little);
    }

    /// Emits a jump back to `target`.
    fn emitLoop(c: *Compiler, target: u32) Error!void {
        const operand = try c.emitJump(.jump);
        c.patchTo(operand, target);
        assert(target < c.func.code.items.len);
    }

    fn here(c: *Compiler) u32 {
        return @intCast(c.func.code.items.len);
    }

    /// Applies an opcode's stack effect to the tracked depth.
    fn track(c: *Compiler, op: Op, operand: u16) void {
        const e = bc.effect(op);
        // `object_rest` counts its constant keys in the low byte (`objectPattern`).
        const counted: u16 = if (op == .object_rest) operand & 0xff else operand;
        const pops: u32 = e.pop + if (e.dynamic) @as(u32, counted) else 0;
        if (c.func.depth < pops) assert(op == .make_array);
        c.func.depth = c.func.depth - @min(pops, c.func.depth) + e.push;
        c.func.max_depth = @max(c.func.max_depth, c.func.depth);
    }

    /// Records that the code from here on comes from source byte `at`, for error positions.
    pub fn mark(c: *Compiler, at: u32) Error!void {
        const lines = &c.func.lines;
        const pc = c.here();
        if (lines.items.len >= 2 and lines.items[lines.items.len - 2] == pc) {
            lines.items[lines.items.len - 1] = at;
            return;
        }
        try lines.appendSlice(c.alloc(), &.{ pc, at });
        assert(lines.items.len % 2 == 0);
    }

    pub fn addConst(c: *Compiler, value: Const) Error!u16 {
        const consts = &c.func.consts;
        var units: [4]u16 = undefined;
        const key: ?[]const u16 = switch (value) {
            .number => |n| key: {
                units = @bitCast(n);
                break :key &units;
            },
            .string => |text| text,
            else => null,
        };
        const shared = if (key) |k| c.func.const_strings.get(k) else null;
        if (shared) |i| if (std.meta.activeTag(consts.items[i]) == value) return i;
        if (consts.items.len >= std.math.maxInt(u16)) return c.fail(c.tok.start, "too many constants");
        try consts.append(c.alloc(), value);
        const i: u16 = @intCast(consts.items.len - 1);
        // A number's key outlives `units`, so the map keeps its own copy.
        if (shared == null) if (key) |k| {
            const owned: []const u16 = if (value == .number) owned: {
                const copy = try c.alloc().alloc(u16, units.len);
                @memcpy(copy, &units);
                break :owned copy;
            } else k;
            try c.func.const_strings.put(c.alloc(), owned, i);
        };
        assert(consts.items.len == @as(usize, i) + 1);
        return i;
    }

    /// A constant holding the ASCII or UTF-8 `name` as a string.
    pub fn nameConst(c: *Compiler, name: []const u8) Error!u16 {
        return c.addConst(.{ .string = try c.utf16(name) });
    }

    pub fn utf16(c: *Compiler, text: []const u8) Error![]const u16 {
        var out: std.ArrayList(u16) = .empty;
        var it: heap_mod.Utf8 = .{ .bytes = text, .source = true };
        while (it.next()) |cp| {
            if (cp >= 0x10000) {
                try out.appendSlice(c.alloc(), &.{
                    @intCast(0xD800 + ((cp - 0x10000) >> 10)),
                    @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)),
                });
            } else try out.append(c.alloc(), @intCast(cp));
        }
        assert(out.items.len >= text.len / 4);
        return out.items;
    }

    pub fn openScope(c: *Compiler, is_body: bool) Error!*Scope {
        const s = try c.alloc().create(Scope);
        s.* = .{ .func = c.func, .parent = c.scope, .depth = c.func.depth, .is_body = is_body };
        // A body scope's entry jump comes after the parameter prologue, which its caller emits.
        if (!is_body) s.entry = try c.emitJump(.jump);
        c.scope = s;
        assert(s.func == c.func);
        return s;
    }

    /// The diagnostic for declaring `kind` over `old` in scope `s`.
    fn redefinition(s: *const Scope, kind: DeclKind, old: DeclKind) []const u8 {
        const lexical = kind == .let or kind == .@"const";
        if (old == .param and lexical) return "invalid redefinition of parameter name";
        if (!s.is_body or s.parent != null) return "invalid redefinition of lexical identifier";
        if (kind == .function) return "invalid redefinition of global identifier in module code";
        if (lexical) return "invalid redefinition of global identifier";
        return "invalid redefinition of lexical identifier";
    }

    /// Declares `name` in scope `s`. Repeats of `let`, `const`, and functions are SyntaxErrors.
    pub fn declare(c: *Compiler, s: *Scope, name: []const u8, kind: DeclKind, at: u32) Error!u16 {
        const func = s.func;
        assert(kind != .assign);
        if (s.parent == null and c.eval_scope != 0 and func.non_strict and (kind == .@"var" or kind == .function)) {
            for (func.caps.items) |cap| {
                if (cap.blocks_var and same(cap.name, name)) return c.fail(at, "invalid redefinition of lexical identifier");
            }
        }
        if (modules) if (c.exporting) |names| if (s.parent == null and func.parent == null and isEnvName(name)) {
            try names.append(c.alloc(), name);
        };
        // A pattern parameter's slot has no name, so two of them never clash.
        if (name.len > 0) if (s.names.get(name)) |d| {
            const old = func.decls.items[d].kind;
            if (func.args_decl == d and kind == .function) {
                @memset(func.code.items[func.args_at..][0..4], @backingInt(Op.nop));
                func.args_decl = null;
                func.decls.items[d].kind = .function;
                return d;
            }
            if (func.args_decl == d and kind == .@"var") return d;
            if (old == .param and (kind == .function or kind == .@"var")) return d;
            if (kind == .@"var" and old == .@"var") return d;
            // A function's top level holds its functions as `var`s, which may repeat. In a block
            // and at a module's top level a function is lexical (ECMA-262 16.2.1.1).
            const holds = s.is_body or s.holds_vars;
            const var_scoped = holds and !(c.is_module and s.parent == null);
            const fn_or_var = (kind == .function or kind == .@"var") and (old == .function or old == .@"var");
            if (fn_or_var and var_scoped) {
                if (kind == .function and func.decls.items[d].global) func.decls.items[d].kind = .function;
                return d;
            }
            return c.fail(c.tok.start, redefinition(s, kind, old));
        };
        // A lexical declaration of the body may not repeat a parameter, including a name a
        // parameter's pattern binds as `let` (ECMA-262 15.2.1).
        if (s.holds_vars and (kind == .let or kind == .@"const") and name.len > 0) {
            if (s.parent.?.names.get(name)) |d| {
                const old = func.decls.items[d].kind;
                const message = redefinition(s, kind, .param);
                if (old == .param or (old == .let and func.args_decl != d)) return c.fail(c.tok.start, message);
            }
        }
        if (name.len > 0) try c.checkLexical(s, name, kind);
        if (func.decls.items.len >= std.math.maxInt(u16) - 1) return c.fail(at, "too many variables");
        const global = s.parent == null and func.parent == null and isEnvName(name) and
            (((c.is_script or c.sloppy_eval) and (kind == .@"var" or kind == .function)) or
                (c.is_script and (kind == .let or kind == .@"const")));
        try func.decls.append(c.alloc(), .{ .name = name, .kind = kind, .global = global });
        const id: u16 = @intCast(func.decls.items.len - 1);
        try s.decls.append(c.alloc(), id);
        if (name.len > 0) try s.names.put(c.alloc(), name, id);
        assert(s.decls.items.len >= s.names.count());
        return id;
    }

    /// Emits a use of `name` and records it to resolve when its scope closes.
    pub fn emitRef(c: *Compiler, name: []const u8, access: Access) Error!void {
        if (std.mem.eql(u8, name, "arguments")) try c.useArguments();
        const op: Op = switch (access) {
            .get => .ref_get,
            .set => .ref_set,
            .typeof => .ref_get,
            .delete => .delete_global,
            .base => unreachable,
        };
        if (c.refs.items.len >= std.math.maxInt(u16)) {
            // Ref indices travel in a u16 operand until resolution.
            return c.fail(c.tok.start, "too many identifier references");
        }
        const index: u16 = @intCast(c.refs.items.len);
        const at = c.here();
        try c.refs.append(c.alloc(), .{ .name = name, .access = access, .func = c.func, .at = at });
        try c.scope.refs.append(c.alloc(), index);
        try c.emitU16(op, index);
        if (access == .typeof) c.func.code.items[at] = @backingInt(Op.typeof_global);
    }

    /// Declares `arguments` in the nearest function that is not an arrow, and fills in the
    /// room its prologue keeps. Top-level code has none, so the name stays a global there.
    fn useArguments(c: *Compiler) Error!void {
        var f = c.func;
        var guard: u32 = 0;
        while (f.is_arrow and guard < 10_000) : (guard += 1) f = f.parent orelse return;
        if (f.is_initializer) return c.fail(c.tok.start, "'arguments' not allowed in class field initializer");
        if (f.parent == null or f.args_at == no_args or f.args_decl != null) return;
        if (f.body.?.names.contains("arguments")) return;
        const d = try c.declare(f.body.?, "arguments", .let, c.tok.start);
        f.args_decl = d;
        const code = f.code.items;
        assert(code[f.args_at] == @backingInt(Op.skip2));
        code[f.args_at] = @backingInt(Op.get_args);
        code[f.args_at + 1] = @backingInt(Op.ref_init);
        std.mem.writeInt(u16, code[f.args_at + 2 ..][0..2], d, .little);
        f.max_depth = @max(f.max_depth, 1);
    }

    /// Records a use of private name `name` at `at`, which the enclosing class checks.
    fn usePrivate(c: *Compiler, name: []const u8, at: u32) Error!void {
        // A lone `#`, as in a misplaced `#!` or `this.# x`, names no field.
        if (name.len < 2) return c.fail(at, "invalid private name");
        if (c.eval_scope != 0) {
            for (c.funcs.items[0].caps.items) |cap| if (same(name, cap.name)) return;
        }
        if (c.privates.items.len == 0) return c.fail(at, c.printMessage("undefined private field '{s}'", .{name}));
        const top = c.privates.items[c.privates.items.len - 1];
        try top.used.append(c.alloc(), .{ .name = name, .at = at });
    }

    /// Declares private name `name` in the innermost class. A name may repeat only as the
    /// other half of a getter and setter pair of the same placement.
    fn declarePrivate(c: *Compiler, name: []const u8, kind: u8, is_static: bool, at: u32) Error!void {
        assert(c.privates.items.len > 0);
        const top = c.privates.items[c.privates.items.len - 1];
        var paired = false;
        for (top.declared.items) |d| {
            if (!std.mem.eql(u8, d.name, name)) continue;
            const pair = d.kind != 0 and kind != 0 and d.kind != kind and d.is_static == is_static;
            if (!pair or paired) return c.fail(at, "private class field is already defined");
            paired = true;
        }
        try top.declared.append(c.alloc(), .{ .name = name, .kind = kind, .is_static = is_static });
        // A getter and setter pair shares one name.
        if (!paired) _ = try c.declare(top.scope, name, .private, at);
    }

    /// Ends the innermost class's private names: a use it does not declare moves to the
    /// enclosing class, and fails at the outermost.
    fn closePrivates(c: *Compiler) Error!void {
        const top = c.privates.pop().?;
        for (top.used.items) |u| {
            const found = for (top.declared.items) |d| {
                if (std.mem.eql(u8, d.name, u.name)) break true;
            } else false;
            if (found) continue;
            if (c.privates.items.len == 0) return c.fail(u.at, c.printMessage("undefined private field '{s}'", .{u.name}));
            try c.privates.items[c.privates.items.len - 1].used.append(c.alloc(), u);
        }
    }

    /// Rejects a `var` that passes a lexical declaration of the same name on its way from the
    /// current scope to `s`, and a lexical declaration in a scope that a `var` of the same name
    /// passed (ECMA-262 14.2.1 and 15.2.1). Records each scope a `var` passes.
    fn checkLexical(c: *Compiler, s: *Scope, name: []const u8, kind: DeclKind) Error!void {
        assert(name.len > 0);
        const block_fn = kind == .function and !s.is_body and !s.holds_vars;
        const lexical = kind == .let or kind == .@"const" or block_fn;
        if (lexical and s.vars.contains(name)) return c.fail(c.tok.start, "invalid redefinition of lexical identifier");
        if (kind != .@"var" or c.scope.func != s.func) return;
        var at = c.scope;
        var guard: u32 = 0;
        while (at != s and guard < 1_000_000) : (guard += 1) {
            if (at.names.get(name)) |d| {
                const old = s.func.decls.items[d].kind;
                const repeats_catch = at.catch_param != null and at.catch_param.? == d;
                if (old != .@"var" and old != .param and !repeats_catch) {
                    return c.fail(c.tok.start, "invalid redefinition of lexical identifier");
                }
            }
            try at.vars.put(c.alloc(), name, {});
            at = at.parent orelse break;
        }
        assert(guard < 1_000_000);
    }

    /// Emits the initialization of declaration `decl` from the top of the stack.
    pub fn emitInit(c: *Compiler, decl: u16) Error!void {
        if (c.eval_environment) |env| {
            const d = c.func.decls.items[decl];
            if (c.func.parent == null and c.func.non_strict and
                (d.kind == .@"var" or (d.kind == .function and c.scope.is_body)))
            {
                if (c.existingVar(d.name)) |cap| return c.emitU16(.set_cap, cap);
                try c.emitU16(.get_cap, env);
                try c.emit(.swap);
                try c.emitU16(.set_field, try c.nameConst(d.name));
                return c.emit(.pop);
            }
        }
        c.func.decls.items[decl].init_at = @intCast(c.func.code.items.len);
        try c.emitU16(.ref_init, decl);
        assert(decl < c.func.decls.items.len);
    }

    // Captures outside the caller's variable environment must not absorb a new var.
    fn existingVar(c: *Compiler, name: []const u8) ?u16 {
        for (c.func.caps.items[0..c.eval_environment.?], 0..) |cap, i| {
            if (same(cap.name, name)) return @intCast(i);
        }
        return null;
    }

    /// Closes the innermost scope: binds the refs to its declarations, moves the others out,
    /// and emits its entry block.
    pub fn closeScope(c: *Compiler) Error!void {
        const s = c.scope;
        assert(s.func == c.func);
        for (s.block_functions.items) |candidate| try c.bindBlockFunction(s, candidate);
        if (s.parent == null and c.eval_environment != null and s.func.non_strict) {
            for (s.decls.items) |id| {
                const d = s.func.decls.items[id];
                if (d.kind == .@"var" or d.kind == .function) _ = s.names.remove(d.name);
            }
        }
        for (s.eval_sites.items) |site| try c.captureScope(s, site);
        for (s.refs.items) |index| try c.resolve(s, index);
        try c.emitEntry(s);
        c.scope = s.parent orelse s;
        if (s.parent == null) assert(s.is_body);
    }

    // Direct eval can name a binding that appears later in the block. Record the same
    // slot descriptors a closure would use, from the innermost scope outwards.
    fn captureScope(c: *Compiler, scope: *Scope, site: *Func) Error!void {
        var path: std.ArrayList(*Func) = .empty;
        var outer = site.parent.?;
        while (outer != scope.func) : (outer = outer.parent.?) try path.append(c.alloc(), outer);
        for (scope.decls.items) |id| {
            const d = &scope.func.decls.items[id];
            if (d.global or !isEnvName(d.name)) continue;
            if (d.kind == .this) {
                if (!same(d.name, new_target) and !site.parent.?.is_arrow and !site.lexical_call) continue;
                d.used = true;
            }
            if (scope.names.get(d.name) != id) continue;
            for (site.caps.items) |cap| {
                if (same(cap.name, d.name)) break;
            } else {
                d.captured = true;
                const lexical = d.kind == .let or d.kind == .@"const";
                try c.evalBinding(site, path.items, .{
                    .name = d.name,
                    .source = id,
                    .resolved = true,
                    .readonly = d.kind == .@"const",
                    .function_name = d.function_name,
                    .catch_binding = scope.catch_param == id,
                    .blocks_var = path.items.len == 0 and (site.in_params or
                        (lexical and scope.func.args_decl != id and scope.catch_param != id)),
                });
            }
        }
        if (scope.with_object != null and scope.names.contains(scope.with_object.?) and
            (!scope.eval_object or path.items.len == 0))
        {
            const name = scope.with_object.?;
            const id = scope.names.get(name).?;
            scope.func.decls.items[id].captured = true;
            try c.evalBinding(site, path.items, .{ .name = name, .source = id, .resolved = true });
        }
        if (scope.parent) |parent| {
            try parent.eval_sites.append(c.alloc(), site);
        } else if (c.eval_scope != 0) {
            for (scope.func.caps.items, 0..) |cap, i| {
                for (site.caps.items) |local| {
                    if (same(local.name, cap.name)) break;
                } else try c.evalBinding(site, path.items, .{ .name = cap.name, .source = @intCast(i), .from_cap = true, .resolved = true, .readonly = cap.readonly, .function_name = cap.function_name });
            }
        }
    }

    fn evalBinding(c: *Compiler, site: *Func, path: []const *Func, binding: Cap) Error!void {
        var cap = binding;
        var depth = path.len;
        while (depth > 0) {
            depth -= 1;
            const f = path[depth];
            for (f.caps.items, 0..) |existing, i| {
                if (same(existing.name, cap.name)) {
                    cap.source = @intCast(i);
                    break;
                }
            } else {
                if (f.caps.items.len >= std.math.maxInt(u16)) return c.fail(f.pos, "too many captures");
                try f.caps.append(c.alloc(), cap);
                cap.source = @intCast(f.caps.items.len - 1);
            }
            cap.from_cap = true;
        }
        if (site.caps.items.len >= std.math.maxInt(u16)) return c.fail(site.pos, "too many captures");
        try site.caps.append(c.alloc(), cap);
        const flags = @as(u8, @intFromBool(binding.catch_binding)) * 8 +
            @as(u8, @intFromBool(binding.function_name)) * 4 +
            @as(u8, @intFromBool(binding.blocks_var)) * 2 + @intFromBool(binding.readonly);
        const value: Const = .{ .number = @floatFromInt(flags) };
        try site.consts.append(c.alloc(), value);
        // A later `addConst` of the same number shares this slot, as the first match.
    }

    // Annex B.3.2 checks the hypothetical var after all lexical declarations are known.
    fn bindBlockFunction(c: *Compiler, body: *Scope, candidate: BlockFunction) Error!void {
        const name = candidate.name;
        var scope = candidate.block.parent.?;
        while (scope != body) : (scope = scope.parent.?) {
            if (scope.names.get(name)) |id| if (scope.catch_param != id) return;
        }
        // FunctionDeclarationInstantiation checks formal names, not the extra implicit
        // arguments binding. Reuse that binding when the block declaration executes.
        const implicit = if (same(name, "arguments")) body.func.args_decl else null;
        if (body.holds_vars) {
            if (body.parent.?.names.get(name)) |id| if (id != implicit) return;
        }
        if (body.parent == null and c.eval_environment != null) {
            for (body.func.caps.items) |cap| {
                if (cap.blocks_var and same(cap.name, name)) return;
            }
        }
        if (body.names.get(name)) |id| switch (body.func.decls.items[id].kind) {
            .@"var", .function => {},
            .let => if (id != implicit) return,
            else => return,
        };
        const d = body.names.get(name) orelse implicit orelse try c.declare(body, name, .@"var", c.tok.start);
        const code = body.func.code.items;
        if (body.parent == null and c.eval_environment != null) {
            // Reuse the eval variable store, including writes to a caller's parameter.
            const end = c.here();
            const depth = c.func.depth;
            c.func.depth = 1;
            try c.emitInit(d);
            const bytes = body.func.code.items;
            assert(bytes.len - end <= 8);
            @memcpy(bytes[candidate.store..][0 .. bytes.len - end], bytes[end..]);
            body.func.code.shrinkRetainingCapacity(end);
            c.func.depth = depth;
            return;
        }
        code[candidate.store] = @backingInt(Op.ref_init);
        std.mem.writeInt(u16, code[candidate.store + 1 ..][0..2], d, .little);
    }

    fn resolve(c: *Compiler, s: *Scope, index: u32) Error!void {
        const ref = c.refs.items[index];
        if (ref.access == .delete) {
            // A lexical reference cannot be deleted. Do not read its value, even in the TDZ.
            const code = ref.func.code.items[ref.at..];
            if (s.names.get(ref.name)) |id| {
                if (!s.func.decls.items[id].global) {
                    code[0] = @backingInt(Op.push_false);
                    @memset(code[1..3], @backingInt(Op.nop));
                    return;
                }
            } else if (s.parent) |parent| return parent.refs.append(c.alloc(), index);
            std.mem.writeInt(u16, code[1..3], try c.withFunc(ref.func, ref.name), .little);
            return;
        }
        if (s.names.get(ref.name)) |d| {
            const decl = &s.func.decls.items[d];
            assert(std.mem.eql(u8, decl.name, ref.name));
            decl.used = true;
            if (decl.global) return c.resolveGlobal(ref);
            if (ref.is_cap) {
                decl.captured = true;
                ref.func.caps.items[ref.cap] = .{ .name = ref.name, .source = d, .resolved = true };
            } else {
                assert(ref.func == s.func);
                const placeholder: Op = @fromBackingInt(ref.func.code.items[ref.at]);
                const is_write = ref.access == .set;
                // Only the checked store distinguishes an assignment from initialization.
                if (is_write and decl.kind == .let and ref.at < decl.init_at) decl.captured = true;
                const op: Op = if (is_write and decl.kind == .@"const") .throw_const_assign else if (placeholder == .typeof_global) .ref_get else placeholder;
                ref.func.code.items[ref.at] = @backingInt(op);
                if (op == .throw_const_assign) {
                    std.mem.writeInt(u16, ref.func.code.items[ref.at + 1 ..][0..2], try c.withFunc(ref.func, ref.name), .little);
                } else std.mem.writeInt(u16, ref.func.code.items[ref.at + 1 ..][0..2], d, .little);
            }
            return;
        }
        if (s.parent == null and c.eval_scope != 0) {
            for (s.func.caps.items, 0..) |cap, i| {
                if (!same(cap.name, ref.name)) continue;
                const capture_index: u16 = @intCast(i);
                if (ref.is_cap) {
                    ref.func.caps.items[ref.cap] = .{ .name = ref.name, .source = capture_index, .from_cap = true, .resolved = true };
                } else {
                    const code = ref.func.code.items;
                    const is_write = ref.access == .set;
                    code[ref.at] = @backingInt(@as(Op, if (is_write) .set_cap else .get_cap));
                    if (is_write) try ref.func.cap_writes.append(c.alloc(), ref.at);
                    std.mem.writeInt(u16, code[ref.at + 1 ..][0..2], capture_index, .little);
                }
                return;
            }
        }
        const parent = s.parent orelse return c.resolveGlobal(ref);
        if (s.is_body) {
            const cap = try c.capture(s.func, ref.name);
            if (ref.is_cap) {
                ref.func.caps.items[ref.cap] = .{ .name = ref.name, .source = cap, .from_cap = true, .resolved = true };
            } else {
                const code = ref.func.code.items;
                const placeholder: Op = @fromBackingInt(code[ref.at]);
                code[ref.at] = @backingInt(@as(Op, if (placeholder == .ref_set) .set_cap else .get_cap));
                if (placeholder == .ref_set) try ref.func.cap_writes.append(c.alloc(), ref.at);
                if (placeholder == .typeof_global) try ref.func.cap_typeofs.append(c.alloc(), ref.at);
                std.mem.writeInt(u16, code[ref.at + 1 ..][0..2], cap, .little);
            }
            return;
        }
        try parent.refs.append(c.alloc(), index);
    }

    /// A constant index for `name` in `func`, the current function or an inner one.
    fn withFunc(c: *Compiler, func: *Func, name: []const u8) Error!u16 {
        const saved = c.func;
        c.func = func;
        defer c.func = saved;
        return c.nameConst(name);
    }

    /// The index of `func`'s capture of `name`, adding it and a ref in the parent's scope that
    /// encloses the function when it is new.
    fn capture(c: *Compiler, func: *Func, name: []const u8) Error!u16 {
        for (func.caps.items, 0..) |cap, i| if (std.mem.eql(u8, cap.name, name)) return @intCast(i);
        if (func.caps.items.len >= std.math.maxInt(u16)) return c.fail(c.tok.start, "too many captures");
        try func.caps.append(c.alloc(), .{ .name = name });
        const cap: u16 = @intCast(func.caps.items.len - 1);
        const outer = func.body.?.parent.?;
        try c.refs.append(c.alloc(), .{ .name = name, .access = .get, .func = func, .at = none, .cap = cap, .is_cap = true });
        try outer.refs.append(c.alloc(), @intCast(c.refs.items.len - 1));
        return cap;
    }

    fn resolveGlobal(c: *Compiler, ref: Ref) Error!void {
        if (ref.is_cap) {
            // A capture of a global: the inner function's ops read the global directly instead.
            return c.globalizeCap(ref.func, ref.cap, ref.name);
        }
        const code = ref.func.code.items;
        const placeholder: Op = @fromBackingInt(code[ref.at]);
        const op: Op = switch (placeholder) {
            .ref_set => .set_global,
            .typeof_global => .typeof_global,
            else => .get_global,
        };
        code[ref.at] = @backingInt(op);
        std.mem.writeInt(u16, code[ref.at + 1 ..][0..2], try c.withFunc(ref.func, ref.name), .little);
    }

    /// Rewrites the capture `cap` of `func`, and of every function that captures it in turn,
    /// into global accesses.
    fn globalizeCap(c: *Compiler, func: *Func, cap: u16, name: []const u8) Error!void {
        func.caps.items[cap].resolved = true;
        func.caps.items[cap].source = std.math.maxInt(u16);
        const name_const = try c.withFunc(func, name);
        var pc: u32 = 0;
        const code = func.code.items;
        while (pc < code.len) {
            const op: Op = @fromBackingInt(code[pc]);
            if ((op == .get_cap or op == .set_cap) and bc.readU16(code, pc + 1) == cap) {
                const is_typeof = std.mem.indexOfScalar(u32, func.cap_typeofs.items, pc) != null;
                const global: Op = if (op == .set_cap) .set_global else if (is_typeof) .typeof_global else .get_global;
                code[pc] = @backingInt(global);
                std.mem.writeInt(u16, code[pc + 1 ..][0..2], name_const, .little);
            }
            pc += bc.size(op);
        }
        for (c.funcs.items) |inner| {
            if (inner.parent != func) continue;
            for (inner.caps.items, 0..) |icap, i| {
                if (icap.resolved and icap.from_cap and icap.source == cap) {
                    try c.globalizeCap(inner, @intCast(i), name);
                }
            }
        }
    }

    /// Emits scope `s`'s entry block: a box for each captured declaration, then each hoisted
    /// function. The scope's entry jump comes here, and the block jumps back after it.
    fn emitEntry(c: *Compiler, s: *Scope) Error!void {
        const imports = if (s.parent == null and s.func.parent == null)
            c.image_bindings.items
        else
            &.{};
        var needed = s.hoisted.items.len > 0 or imports.len > 0;
        for (s.decls.items) |d| {
            const decl = s.func.decls.items[d];
            needed = needed or decl.global or decl.captured or decl.kind == .@"var" or decl.kind == .private;
        }
        assert(s.entry != none);
        if (!needed) {
            c.patchTo(s.entry, s.entry + 4);
            return;
        }
        const over = try c.emitJump(.jump);
        c.patch(s.entry);
        // A catch clause enters with the exception on the stack and closes without it.
        const depth = c.func.depth;
        c.func.depth = s.depth;
        // Link before even declaring session globals. A missing export leaves no bindings.
        for (imports) |binding| {
            try c.emitU16(.push_const, binding.specifier);
            if (binding.name) |name| try c.emitU16(.push_const, name) else try c.emit(.push_null);
            try c.emit(.push_true);
            try c.emit(.import_call);
            if (binding.decl == null) try c.emit(.pop);
        }
        try c.emitEntryOps(s);
        var i = imports.len;
        while (i > 0) {
            i -= 1;
            if (imports[i].decl) |d| try c.emitInit(d);
        }
        try c.emitLoop(s.entry + 4);
        assert(c.func.depth == s.depth);
        c.func.depth = depth;
        c.patch(over);
    }

    fn emitEntryOps(c: *Compiler, s: *Scope) Error!void {
        // A linked module's environment is its closure's captures, which the linker made and
        // filled with its hoisted functions (ECMA-262 16.2.1.6.4, InitializeEnvironment).
        const linked = modules and c.meta.linked and s.parent == null and s.func.parent == null;
        if (s.parent == null and (c.is_script or c.sloppy_eval)) {
            for (s.decls.items) |d| {
                const decl = s.func.decls.items[d];
                if (!decl.global) continue;
                const check: Op = switch (decl.kind) {
                    .function => .check_function,
                    .@"var" => .check_var,
                    else => .check_lexical,
                };
                try c.emitU16(check, try c.nameConst(decl.name));
            }
        }
        for (s.decls.items) |d| {
            const decl = s.func.decls.items[d];
            if (linked and isEnv(decl)) {
                assert(decl.captured);
                try c.emitU16(.env_box, d);
            } else if (decl.global and decl.kind == .function) {
                continue;
            } else if (decl.global and decl.kind == .@"var") {
                try c.emitU16(.declare_global, try c.nameConst(decl.name));
            } else if (decl.global) {
                const create: Op = if (decl.kind == .let) .declare_let else .declare_const;
                try c.emitU16(create, try c.nameConst(decl.name));
            } else if (s.parent == null and c.eval_environment != null and s.func.non_strict and
                (decl.kind == .@"var" or decl.kind == .function))
            {
                // A catch parameter receives the initializer but does not own the var.
                if (c.existingVar(decl.name)) |id| if (!s.func.caps.items[id].catch_binding) continue;
                const key = try c.nameConst(decl.name);
                try c.emitU16(.push_const, key);
                try c.emitU16(.get_cap, c.eval_environment.?);
                try c.emit(.in);
                const present = try c.emitJump(.jump_true);
                try c.emitU16(.get_cap, c.eval_environment.?);
                try c.emit(.push_undefined);
                try c.emitU16(.set_field, key);
                try c.emit(.pop);
                c.patch(present);
            } else if (decl.kind == .@"var") {
                // A captured `var` lives in a box, which the entry makes before it holds
                // `undefined`, or the value of the parameter it repeats (10.2.11 step 28.f).
                if (decl.captured) try c.emitU16(.ref_entry, d);
                const param = if (s.holds_vars) s.parent.?.names.get(decl.name) else null;
                if (param) |pd| try c.emitU16(.ref_get, pd) else try c.emit(.push_undefined);
                try c.emitInit(d);
            } else if (decl.kind != .param and decl.kind != .this) {
                try c.emitU16(.ref_entry, d);
            }
        }
        // Each evaluation of a class makes new private names (ECMA-262 15.7.14 step 7).
        for (s.decls.items) |d| {
            const decl = s.func.decls.items[d];
            if (decl.kind != .private) continue;
            try c.emitU16(.new_private, try c.nameConst(decl.name));
            try c.emitInit(d);
        }
        if (linked) return c.meta.functions.appendSlice(c.alloc(), s.hoisted.items);
        for (s.hoisted.items) |h| {
            try c.emitU16(.make_closure, h.func);
            const decl = s.func.decls.items[h.decl];
            if (decl.global) {
                try c.emitU16(.define_global, try c.nameConst(decl.name));
            } else try c.emitInit(h.decl);
        }
        assert(s.func == c.func);
    }
    pub fn newFunc(c: *Compiler, parent: ?*Func) Error!*Func {
        if (c.funcs.items.len >= std.math.maxInt(u16)) return c.fail(c.tok.start, "too many functions");
        const f = try c.alloc().create(Func);
        f.* = .{ .parent = parent, .index = @intCast(c.funcs.items.len) };
        try c.funcs.append(c.alloc(), f);
        assert(c.funcs.items[f.index] == f);
        return f;
    }

    /// Rewrites `f`'s declaration placeholders into slot and box operations, now that every
    /// scope of `f` has closed and its captures are known.
    pub fn finish(c: *Compiler, f: *Func) Error!void {
        const code = f.code.items;
        if (f.args_decl != null and f.non_strict and f.simple) {
            code[f.args_at] = @backingInt(Op.mapped_args);
            // Only the last occurrence of a duplicate parameter owns a binding.
            for (f.decls.items[0..f.nparams], 0..) |*param, i| {
                if (f.body.?.names.get(param.name) == @as(u16, @intCast(i))) param.captured = true;
            }
        }
        var pc: u32 = 0;
        while (pc < code.len) {
            const op: Op = @fromBackingInt(code[pc]);
            const n = bc.size(op);
            if (n == 3 and isPlaceholder(op)) {
                const d = bc.readU16(code, pc + 1);
                const decl = f.decls.items[d];
                if (decl.global) {
                    // Only initializations name a global declaration here, as `resolve`
                    // turned its other refs into global accesses.
                    assert(op == .ref_init);
                    const global: Op = switch (decl.kind) {
                        .function, .@"var" => .set_global,
                        else => .init_lexical,
                    };
                    code[pc] = @backingInt(global);
                    const name = try c.withFunc(f, decl.name);
                    std.mem.writeInt(u16, code[pc + 1 ..][0..2], name, .little);
                } else code[pc] = @backingInt(slotOp(op, decl));
            }
            pc += n;
        }
        assert(pc == code.len);
        assert(f.code.items.len > 0);
    }

    fn isPlaceholder(op: Op) bool {
        return switch (op) {
            .ref_get, .ref_set, .ref_init, .ref_entry, .ref_copy, .ref_param, .ref_this => true,
            else => false,
        };
    }

    fn slotOp(op: Op, decl: Decl) Op {
        const boxed = decl.captured;
        return switch (op) {
            .ref_get => if (boxed) .get_box else .get_loc,
            .ref_set => if (boxed) .set_box else .set_loc,
            .ref_init => if (boxed) .init_box else .set_loc,
            .ref_entry => if (boxed) .new_box else .hole_slot,
            .ref_copy => if (boxed) .copy_box else .skip2,
            .ref_param => if (boxed) .box_slot else .skip2,
            .ref_this => if (!decl.used) .skip2 else if (std.mem.eql(u8, decl.name, new_target)) .init_new_target else .init_this,
            else => unreachable,
        };
    }

    /// Writes every function into the heap, inner functions first so each constant that names
    /// a function finds its code cell. Returns the top function's cell.
    pub fn write(c: *Compiler) Error!u32 {
        const cells = try c.writeCells();
        return cells[0];
    }

    /// Writes every function into the heap and returns their code cells, by function index.
    fn writeCells(c: *Compiler) Error![]u32 {
        // Only a global reference may be unresolvable before the right-hand side runs.
        for (c.refs.items) |ref| {
            if (ref.lhs == none) continue;
            const code = ref.func.code.items;
            if (code[ref.at] != @backingInt(Op.set_global)) continue;
            assert(code[ref.at - 1] == @backingInt(Op.dup));
            code[ref.lhs] = @backingInt(Op.has_global);
            @memcpy(code[ref.lhs + 1 ..][0..2], code[ref.at + 1 ..][0..2]);
            code[ref.at - 1] = @backingInt(Op.resolved_write);
        }
        const cells = try c.alloc().alloc(u32, c.funcs.items.len);
        var i = c.funcs.items.len;
        while (i > 0) {
            i -= 1;
            cells[i] = try c.writeFunc(c.funcs.items[i], cells);
        }
        assert(cells[0] != 0);
        return cells;
    }

    /// Turns each write of a capture that resolves to a `const` into `throw_const_assign`.
    fn patchConstCaps(c: *Compiler, f: *Func) Error!void {
        for (f.cap_writes.items) |at| {
            // `globalizeCap` turned a write of a capture that names a global into `set_global`.
            if (f.code.items[at] == @backingInt(Op.set_global)) continue;
            assert(f.code.items[at] == @backingInt(Op.set_cap));
            const index = std.mem.readInt(u16, f.code.items[at + 1 ..][0..2], .little);
            switch (captureWrite(f, index)) {
                .write => continue,
                .ignore => {
                    f.code.items[at] = @backingInt(Op.pop);
                    @memset(f.code.items[at + 1 ..][0..2], @backingInt(Op.nop));
                    continue;
                },
                .reject => {},
            }
            const name = try c.withFunc(f, f.caps.items[index].name);
            f.code.items[at] = @backingInt(Op.throw_const_assign);
            std.mem.writeInt(u16, f.code.items[at + 1 ..][0..2], name, .little);
        }
    }

    /// Named function expressions have a non-strict immutable binding (ECMA-262 15.2.5).
    fn captureWrite(f: *Func, index: u16) enum { write, ignore, reject } {
        var func = f;
        var i = index;
        var depth: u32 = 0;
        while (depth < 1 << 16) : (depth += 1) {
            const cap = func.caps.items[i];
            if (!cap.resolved or cap.source == std.math.maxInt(u16)) return .write;
            if (func.parent == null) {
                if (cap.function_name and f.non_strict) return .ignore;
                return if (cap.readonly) .reject else .write;
            }
            const outer = func.body.?.parent.?.func;
            if (!cap.from_cap) {
                const d = outer.decls.items[cap.source];
                if (d.function_name and f.non_strict) return .ignore;
                return if (d.kind == .@"const") .reject else .write;
            }
            func = outer;
            i = cap.source;
        }
        unreachable;
    }

    fn writeFunc(c: *Compiler, f: *Func, cells: []const u32) Error!u32 {
        // A declaration later in the body shadows the outer object environment even
        // before the declaration runs. Only the ordinary lexical fallback may execute.
        for (f.lookups.items) |lookup| {
            var scope = lookup.scope;
            while (scope != lookup.env) : (scope = scope.parent.?) {
                if (!scope.names.contains(lookup.name)) continue;
                const delta = lookup.miss - lookup.skip - 4;
                std.mem.writeInt(u32, f.code.items[lookup.skip..][0..4], delta, .little);
                break;
            }
        }
        try c.patchConstCaps(f);
        try peephole.optimize(c.alloc(), &f.code, &f.lines);
        const regs = @import("registers.zig");
        const heap = c.heap;
        const len: u32 = @intCast(f.code.items.len);
        const slots: u16 = @intCast(f.decls.items.len);
        const code = try heap.rawCell(.bytes, len + regs.size(len, slots + f.max_depth));
        const data = heap.rawMut(u8, code);
        regs.lower(c.alloc(), f.code.items, data[len..], slots, f.max_depth) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCode => return c.fail(f.pos, "invalid register window"),
        };
        @memcpy(data[0..len], f.code.items);
        heap.headerMut(code).len = len;
        const consts = try heap.rawCell(.values, @intCast(f.consts.items.len * 8));
        for (f.consts.items, 0..) |k, j| {
            const v: Value = switch (k) {
                .number => |x| Value.number(x),
                .template_site => blk: {
                    // A null prototype keeps the site's private slot off user prototypes.
                    const site = try heap.alloc(.object, @sizeOf(heap_mod.Object) - 16);
                    heap.objMut(site).class = .plain;
                    heap.objMut(site).value = .undefined;
                    break :blk Value.object(site);
                },
                .bigint => |m| blk: {
                    const cell = try heap.rawCell(.bytes, @intCast(@max(m.len, 1) * 4));
                    @memcpy(heap.rawMut(u32, cell)[0..m.len], m);
                    heap.headerMut(cell).len = @intCast(m.len * 4);
                    break :blk Value.bigint(cell);
                },
                .string => |s| Value.string(try c.share(try heap.utf16(s))),
                .func => |index| Value.object(cells[index]),
                .regexp => |r| blk: {
                    const cell = try heap.rawCell(.bytes, @intCast(r.program.len));
                    @memcpy(heap.rawMut(u8, cell)[0..r.program.len], r.program);
                    heap.headerMut(cell).len = @intCast(r.program.len);
                    break :blk Value.object(cell);
                },
            };
            heap.rawMut(Value, consts)[j] = v;
        }
        heap.headerMut(consts).len = @intCast(f.consts.items.len * 8);
        const caps = try heap.rawCell(.bytes, @intCast(f.caps.items.len * 4));
        for (f.caps.items, 0..) |cap, j| {
            const desc: u32 = if (!cap.resolved or cap.source == std.math.maxInt(u16)) none else if (cap.from_cap) (@as(u32, cap.source) << 1) | 1 else @as(u32, cap.source) << 1;
            heap.rawMut(u32, caps)[j] = desc;
        }
        const lines = try heap.rawCell(.bytes, @intCast(f.lines.items.len * 4));
        @memcpy(heap.rawMut(u32, lines)[0..f.lines.items.len], f.lines.items);
        heap.headerMut(lines).len = @intCast(f.lines.items.len * 4);
        const name = try c.share(try heap.utf16(f.name));
        const names = try heap.rawCell(.values, @intCast((f.decls.items.len + f.caps.items.len) * 8));
        heap.headerMut(names).len = @intCast((f.decls.items.len + f.caps.items.len) * 8);
        for (heap.rawMut(Value, names)) |*v| v.* = .undefined;
        for (f.decls.items, 0..) |d, j| {
            heap.rawMut(Value, names)[j] = Value.string(try c.share(try heap.utf8(d.name)));
        }
        for (f.caps.items, 0..) |cap, j| {
            const text = try c.share(try heap.utf8(cap.name));
            heap.rawMut(Value, names)[f.decls.items.len + j] = Value.string(text);
        }
        const at = try heap.alloc(.code, @sizeOf(heap_mod.Code) - 16);
        const cell = heap.codeMut(at);
        cell.* = .{
            .header = cell.header,
            .code = code,
            .consts = consts,
            .caps = caps,
            .lines = lines,
            .name = name,
            .nparams = f.nparams,
            .nslots = slots,
            .ncaps = @intCast(f.caps.items.len),
            .flags = @as(u16, @intFromBool(f.is_async and !f.is_generator)) |
                (@as(u16, @intFromBool(f.is_arrow)) << 1) |
                (@as(u16, @intFromBool(f.has_rest)) << 2) | (@as(u16, @intFromBool(f.is_method)) << 3) |
                (@as(u16, @intFromBool(f.is_class)) << 4) | (@as(u16, @intFromBool(f.is_derived)) << 5) |
                (@as(u16, @intFromBool(f.is_generator)) << 6) | (@as(u16, @intFromBool(f.is_named)) << 7) |
                (@as(u16, @intFromBool(f.args_decl != null)) << 8) |
                (@as(u16, @intFromBool(f.is_async and f.is_generator)) << 9) |
                (@as(u16, @intFromBool(f.lexical_super)) << 11) |
                (@as(u16, @intFromBool(f.lexical_call or
                    (f.is_derived and f.decls.items[f.this_decl.?].captured))) << 12),
            .stack = f.max_depth,
            .source = c.source,
            .names = names,
            .length = f.length,
            .pos = f.pos,
            .text_start = f.text_start,
            .text_end = f.text_end,
            .text = c.text_cell,
        };
        // Only an eval site's metadata needs the enclosing field restriction.
        if (f.is_initializer and !f.is_method) cell.flags |= 1 << 13;
        if (f.non_strict) {
            cell.flags |= 1 << 14;
            if (f.parent != null and !f.is_arrow) cell.flags |= 1 << 10;
        }
        return at;
    }
};

/// What an expression left unread: a name, a field of the object on the stack, or an element
/// of the object and key on the stack. A `value` is already on the stack.
const Target = union(enum) {
    value,
    call_result,
    name: struct { name: []const u8, at: u32, grouped: bool = false, resolved: bool = false },
    field: u16,
    elem,
    /// Parentheses preserve the receiver, but end the short-circuit region.
    optional: struct { field: ?u16, exits: []const u32 },
    /// `obj.#name`, with the object on the stack. The name resolves to the hidden binding that
    /// holds its private symbol.
    private: []const u8,
    /// The raw property key and the home object's prototype, in evaluation order.
    super_field,
};

const Prec = enum(u8) {
    none,
    coalesce,
    @"or",
    @"and",
    bor,
    bxor,
    band,
    equality,
    relational,
    shift,
    additive,
    multiplicative,
    exponent,
};

const BinOp = struct { text: []const u8, prec: Prec, op: Op };

const binops = [_]BinOp{
    .{ .text = "??", .prec = .coalesce, .op = .nop },
    .{ .text = "||", .prec = .@"or", .op = .nop },
    .{ .text = "&&", .prec = .@"and", .op = .nop },
    .{ .text = "|", .prec = .bor, .op = .bor },
    .{ .text = "^", .prec = .bxor, .op = .bxor },
    .{ .text = "&", .prec = .band, .op = .band },
    .{ .text = "==", .prec = .equality, .op = .eq },
    .{ .text = "!=", .prec = .equality, .op = .ne },
    .{ .text = "===", .prec = .equality, .op = .seq },
    .{ .text = "!==", .prec = .equality, .op = .sne },
    .{ .text = "<", .prec = .relational, .op = .lt },
    .{ .text = ">", .prec = .relational, .op = .gt },
    .{ .text = "<=", .prec = .relational, .op = .le },
    .{ .text = ">=", .prec = .relational, .op = .ge },
    .{ .text = "instanceof", .prec = .relational, .op = .instanceof },
    .{ .text = "in", .prec = .relational, .op = .in },
    .{ .text = "<<", .prec = .shift, .op = .shl },
    .{ .text = ">>", .prec = .shift, .op = .sar },
    .{ .text = ">>>", .prec = .shift, .op = .shr },
    .{ .text = "+", .prec = .additive, .op = .add },
    .{ .text = "-", .prec = .additive, .op = .sub },
    .{ .text = "*", .prec = .multiplicative, .op = .mul },
    .{ .text = "/", .prec = .multiplicative, .op = .div },
    .{ .text = "%", .prec = .multiplicative, .op = .mod },
    .{ .text = "**", .prec = .exponent, .op = .pow },
};

const compound = [_]struct { []const u8, Op }{
    .{ "+=", .add },   .{ "-=", .sub },  .{ "*=", .mul },  .{ "/=", .div },
    .{ "%=", .mod },   .{ "**=", .pow }, .{ "<<=", .shl }, .{ ">>=", .sar },
    .{ ">>>=", .shr }, .{ "&=", .band }, .{ "|=", .bor },  .{ "^=", .bxor },
};

const strict_words = [_][]const u8{
    "yield", "let", "static", "implements", "interface", "package", "private", "protected", "public",
};

const reserved = [_][]const u8{
    "break",      "case",    "catch", "class",    "const", "continue", "debugger",
    "default",    "delete",  "do",    "else",     "enum",  "export",   "extends",
    "false",      "finally", "for",   "function", "if",    "import",   "in",
    "instanceof", "new",     "null",  "return",   "super", "switch",   "this",
    "throw",      "true",    "try",   "typeof",   "var",   "void",     "while",
    "with",
} ++ strict_words;

/// Whether `await` is a keyword where the parser is: in a module or an async function
/// (ECMA-262 13.1.1, the `[Await]` parameter).
fn awaitReserved(c: *const Compiler) bool {
    return c.is_module or c.func.is_async or c.func.await_head or c.func.static_block;
}

fn isReserved(name: []const u8) bool {
    for (reserved) |r| if (same(r, name)) return true;
    return false;
}

/// Whether an operand can follow the word `name`, so a `/` after it starts a regular expression.
/// Sloppy code can bind the strict words, and `yield` stays an operator in every scan, since a
/// skipped generator can hold one.
fn startsOperand(name: []const u8) bool {
    if (same(name, "yield")) return true;
    for (strict_words) |word| if (same(name, word)) return false;
    for ([_][]const u8{ "this", "null", "true", "false" }) |word| if (same(name, word)) return false;
    return isReserved(name);
}

/// Whether two token texts are equal. Most comparisons differ in length or first byte, which
/// this checks inline before comparing the rest.
/// Whether strict code may not bind or assign `name`: `eval` and `arguments`.
fn strictReserved(name: []const u8) bool {
    return same(name, "eval") or same(name, "arguments") or isReserved(name);
}

inline fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len == 0) return true;
    if (a[0] != b[0]) return false;
    return std.mem.eql(u8, a[1..], b[1..]);
}

/// Lexer and token state, saved to look ahead and restored after. `diag_clear` records whether
/// no diagnostic was set at the save, which `forget` restores after a failed lookahead.
const Saved = struct { lex: lexer.Lexer, tok: Token, prev_end: u32, word: []const u8, diag_clear: bool };

/// Erasable cell syntax only. Types move the lexer, never the emitter or scope.
/// In particular no enum, namespace or parameter property may create a runtime value.
const Ts = struct {
    // Assertions preserve inferred names without extending Function.toString().
    fn assertion(p: Parser) Error!void {
        const before = p.c.prev_end;
        try p.advance();
        try read(p);
        if (p.c.hinted) |*hint| {
            if (onlyParens(p.c.lex.src[hint.end..before])) hint.end = p.c.prev_end;
        }
    }

    fn annotation(p: Parser) Error!void {
        if (try p.eat(":")) try read(p);
    }

    fn parameterType(p: Parser, rest: bool) Error!void {
        const optional = !rest and try p.eat("?");
        try annotation(p);
        if (optional and p.is("=")) return p.unexpected();
    }

    fn isDeclaration(p: Parser) bool {
        if (!p.is("type") and !p.is("interface") and !p.is("declare")) return false;
        var lex = p.c.lex;
        const name = lex.next();
        return !name.newline and name.kind == .ident;
    }

    fn declarationItem(p: Parser) Error!void {
        if (try p.eat("declare")) return ambient(p);
        const alias = p.is("type");
        try p.advance();
        _ = try p.identName();
        if (p.is("<")) try parameters(p);
        if (alias) {
            try p.expect("=");
            try read(p);
            return p.semicolon();
        }
        if (try p.eat("extends")) {
            while (true) {
                try read(p);
                if (!try p.eat(",")) break;
            }
        }
        if (!p.is("{")) return p.unexpected();
        try read(p);
    }

    fn ambient(p: Parser) Error!void {
        if (p.is("var") or p.is("let") or (p.is("const") and !nextIs(p, "enum"))) {
            try p.advance();
            while (true) {
                _ = try p.bindingName();
                try annotation(p);
                if (!try p.eat(",")) break;
            }
            return p.semicolon();
        }
        if (try p.eat("function")) {
            _ = try p.bindingName();
            if (!try signature(p)) return p.unexpected();
            return;
        }
        if (try p.eat("class")) {
            _ = try p.bindingName();
            if (p.is("<")) try parameters(p);
            if (try p.eat("extends")) try read(p);
            try implements(p);
            if (!p.is("{")) return p.unexpected();
            return read(p);
        }
        if (try p.eat("const")) try p.expect("enum") else if (try p.eat("global")) {
            return skipBlock(p);
        } else if (!try p.eat("enum") and !try p.eat("namespace") and !try p.eat("module")) {
            return p.unexpected();
        }
        if (p.c.tok.kind == .string) try p.advance() else _ = try p.identName();
        try skipBlock(p);
    }

    fn implements(p: Parser) Error!void {
        if (!try p.eat("implements")) return;
        while (true) {
            try read(p);
            if (!try p.eat(",")) return;
        }
    }

    /// Probe a signature before a function allocates slots or emits parameter initializers.
    fn signature(p: Parser) Error!bool {
        const saved = p.save();
        const ok = signatureOnly(p) catch |err| switch (err) {
            error.Syntax => false,
            else => return err,
        };
        if (!ok) {
            p.restore(saved);
            p.forget(saved);
        }
        return ok;
    }

    fn signatureOnly(p: Parser) Error!bool {
        if (p.is("<")) try parameters(p);
        try p.expect("(");
        while (!p.is(")")) {
            const rest = try p.eat("...");
            _ = try p.identName();
            try parameterType(p, rest);
            if (!try p.eat(",")) break;
        }
        try p.expect(")");
        try annotation(p);
        if (p.is("{")) return false;
        try p.semicolon();
        return true;
    }

    fn fieldType(p: Parser) Error!void {
        if (!try p.eat("?")) _ = try p.eat("!");
        try annotation(p);
    }

    fn modifiers(p: Parser) Error!bool {
        var erased = false;
        while (p.is("readonly") or p.is("override") or p.is("declare") or p.is("abstract") or
            p.is("public") or p.is("private") or p.is("protected"))
        {
            if (!modifier(p)) break;
            erased = erased or p.is("declare") or p.is("abstract");
            try p.advance();
        }
        return erased;
    }

    fn indexSignature(p: Parser) Error!bool {
        if (!p.is("[")) return false;
        const saved = p.save();
        try p.advance();
        if (p.c.tok.kind != .ident or !nextIs(p, ":")) {
            p.restore(saved);
            return false;
        }
        try p.advance();
        try p.advance();
        try read(p);
        try p.expect("]");
        try p.expect(":");
        try read(p);
        try p.semicolon();
        return true;
    }

    /// `import type from 'x'` imports a value named type. Leave it to the loader.
    fn moduleItemAhead(p: Parser, importing: bool) Error!bool {
        const saved = p.save();
        try p.advance();
        if (!importing and isDeclaration(p)) {
            try declarationItem(p);
            return true;
        }
        if (!try p.eat("type") or (importing and p.is("from") and !nextIs(p, "from"))) {
            p.restore(saved);
            return false;
        }
        const star = try p.eat("*");
        if (star) {
            if (importing or p.is("as")) {
                try p.expect("as");
                _ = try p.identName();
            }
        } else if (try p.eat("{")) {
            while (!p.is("}")) {
                _ = try p.identName();
                if (try p.eat("as")) _ = try p.identName();
                if (!try p.eat(",")) break;
            }
            try p.expect("}");
        } else if (importing) {
            _ = try p.identName();
        } else return p.unexpected();
        if (importing or star or p.is("from")) {
            try p.expect("from");
            if (p.c.tok.kind != .string) return p.unexpected();
            try p.advance();
        }
        try p.semicolon();
        return true;
    }

    fn parameters(p: Parser) Error!void {
        try p.expect("<");
        while (true) {
            _ = try p.eat("in");
            if (p.is("out") and !nextIs(p, ">") and !nextIs(p, ",")) try p.advance();
            _ = try p.eat("const");
            _ = try p.identName();
            if (try p.eat("extends")) try read(p);
            if (try p.eat("=")) try read(p);
            if (!try p.eat(",") or p.is(">")) break;
        }
        try closeAngle(p);
    }

    /// Commit at calls, tags and expression boundaries, never before a right operand.
    fn callTypes(p: Parser) Error!void {
        if (comparison(p)) return;
        const saved = p.save();
        const call_follows = typeArguments(p) catch |err| switch (err) {
            error.Syntax => false,
            else => return err,
        };
        if (!call_follows) {
            p.restore(saved);
            p.forget(saved);
        }
    }

    /// In `a < b < c`, one scan rules out every opener instead of probing each suffix.
    /// Stop at anything that could quote a delimiter or nest it. Each `>` can close
    /// at most one `<`. Keep the first possible match and everything after it.
    fn comparison(p: Parser) bool {
        const c = p.c;
        const start = c.tok.start;
        if (start >= c.comparisons.start and start < c.comparisons.end) return true;
        const src = c.lex.src;
        var at = c.tok.end;
        const limit = at +| (max_depth * 4);
        var depth: u32 = 1;
        var closed = false;
        while (at < src.len) : (at += 1) {
            if (at == limit) return false;
            switch (src[at]) {
                ';', ')', ']', '}' => break,
                '(', '[', '{', '/', '\'', '"', '`' => return false,
                '<' => depth += 1,
                '>' => {
                    depth -= 1;
                    if (depth == 0) return false;
                    closed = true;
                },
                else => {},
            }
        }
        var end = at;
        if (closed) {
            var right: u32 = 0;
            while (at > start) {
                at -= 1;
                if (src[at] == '>') right += 1;
                if (src[at] == '<' and right > 0) {
                    right -= 1;
                    end = at;
                }
            }
        }
        assert(start < end);
        assert(end <= src.len);
        c.comparisons = .{ .start = start, .end = end };
        return true;
    }

    fn typeArguments(p: Parser) Error!bool {
        try p.expect("<");
        while (true) {
            try read(p);
            if (!try p.eat(",")) break;
        }
        try p.expect(">");
        return p.is("(") or p.is(";") or p.is(")") or p.is(",") or p.is("]") or
            p.is("}") or p.c.tok.kind == .eof or p.c.tok.kind == .template_full or
            p.c.tok.kind == .template_head;
    }

    /// Rescan the suffix of `>>`, `>=` or `>>=` as an ordinary token.
    fn closeAngle(p: Parser) Error!void {
        const c = p.c;
        if (c.tok.kind != .punct or p.text()[0] != '>') return p.unexpected();
        c.tok.end = c.tok.start + 1;
        c.lex.at = c.tok.end;
        try p.advance();
    }

    fn label(p: Parser) Error!bool {
        if (p.c.tok.kind != .ident or (!nextIs(p, ":") and !nextIs(p, "?"))) return false;
        const saved = p.save();
        try p.advance();
        _ = try p.eat("?");
        if (try p.eat(":")) return true;
        p.restore(saved);
        return false;
    }

    fn typeHead(p: Parser) Error!void {
        if (p.is("|") or p.is("&")) try p.advance();
        while (p.is("readonly") or p.is("typeof") or p.is("keyof") or
            (p.is("unique") and nextIs(p, "symbol")) or (p.is("abstract") and nextIs(p, "new")))
            try p.advance();
        if (try p.eat("-")) {
            if (p.c.tok.kind != .number and p.c.tok.kind != .bigint) return p.unexpected();
        }
        if (try p.eat("new")) {
            if (!p.is("(") and !p.is("<")) return p.unexpected();
        }
        if (try p.eat("<")) {
            while (true) {
                _ = try p.identName();
                if (!try p.eat(",")) break;
            }
            try closeAngle(p);
            if (!p.is("(")) return p.unexpected();
        }
    }

    fn reference(p: Parser) Error!bool {
        if (p.is("asserts") and !nextIs(p, ")")) try p.advance();
        const infer = try p.eat("infer");
        const name = try p.identName();
        if (same(name, "import")) {
            try p.expect("(");
            if (p.c.tok.kind != .string) return p.unexpected();
            try p.advance();
            try p.expect(")");
        }
        while (try p.eat(".")) _ = try p.identName();
        if (infer and try p.eat("extends")) return true;
        return !p.c.tok.newline and try p.eat("is");
    }

    const Types = struct {
        frames: [max_depth]u8 = undefined,
        n: u32 = 0,

        fn push(s: *Types, p: Parser, tag: u8) Error!void {
            if (s.n == max_depth) return p.c.fail(p.c.tok.start, "type nesting limit");
            s.frames[s.n] = tag;
            s.n += 1;
        }

        fn top(s: *Types) u8 {
            return if (s.n == 0) 0 else s.frames[s.n - 1];
        }

        fn field(s: *Types, p: Parser) Error!void {
            if (p.is("+") or p.is("-")) {
                try p.advance();
                try p.expect("readonly");
            }
            if (modifier(p) and (p.is("readonly") or p.is("get") or p.is("set")))
                try p.advance();
            if (try p.eat("[")) {
                _ = try p.identName();
                if (!try p.eat(":")) try p.expect("in");
                return s.push(p, 'k');
            }
            if (!p.is("(") and !p.is("<")) {
                switch (p.c.tok.kind) {
                    .string, .number, .ident, .escaped_ident => try p.advance(),
                    else => return p.unexpected(),
                }
                _ = try p.eat("?");
            }
            if (p.is("(") or p.is("<")) return s.push(p, 'm');
            try p.expect(":");
        }

        fn begin(s: *Types, p: Parser) Error!bool {
            if (s.n == max_depth) return p.c.fail(p.c.tok.start, "type nesting limit");
            try typeHead(p);
            if (try p.eat("{")) {
                if (try p.eat("}")) return false;
                try s.push(p, '{');
                try s.field(p);
                return true;
            }
            if (try p.eat("[")) {
                if (try p.eat("]")) return false;
                try s.push(p, '[');
                _ = try p.eat("...");
                _ = try label(p);
                return true;
            }
            if (try p.eat("(")) {
                if (try p.eat(")")) return s.signatureEnd(p);
                const rest = try p.eat("...");
                const named = try label(p);
                try s.push(p, if (rest or named) 'f' else '(');
                return true;
            }
            switch (p.c.tok.kind) {
                .ident, .escaped_ident => {
                    const name = p.text();
                    if (try reference(p)) return true;
                    if (!p.c.tok.newline and p.is("<") and !primitive(name)) {
                        try p.advance();
                        try s.push(p, '<');
                        return true;
                    }
                },
                .template_head => {
                    try s.push(p, '`');
                    try p.advance();
                    return true;
                },
                .number, .bigint, .string, .template_full => try p.advance(),
                else => return p.unexpected(),
            }
            return false;
        }

        fn signatureEnd(s: *Types, p: Parser) Error!bool {
            if (s.top() == 'm') {
                s.n -= 1;
                return p.eat(":");
            }
            try p.expect("=>");
            return true;
        }

        fn finish(s: *Types, p: Parser) Error!bool {
            const tag = s.top();
            s.n -= 1;
            switch (tag) {
                '{' => {
                    if (!try separator(p)) return p.unexpected();
                    if (try p.eat("}")) return false;
                    try s.push(p, '{');
                    try s.field(p);
                    return true;
                },
                'k', 'r' => {
                    if (tag == 'k' and try p.eat("as")) {
                        try s.push(p, 'r');
                        return true;
                    }
                    try p.expect("]");
                    if (p.is("+") or p.is("-")) try p.advance();
                    _ = try p.eat("?");
                    try p.expect(":");
                    return true;
                },
                '?' => {
                    try p.expect("?");
                    try s.push(p, ':');
                    return true;
                },
                ':' => {
                    try p.expect(":");
                    return true;
                },
                '`' => {
                    if (!p.is("}")) return p.unexpected();
                    p.c.tok = p.c.lex.template();
                    const more = p.c.tok.kind == .template_head;
                    if (!more and p.c.tok.kind != .template_full) return p.unexpected();
                    if (more) try s.push(p, '`');
                    try p.advance();
                    return more;
                },
                'i' => try p.expect("]"),
                'm' => return p.unexpected(),
                else => return s.listEnd(p, tag),
            }
            return false;
        }

        fn listEnd(s: *Types, p: Parser, tag: u8) Error!bool {
            if (tag == '[') _ = try p.eat("?");
            if (try p.eat(",") and !(tag == '[' and p.is("]")) and !(tag == 'f' and p.is(")"))) {
                try s.push(p, tag);
                if (tag != '<') {
                    _ = try p.eat("...");
                    _ = try label(p);
                }
                return true;
            }
            if (tag == '<') try closeAngle(p) else if (tag == '[') try p.expect("]") else {
                try p.expect(")");
                if (tag == 'f' or s.top() == 'm') return s.signatureEnd(p);
            }
            return false;
        }
    };

    fn modifier(p: Parser) bool {
        if (p.c.tok.kind != .ident) return false;
        var lex = p.c.lex;
        const t = lex.next();
        if (t.newline) return false;
        return t.kind == .ident or t.kind == .private_name or t.kind == .string or
            t.kind == .number or nextIs(p, "[") or nextIs(p, "*");
    }

    fn separator(p: Parser) Error!bool {
        return try p.eat(";") or try p.eat(",") or p.is("}") or p.c.tok.newline;
    }

    /// In `x as number < y`, the primitive can take no type arguments.
    fn primitive(name: []const u8) bool {
        const names = [_][]const u8{
            "any",    "never",   "unknown", "undefined", "object", "number",
            "string", "boolean", "bigint",  "symbol",    "void",   "null",
            "const",
        };
        for (names) |word| if (same(word, name)) return true;
        return false;
    }

    /// The stack holds the continuation after each nested type. Every iteration
    /// consumes a token or pops one of at most `max_depth` entries.
    fn read(p: Parser) Error!void {
        var stack: Types = .{};
        while (true) {
            if (try stack.begin(p)) continue;
            while (true) {
                if (!p.c.tok.newline and try p.eat("[")) {
                    if (try p.eat("]")) continue;
                    try stack.push(p, 'i');
                    break;
                }
                if (try p.eat("|") or try p.eat("&")) break;
                if (!p.c.tok.newline and try p.eat("extends")) {
                    try stack.push(p, '?');
                    break;
                }
                if (stack.n == 0) return;
                if (try stack.finish(p)) break;
            }
        }
    }
};

const Parser = struct {
    c: *Compiler,

    fn text(p: Parser) []const u8 {
        if (p.c.tok.kind == .escaped_ident) return p.c.word;
        const raw = p.c.lex.src[p.c.tok.start..p.c.tok.end];
        // A private name with escapes reads as its decoded text (ECMA-262 15.7.1, StringValue).
        if (p.c.tok.kind == .private_name and std.mem.indexOfScalar(u8, raw, '\\') != null) {
            return p.c.word;
        }
        return raw;
    }

    fn is(p: Parser, s: []const u8) bool {
        const k = p.c.tok.kind;
        return (k == .punct or k == .ident) and same(p.text(), s);
    }

    fn advance(p: Parser) Error!void {
        if (typescript and p.c.typed) {
            if (p.c.type_work == 0) return p.c.fail(p.c.tok.start, "type syntax too complex");
            p.c.type_work -= 1;
        }
        p.c.prev_end = p.c.tok.end;
        p.c.tok = p.c.lex.next();
        if (p.c.tok.kind == .invalid) return p.c.fail(p.c.tok.start, p.c.tok.message);
        assert(p.c.tok.end >= p.c.tok.start);
        if (p.c.tok.kind == .escaped_ident) p.c.word = try decodeIdent(p.c, p.c.tok);
        if (p.c.tok.kind == .private_name) try p.decodePrivate();
    }

    /// Decodes the escapes of the private name at the current token into `word`, with its `#`.
    fn decodePrivate(p: Parser) Error!void {
        const t = p.c.tok;
        assert(t.kind == .private_name);
        if (std.mem.indexOfScalar(u8, p.c.lex.src[t.start..t.end], '\\') == null) return;
        const name = try decodeIdent(p.c, .{
            .kind = .escaped_ident,
            .start = t.start + 1,
            .end = t.end,
            .newline = false,
        });
        const word = try p.c.alloc().alloc(u8, name.len + 1);
        word[0] = '#';
        @memcpy(word[1..], name);
        p.c.word = word;
        assert(p.c.word.len > 1);
    }

    fn eat(p: Parser, s: []const u8) Error!bool {
        if (!p.is(s)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: Parser, s: []const u8) Error!void {
        if (try p.eat(s)) return;
        return p.unexpected();
    }

    /// Reports an unexpected token at the current position.
    fn unexpected(p: Parser) Error {
        const c = p.c;
        const message: []const u8 = switch (c.tok.kind) {
            .eof => "Unexpected end of input",
            .number, .bigint => "Unexpected number",
            .string => "Unexpected string",
            .template_full, .template_head => "Unexpected string template",
            .regexp => "Unexpected regexp",
            .ident, .escaped_ident => if (isReserved(p.text()))
                c.printMessage("Unexpected token '{s}'", .{p.text()})
            else
                c.printMessage("Unexpected identifier '{s}'", .{p.text()}),
            else => c.printMessage("Unexpected token '{s}'", .{p.text()}),
        };
        return c.fail(c.tok.start, message);
    }

    /// The diagnostic for a reserved word written with escapes where a name is expected.
    fn escapedReserved(p: Parser) Error {
        const c = p.c;
        assert(c.tok.kind == .escaped_ident);
        return c.fail(c.tok.start, c.printMessage("'{s}' is a reserved identifier", .{p.text()}));
    }

    /// The diagnostic for a token that cannot start an expression.
    fn unexpectedInExpression(p: Parser) Error {
        const c = p.c;
        return c.fail(c.tok.start, c.printMessage("unexpected token in expression: '{s}'", .{p.text()}));
    }

    fn save(p: Parser) Saved {
        return .{
            .lex = p.c.lex,
            .tok = p.c.tok,
            .prev_end = p.c.prev_end,
            .word = p.c.word,
            .diag_clear = p.c.diag.message.len == 0,
        };
    }

    fn restore(p: Parser, s: Saved) void {
        p.c.lex = s.lex;
        p.c.tok = s.tok;
        p.c.prev_end = s.prev_end;
        p.c.word = s.word;
    }

    /// Drops the diagnostic a failed lookahead from `s` set, so a later error reports itself.
    fn forget(p: Parser, s: Saved) void {
        if (s.diag_clear) p.c.diag.* = .{};
        if (s.diag_clear) assert(p.c.diag.message.len == 0);
    }

    /// Ends a statement: a semicolon, or automatic insertion before a newline, `}`, or the end.
    fn semicolon(p: Parser) Error!void {
        if (try p.eat(";")) return;
        if (p.is("}") or p.c.tok.kind == .eof or p.c.tok.newline) return;
        return p.c.fail(p.c.tok.start, "expecting ';'");
    }

    fn identName(p: Parser) Error![]const u8 {
        const k = p.c.tok.kind;
        if (k != .ident and k != .escaped_ident) return p.unexpected();
        const name = p.text();
        try p.advance();
        return name;
    }

    /// A binding identifier: an identifier that is not a reserved word.
    fn bindingName(p: Parser) Error![]const u8 {
        return p.bindingNameOf(false);
    }

    /// A binding identifier, which strict code may not name `eval` or `arguments`
    /// (ECMA-262 13.1.1), with the text for a parameter when `param` holds.
    fn bindingNameOf(p: Parser, param: bool) Error![]const u8 {
        if (p.c.tok.kind == .escaped_ident and p.c.reservedName(p.text())) return p.escapedReserved();
        if (p.c.reservedName(p.text())) return p.unexpected();
        if (awaitReserved(p.c) and same(p.text(), "await")) return p.c.fail(p.c.tok.start, "invalid use of 'await'");
        if (!p.c.sloppy() and strictReserved(p.text())) {
            const message = if (param)
                "invalid argument name in strict code"
            else
                "invalid variable name in strict mode";
            return p.c.fail(p.c.tok.start, message);
        }
        return p.identName();
    }

    /// A function's own name, held to `bindingName`'s rules, with the text for
    /// `eval` and `arguments`.
    fn functionName(p: Parser) Error![]const u8 {
        if (!p.c.sloppy() and strictReserved(p.text())) {
            return p.c.fail(p.c.tok.start, "invalid function name in strict code");
        }
        return p.bindingName();
    }

    /// Skips tokens until a `,` or a closing bracket at depth 0, without consuming it.
    fn skipBalanced(p: Parser) Error!void {
        return p.skipUntil(.comma);
    }

    /// Only a colon outside brackets and nested conditionals can end a ternary arm.
    fn skipUntil(p: Parser, stop: enum { comma, closing, colon }) Error!void {
        var depth: u32 = 0;
        var questions: u32 = 0;
        var prev_value = false;
        // Bit `d` holds whether a `/` after the bracket closing depth `d + 1` starts a regular
        // expression: after the `)` of an `if`, `while`, `for`, or `with` head, or the `}` of a
        // block. Brackets deeper than 64 fall back to the previous token's rule.
        var regex_after: u64 = 0;
        var prev: ?Token = null;
        while (true) {
            const t = p.c.tok;
            if (t.kind == .eof) return p.unexpectedInExpression();
            var closed_regex = false;
            if (t.kind == .punct) {
                const s = p.text();
                const closes = std.mem.eql(u8, s, ")") or std.mem.eql(u8, s, "]") or std.mem.eql(u8, s, "}");
                const ends = std.mem.eql(u8, s, ",");
                if (depth == 0 and (closes or (ends and stop != .closing))) return;
                if (typescript and depth == 0 and stop == .colon) {
                    if (same(s, ";")) return;
                    if (same(s, "?")) questions += 1;
                    if (same(s, ":")) {
                        if (questions == 0) return;
                        questions -= 1;
                    }
                }
                if (typescript and p.c.typed and depth == 0 and stop == .comma and
                    prev_value and same(s, "<"))
                {
                    try Ts.callTypes(p);
                    if (p.c.tok.start != t.start) continue;
                }
                if (s[0] == '(' or s[0] == '[' or s[0] == '{') {
                    // `o.if(x)` calls a method, so its `)` ends a value.
                    const head = s[0] == '{' or !prev_value;
                    const opens = head and opensStatement(p, prev, s[0]);
                    const bit: u64 = if (depth < 64 and opens) 1 else 0;
                    if (depth < 64) regex_after = (regex_after & ~(@as(u64, 1) << @intCast(depth))) |
                        (bit << @intCast(depth));
                    depth += 1;
                }
                if (s[0] == ')' or s[0] == ']' or s[0] == '}') {
                    depth -= 1;
                    closed_regex = depth < 64 and (regex_after >> @intCast(depth)) & 1 == 1;
                }
                if ((s[0] == '/') and !prev_value) {
                    p.c.tok = p.c.lex.regexp(t.start);
                }
            }
            if (t.kind == .template_head) try p.skipTemplate();
            prev_value = endsValue(p, prev, prev_value) and !closed_regex;
            prev = p.c.tok;
            try p.advance();
        }
    }

    /// Whether bracket `open`, after token `prev`, closes before a statement: the head of an
    /// `if`, `while`, `for`, or `with`, or a block, which follows `)`, `{`, `}`, `;`, `=>`,
    /// `else`, `do`, `try`, or `finally`, or starts the skipped tokens.
    fn opensStatement(p: Parser, prev: ?Token, open: u8) bool {
        if (open != '(' and open != '[') assert(open == '{');
        if (open == '[') return false;
        const t = prev orelse return open == '{';
        assert(t.end >= t.start);
        const word = p.c.lex.src[t.start..t.end];
        const words: []const []const u8 = if (open == '(')
            &.{ "if", "while", "for", "with" }
        else
            &.{ ")", "{", "}", ";", "=>", "else", "do", "try", "finally" };
        if (t.kind != .ident and t.kind != .punct) return false;
        for (words) |w| if (std.mem.eql(u8, word, w)) return true;
        return false;
    }

    fn skipTemplate(p: Parser) Error!void {
        assert(p.c.tok.kind == .template_head);
        while (true) {
            try p.advance();
            try p.skipBalanced();
            if (!p.is("}")) return p.unexpected();
            p.c.tok = p.c.lex.template();
            if (p.c.tok.kind == .invalid) return p.c.fail(p.c.tok.start, p.c.tok.message);
            if (p.c.tok.kind == .template_full) return;
        }
    }

    /// Whether the current token can end an expression, so a `/` after it divides. `prev` is the
    /// token before it, and `value` holds whether that one ended an expression.
    fn endsValue(p: Parser, prev: ?Token, value: bool) bool {
        const t = p.c.tok;
        return switch (t.kind) {
            .ident => !startsOperand(p.text()) or p.follows(prev, ".") or p.follows(prev, "?."),
            .number, .string, .template_full, .regexp, .bigint, .escaped_ident, .private_name => true,
            // An update operator after a value on its line is a postfix (ECMA-262 12.10.1).
            .punct => p.is(")") or p.is("]") or p.is("}") or
                (value and !t.newline and (p.is("++") or p.is("--"))),
            else => false,
        };
    }

    fn follows(p: Parser, prev: ?Token, op: []const u8) bool {
        const t = prev orelse return false;
        return t.kind == .punct and same(p.c.lex.src[t.start..t.end], op);
    }
};

/// Compiles `src` and writes its functions into the heap. Returns the top function's code cell.
pub fn compile(
    gpa: std.mem.Allocator,
    heap: *Heap,
    src: []const u8,
    kind: Kind,
    source: u32,
    image_import: bool,
    diag: *Diagnostic,
) Error!u32 {
    // Only cells compile the async kinds. Their top function returns the value of its last
    // expression statement, or of a top-level `return`, which ECMA-262 refuses in a module.
    const async_top = kind != .script and kind != .classic_script;
    var c: Compiler = .{
        .gpa = gpa,
        .heap = heap,
        .lex = .init(src),
        .tok = undefined,
        .diag = diag,
        .arena = .init(gpa),
        .source = source,
        .image_import = image_import,
        .cell_value = async_top,
        .is_module = !kind.isScript(),
        .typed = kind == .typescript_module or kind == .typescript_async_script,
        .type_work = if (typescript) @as(u32, @intCast(src.len)) *| 16 +| 256 else 0,
        .is_script = kind.isScript(),
    };
    c.lex.module = c.is_module;
    defer c.arena.deinit();
    const p: Parser = .{ .c = &c };
    try p.advance();
    if (!typescript and c.typed) return c.fail(0, "TypeScript unavailable");
    // A turn's closures can outlive the host's input and their source slot. Retain one
    // copy on the heap with the code, as for dynamic functions and linked modules.
    if (c.is_script and async_top) {
        c.text_cell = try heap.rawCell(.bytes, @intCast(src.len));
        heap.headerMut(c.text_cell).len = @intCast(src.len);
        @memcpy(heap.rawMut(u8, c.text_cell)[0..src.len], src);
    }
    const top = try openTop(&c, async_top);
    top.non_strict = kind == .classic_script and !useStrict(src);
    if (async_top) {
        const d = try c.declare(top.body.?, "%completion", .let, 0);
        try c.emit(.push_undefined);
        try c.emitInit(d);
    }
    while (c.tok.kind != .eof) {
        // Session turns keep script globals but allow imports at the top level.
        c.item = !modules and c.image_import and async_top;
        c.top_start = c.tok.start;
        c.top_nesting = 0;
        try statement(p);
        if (async_top and c.top_nesting == 0) {
            try c.emit(.push_undefined);
            try c.emitRef("%completion", .set);
        }
    }
    if (async_top) try c.emitRef("%completion", .get) else try c.emit(.push_undefined);
    try c.emit(.ret);
    try c.closeScope();
    try c.finish(top);
    assert(c.nesting == 0);
    if (modules and c.meta.linked) {
        diag.* = .{ .message = "a module with imports or exports needs a module loader", .bare = true };
        return error.Syntax;
    }
    if (c.import_name) |name| {
        const message = c.printMessage("could not load module '{s}'", .{name});
        diag.* = .{ .message = message, .bare = true, .name = "ReferenceError" };
        return error.Syntax;
    }
    return c.write();
}

/// Compiles `src` as a module for a linker (ECMA-262 16.2.1.6.1, ParseModule). Returns the
/// top function's code cell and writes the module's entries to `meta` as JSON, which the
/// linker in `modules.js` reads: `requests` as `[specifier, type, unsupported]`, `imports`
/// as `[decl, request, name]` with a null name for a namespace, `locals` as `[name, decl]`,
/// `indirect` as `[name, request, importName]` with a null import name for `export * as`,
/// `stars` as request indices, `env` as `[decl, kind, constant]` for each binding of the
/// environment, and `tla` for top-level await. An `env` kind is 0 for a binding that starts
/// uninitialized, 1 for `undefined`, 2 for a function made from code constant `constant`, 3
/// for an import, and 4 for `import.meta`.
pub fn compileModule(
    gpa: std.mem.Allocator,
    heap: *Heap,
    src: []const u8,
    text: u32,
    referrer: []const u8,
    diag: *Diagnostic,
    meta: *std.ArrayList(u8),
    message: []u8,
) Error!u32 {
    comptime assert(modules);
    var c: Compiler = .{
        .gpa = gpa,
        .heap = heap,
        .lex = .init(src),
        .tok = undefined,
        .diag = diag,
        .arena = .init(gpa),
        .source = 3,
        .text_cell = text,
        .is_module = true,
        .referrer = referrer,
    };
    c.lex.module = true;
    defer c.arena.deinit();
    return moduleTop(&c, meta) catch |err| {
        // A printed message lives in the arena, which the deferred `deinit` frees.
        if (err == error.Syntax) {
            const n = @min(diag.message.len, message.len);
            @memcpy(message[0..n], diag.message[0..n]);
            diag.message = message[0..n];
        }
        return err;
    };
}

fn moduleTop(c: *Compiler, meta: *std.ArrayList(u8)) Error!u32 {
    const p: Parser = .{ .c = c };
    try p.advance();
    const top = try openTop(c, true);
    while (c.tok.kind != .eof) {
        if (usingAhead(p) != .none) {
            try usingRest(p, true);
            break;
        }
        c.item = true;
        try statement(p);
    }
    try c.emit(.push_undefined);
    try c.emit(.ret);
    // Every module runs through the linker, so one without entries still binds its
    // environment, which costs nothing it would not.
    c.meta.linked = true;
    try resolveExports(c);
    for (top.body.?.decls.items) |d| {
        if (isEnv(top.decls.items[d])) top.decls.items[d].captured = true;
    }
    try c.closeScope();
    try c.finish(top);
    assert(c.nesting == 0);
    top.is_async = hasAwait(top);
    assert(top.parent == null);
    try writeMeta(c, top, meta);
    assert(meta.items.len > 0);
    return c.write();
}

/// Whether the top function awaits outside any function ([[HasTLA]], ECMA-262 16.2.1.7).
fn hasAwait(top: *const Func) bool {
    const code = top.code.items;
    var pc: u32 = 0;
    while (pc < code.len) {
        const op: Op = @fromBackingInt(code[pc]);
        if (op == .await) return true;
        pc += bc.size(op);
    }
    assert(pc == code.len);
    return false;
}

/// Binds each local export to the top-level declaration it names, which must exist, and
/// rejects an exported name that repeats (ECMA-262 16.2.1.1). A local export of an imported
/// name re-exports the import (16.2.1.6.1 step 10), and of an imported namespace re-exports
/// the namespace, as `export * as` does, so the two resolve alike.
fn resolveExports(c: *Compiler) Error!void {
    const top = c.funcs.items[0].body.?;
    for (c.meta.pending.items) |e| {
        const d = top.names.get(e.local) orelse
            return c.fail(e.at, c.printMessage("Export '{s}' is not defined", .{e.local}));
        const imported = for (c.meta.imports.items) |i| {
            if (i.decl == d) break i;
        } else null;
        if (imported) |i| {
            try c.meta.indirect.append(c.alloc(), .{ .name = e.name, .request = i.request, .import_name = i.name });
            continue;
        }
        try c.meta.locals.append(c.alloc(), .{ .name = e.name, .decl = d });
    }
    assert(c.meta.locals.items.len + c.meta.indirect.items.len >= c.meta.pending.items.len);
    var seen: std.HashMapUnmanaged([]const u16, void, Utf16Context, 80) = .empty;
    for (c.meta.locals.items) |e| {
        if ((try seen.getOrPut(c.alloc(), e.name)).found_existing) return c.fail(0, "duplicate exported name");
    }
    for (c.meta.indirect.items) |e| {
        if ((try seen.getOrPut(c.alloc(), e.name)).found_existing) return c.fail(0, "duplicate exported name");
    }
}

/// Writes the module's entries as `compileModule` describes them.
fn writeMeta(c: *Compiler, top: *const Func, out: *std.ArrayList(u8)) Error!void {
    const gpa = c.gpa;
    const m = &c.meta;
    try out.appendSlice(gpa, "{\"requests\":[");
    for (m.requests.items, 0..) |r, i| {
        try out.appendSlice(gpa, if (i == 0) "[" else ",[");
        try jsonString(gpa, out, r.specifier);
        try out.append(gpa, ',');
        if (r.type) |t| try jsonString(gpa, out, t) else try out.appendSlice(gpa, "null");
        try out.appendSlice(gpa, if (r.unsupported) ",true" else ",false");
        try out.appendSlice(gpa, switch (r.phase) {
            .evaluation => "]",
            .deferred => ",true]",
            .source => ",false,true]",
        });
    }
    try out.appendSlice(gpa, "],\"imports\":[");
    for (m.imports.items, 0..) |e, i| {
        try out.print(gpa, "{s}[{d},{d},", .{ if (i == 0) "" else ",", e.decl, e.request });
        if (e.name) |n| try jsonString(gpa, out, n) else try out.appendSlice(gpa, "null");
        try out.append(gpa, ']');
    }
    try out.appendSlice(gpa, "],\"locals\":[");
    for (m.locals.items, 0..) |e, i| {
        try out.appendSlice(gpa, if (i == 0) "[" else ",[");
        try jsonString(gpa, out, e.name);
        try out.print(gpa, ",{d}]", .{e.decl});
    }
    try out.appendSlice(gpa, "],\"indirect\":[");
    for (m.indirect.items, 0..) |e, i| {
        try out.appendSlice(gpa, if (i == 0) "[" else ",[");
        try jsonString(gpa, out, e.name);
        try out.print(gpa, ",{d},", .{e.request});
        if (e.import_name) |n| try jsonString(gpa, out, n) else try out.appendSlice(gpa, "null");
        try out.append(gpa, ']');
    }
    try out.appendSlice(gpa, "],\"stars\":[");
    for (m.stars.items, 0..) |r, i| try out.print(gpa, "{s}{d}", .{ if (i == 0) "" else ",", r });
    try out.appendSlice(gpa, "],\"env\":[");
    try writeEnv(c, top, out);
    try out.print(gpa, "],\"tla\":{}}}", .{top.is_async});
}

/// The `env` list of `writeMeta`: each binding of the module's environment and how it starts.
fn writeEnv(c: *Compiler, top: *const Func, out: *std.ArrayList(u8)) Error!void {
    var first = true;
    for (top.body.?.decls.items) |d| {
        const decl = top.decls.items[d];
        if (!isEnv(decl)) continue;
        const imported = for (c.meta.imports.items) |i| {
            if (i.decl == d) break true;
        } else false;
        const hoisted = for (c.meta.functions.items) |h| {
            if (h.decl == d) break h.func;
        } else null;
        const is_meta = c.meta.meta_decl != null and c.meta.meta_decl.? == d;
        const kind: u8 = if (imported) 3 else if (is_meta) 4 else if (hoisted != null) 2 else if (decl.kind == .@"var") 1 else 0;
        try out.print(c.gpa, "{s}[{d},{d},{d}]", .{ if (first) "" else ",", d, kind, hoisted orelse 0 });
        first = false;
    }
}

/// Writes UTF-16 `s` as a JSON string, each code unit outside printable ASCII as `\uXXXX`,
/// so a lone surrogate survives `JSON.parse`.
fn jsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u16) Error!void {
    try out.append(gpa, '"');
    for (s) |u| {
        if (u >= 0x20 and u < 0x7F and u != '"' and u != '\\') {
            try out.append(gpa, @intCast(u));
        } else try out.print(gpa, "\\u{x:0>4}", .{u});
    }
    try out.append(gpa, '"');
}

/// The top function of a compilation, with its `this` declared and its body scope open.
fn openTop(c: *Compiler, is_async: bool) Error!*Func {
    const top = try c.newFunc(null);
    top.is_async = is_async;
    c.func = top;
    const body = try c.alloc().create(Scope);
    body.* = .{ .func = top, .parent = null, .is_body = true };
    top.body = body;
    c.scope = body;
    top.this_decl = try c.declare(body, "this", .this, 0);
    try c.emitU16(.ref_this, top.this_decl.?);
    try c.emitU16(.ref_param, top.this_decl.?);
    body.entry = try c.emitJump(.jump);
    assert(c.func == top);
    return top;
}

/// CreateDynamicFunction's source (ECMA-262 20.2.1.1.1): one function.
pub const Dynamic = struct {
    is_async: bool,
    /// The offset of the `)` that the constructor wrote after the parameters, where the
    /// parameter list must end, so the parameters and the body cannot close each other.
    params_close: u32,
    /// Whether `this` binds as in sloppy code: the body has no `"use strict"` directive.
    sloppy_this: bool,
    /// The heap cell that holds `src`, which each function records for its text.
    text: u32,
    /// Where a syntax error's message goes before the compiler's memory is freed.
    message: []u8,
};

/// Compiles the source of a dynamic function and returns the function's code cell.
pub fn compileFunction(
    gpa: std.mem.Allocator,
    heap: *Heap,
    src: []const u8,
    source: u32,
    diag: *Diagnostic,
    dynamic: Dynamic,
) Error!u32 {
    var c: Compiler = .{
        .gpa = gpa,
        .heap = heap,
        .lex = .init(src),
        .tok = undefined,
        .diag = diag,
        .arena = .init(gpa),
        .source = source,
        .dynamic = dynamic,
        .text_cell = dynamic.text,
    };
    defer c.arena.deinit();
    return dynamicTop(&c) catch |err| {
        // A printed message lives in the arena, which the deferred `deinit` frees.
        if (err == error.Syntax) {
            const n = @min(diag.message.len, dynamic.message.len);
            @memcpy(dynamic.message[0..n], diag.message[0..n]);
            diag.message = dynamic.message[0..n];
        }
        return err;
    };
}

/// Compiles indirect eval or a host script. Only a script shares lexical declarations.
/// Strict eval keeps all declarations local to the call. Empty statements preserve
/// the previous value. Control statements apply UpdateEmpty with undefined.
pub fn compileEval(
    gpa: std.mem.Allocator,
    heap: *Heap,
    src: []const u8,
    diag: *Diagnostic,
    text: u32,
    message: []u8,
    script: bool,
    eval_scope: u32,
) Error!u32 {
    var c: Compiler = .{
        .gpa = gpa,
        .heap = heap,
        .lex = .init(src),
        .tok = undefined,
        .diag = diag,
        .arena = .init(gpa),
        .source = 3,
        .text_cell = text,
        .completion = true,
        .is_script = script,
        .sloppy_eval = eval_scope == 0 and !useStrict(src),
        .eval_scope = eval_scope,
    };
    defer c.arena.deinit();
    return evalTop(&c) catch |err| {
        // A printed message lives in the arena, which the deferred `deinit` frees.
        if (err == error.Syntax) {
            const n = @min(diag.message.len, message.len);
            @memcpy(message[0..n], diag.message[0..n]);
            diag.message = message[0..n];
        }
        return err;
    };
}

fn evalTop(c: *Compiler) Error!u32 {
    const p: Parser = .{ .c = c };
    try p.advance();
    const top = try openTop(c, false);
    top.non_strict = c.sloppy_eval;
    if (c.eval_scope != 0) {
        const scope = c.heap.code(c.eval_scope);
        top.non_strict = scope.flags & (1 << 14) != 0 and !useStrict(c.lex.src);
        top.is_method = scope.flags & (1 << 3) != 0;
        top.is_initializer = scope.flags & (1 << 13) != 0;
        if (top.is_initializer) top.is_method = true;
        top.lexical_super = top.is_method;
        // A direct eval in a derived constructor shares its receiver box like an arrow.
        top.lexical_call = scope.flags & (1 << 12) != 0;
        top.is_arrow = top.lexical_call;
        const names = c.heap.raw(Value, scope.names);
        const descriptors = c.heap.raw(u32, scope.caps);
        const flags = c.heap.raw(Value, scope.consts);
        for (0..scope.ncaps) |i| {
            var text: std.Io.Writer.Allocating = .init(c.alloc());
            c.heap.writeUtf8(names[i].payload(), &text.writer) catch return error.OutOfMemory;
            if (same(text.written(), "this")) _ = top.body.?.names.remove("this");
            if (c.eval_environment == null and std.mem.startsWith(u8, text.written(), "%eval:")) {
                c.eval_environment = @intCast(i);
                top.body.?.with_object = text.written();
                top.body.?.eval_object = true;
                c.with_depth += 1;
            }
            try top.caps.append(c.alloc(), .{
                .name = text.written(),
                .source = @intCast(descriptors[i] >> 1),
                .from_cap = descriptors[i] & 1 != 0,
                .readonly = @mod(flags[i].asNumber(), 2) == 1,
                .blocks_var = @mod(flags[i].asNumber(), 4) >= 2,
                .function_name = @mod(flags[i].asNumber(), 8) >= 4,
                .catch_binding = flags[i].asNumber() >= 8,
                .resolved = true,
            });
        }
        // A script block adds lexical captures but no variable environment of its own.
        c.sloppy_eval = top.non_strict and c.eval_environment == null;
    }
    const d = try c.declare(top.body.?, "%completion", .let, 0);
    try c.emit(.push_undefined);
    try c.emitInit(d);
    var i = top.caps.items.len;
    while (i > 0) {
        i -= 1;
        const cap = top.caps.items[i];
        const eval_object = std.mem.startsWith(u8, cap.name, "%eval:");
        if (eval_object and c.eval_environment.? == i) continue;
        if (!eval_object and !std.mem.startsWith(u8, cap.name, "%with")) continue;
        const scope = try c.openScope(false);
        scope.with_object = cap.name;
        scope.eval_object = eval_object;
        c.with_depth += 1;
    }
    while (c.tok.kind != .eof) try statement(p);
    while (c.scope != top.body.?) try c.closeScope();
    try c.emitRef("%completion", .get);
    try c.emit(.ret);
    try c.closeScope();
    try c.finish(top);
    assert(c.nesting == 0);
    const cells = try c.writeCells();
    // A script's `this` is the global object even when the host calls it as a method.
    if (c.eval_scope == 0) c.heap.codeMut(cells[0]).flags |= 1 << 13;
    if (!c.is_script) c.heap.codeMut(cells[0]).flags |= 1 << 15;
    return cells[0];
}

fn dynamicTop(c: *Compiler) Error!u32 {
    const p: Parser = .{ .c = c };
    try p.advance();
    const top = try openTop(c, false);
    top.non_strict = c.dynamic.?.sloppy_this;
    const start = c.tok.start;
    const loc = c.tok.loc;
    const is_async = c.dynamic.?.is_async;
    if (is_async) {
        if (!p.is("async")) return p.unexpected();
        try p.advance();
    }
    const k = try function(p, .{ .start = start, .loc = loc, .kind = .expression, .is_async = is_async });
    // A body that closed the function early leaves text after it.
    if (c.tok.kind != .eof) return c.fail(c.tok.start, "unexpected token after the function body");
    try c.emitU16(.make_closure, k);
    try c.emit(.ret);
    try c.closeScope();
    try c.finish(top);
    assert(c.nesting == 0);
    // The function is the first one the top function holds. It captures nothing, since the
    // top function declares nothing it could read: each capture it made names a global.
    const f = c.funcs.items[1];
    assert(f.parent == top);
    for (f.caps.items) |cap| assert(cap.source == std.math.maxInt(u16));
    const cells = try c.writeCells();
    return cells[f.index];
}

fn statementList(p: Parser) Error!void {
    while (!p.is("}")) {
        if (p.c.tok.kind == .eof) return p.unexpectedInExpression();
        if (usingAhead(p) != .none) return usingRest(p, false);
        try statement(p);
    }
    assert(p.is("}"));
}

const Using = enum { none, sync, async };

/// Whether a `using` or `await using` declaration starts here: the keyword, then a binding
/// name on the same line (Explicit Resource Management 14.3).
fn usingAhead(p: Parser) Using {
    const c = p.c;
    if (c.tok.kind != .ident) return .none;
    const is_await = p.is("await") and c.func.is_async;
    if (!is_await and !p.is("using")) return .none;
    const saved = p.save();
    defer p.restore(saved);
    if (is_await) {
        p.advance() catch {
            p.forget(saved);
            return .none;
        };
        if (!p.is("using") or c.tok.newline) return .none;
    }
    p.advance() catch {
        p.forget(saved);
        return .none;
    };
    if (c.tok.kind != .ident or c.tok.newline or isReserved(p.text())) return .none;
    if (p.is("in") or (!is_await and p.is("of") and !nextIs(p, "="))) return .none;
    // `using await` binds no `await` where it is a keyword, so the statement fails as an
    // expression (ECMA-262 13.1.1).
    if (p.is("await") and awaitReserved(c)) return .none;
    return if (is_await) .async else .sync;
}

/// Compiles the rest of a statement list from its first `using` declaration: the statements
/// run in a try block whose finally disposes of the resources the declarations add, last
/// first, with the block's completion (`using_dispose`).
fn usingRest(p: Parser, top: bool) Error!void {
    const c = p.c;
    const frame = try usingOpen(p);
    var is_async = false;
    // A module's top level runs to the end of its source, and its items stay module items.
    while (if (top) c.tok.kind != .eof else !p.is("}")) {
        if (c.tok.kind == .eof) return p.unexpectedInExpression();
        const kind = usingAhead(p);
        if (kind == .none) {
            c.item = top;
            try statement(p);
            continue;
        }
        is_async = is_async or kind == .async;
        try usingDeclaration(p, kind == .async);
    }
    try usingClose(p, frame, is_async);
}

const UsingFrame = struct { jumps: *Jumps, finally_handler: u32, catch_handler: u32 };

/// Declares the scope's resource list and opens the try block whose finally disposes of it.
fn usingOpen(p: Parser) Error!UsingFrame {
    const c = p.c;
    const list = try c.declare(c.scope, "%using", .let, c.tok.start);
    try c.emit(.using_new);
    try c.emitInit(list);
    const jumps = try c.alloc().create(Jumps);
    jumps.* = .empty;
    const finally_handler = try c.emitJump(.try_finally);
    try c.func.tries.append(c.alloc(), .{ .finally = jumps, .depth = c.func.depth });
    const catch_handler = try c.emitJump(.try_begin);
    try c.func.tries.append(c.alloc(), .{ .finally = null, .depth = c.func.depth });
    return .{ .jumps = jumps, .finally_handler = finally_handler, .catch_handler = catch_handler };
}

/// Closes the try block `usingOpen` opened, with the finally block that disposes.
fn usingClose(p: Parser, frame: UsingFrame, is_async: bool) Error!void {
    const c = p.c;
    _ = c.func.tries.pop();
    try c.emit(.try_end);
    const over = try c.emitJump(.jump);
    c.patch(frame.catch_handler);
    c.func.depth += 1;
    try c.emit(.throw);
    c.patch(over);
    _ = c.func.tries.pop();
    try c.emit(.try_end);
    try c.emit(.push_undefined);
    try c.emitU8(.push_i8, 0);
    c.patch(frame.finally_handler);
    for (frame.jumps.items) |j| c.patch(j);
    // `[value, kind]` stays for `finally_end`, and a copy goes to the disposal under the list.
    try c.emit(.dup2);
    try c.emitRef("%using", .get);
    try c.emit(.rot3);
    try c.emitU8(.using_dispose, @intFromBool(is_async));
    if (is_async) try c.emitAwait();
    try c.emit(.pop);
    try c.emit(.finally_end);
}

/// `using a = x, b = y` or `await using ...`: each value joins the block's resources, then
/// binds as a `const`.
fn usingDeclaration(p: Parser, is_async: bool) Error!void {
    const c = p.c;
    if (is_async) try p.advance();
    try p.advance();
    while (true) {
        const at = c.tok.start;
        if (c.tok.kind != .ident or isReserved(p.text())) return c.fail(at, "variable name expected");
        const name = p.text();
        try p.advance();
        if (typescript and c.typed) try Ts.annotation(p);
        if (!try p.eat("=")) return c.fail(c.tok.start, "missing initializer for variable");
        try c.emitRef("%using", .get);
        try namedValue(p, name);
        try c.emitU8(.using_add, @intFromBool(is_async));
        const d = try c.declare(c.scope, name, .@"const", at);
        try c.emitInit(d);
        if (!try p.eat(",")) break;
    }
    try p.semicolon();
}

fn statement(p: Parser) Error!void {
    const c = p.c;
    try c.enter();
    defer c.leave();
    const depth = c.func.depth;
    const item = c.item;
    c.item = false;
    if (typescript and c.typed and Ts.isDeclaration(p)) return Ts.declarationItem(p);
    if (typescript and c.typed and p.is("abstract") and !nextNewline(p) and nextIs(p, "class"))
        try p.advance();
    if (p.is("@")) {
        // The decorators of a class declaration, evaluated before its heritage.
        try decorators(p);
        if (!p.is("class")) return c.fail(c.tok.start, "decorators must be followed by a class");
        try classDeclaration(p, true);
    } else if ((c.tok.kind == .ident or c.tok.kind == .escaped_ident) and
        !c.reservedName(p.text()) and nextIs(p, ":"))
    {
        try labeledStatement(p);
    } else if (c.tok.kind == .ident) {
        const word = p.text();
        if (letDeclaration(p) or std.mem.eql(u8, word, "const") or
            std.mem.eql(u8, word, "var"))
        {
            try declaration(p);
            try p.semicolon();
        } else if (std.mem.eql(u8, word, "function")) {
            try functionDeclaration(p, false, c.tok.start);
        } else if (std.mem.eql(u8, word, "async") and isAsyncFunction(p)) {
            const start = c.tok.start;
            try p.advance();
            try functionDeclaration(p, true, start);
        } else if (std.mem.eql(u8, word, "if")) {
            try ifStatement(p);
        } else if (std.mem.eql(u8, word, "for")) {
            try forStatement(p);
        } else if (std.mem.eql(u8, word, "while")) {
            try whileStatement(p);
        } else if (std.mem.eql(u8, word, "do")) {
            try doStatement(p);
        } else if (std.mem.eql(u8, word, "return")) {
            try returnStatement(p);
        } else if (std.mem.eql(u8, word, "break") or std.mem.eql(u8, word, "continue")) {
            try jumpStatement(p, word[0] == 'b');
        } else if (std.mem.eql(u8, word, "throw")) {
            try p.advance();
            if (c.tok.newline) return c.fail(c.tok.start, "line terminator not allowed after throw");
            try c.mark(c.tok.loc);
            try expression(p);
            try c.emit(.throw);
            try p.semicolon();
        } else if (std.mem.eql(u8, word, "try")) {
            try tryStatement(p);
        } else if (std.mem.eql(u8, word, "switch")) {
            try switchStatement(p);
        } else if (std.mem.eql(u8, word, "with")) {
            if (!c.sloppy()) return c.fail(c.tok.start, "invalid keyword: with");
            try p.advance();
            try p.expect("(");
            try expression(p);
            try p.expect(")");
            try c.emit(.with_object);
            try resetCompletion(p);
            const scope = try c.openScope(false);
            const hidden = try c.alloc().print("%with{d}", .{c.tok.start});
            scope.with_object = hidden;
            try c.emitInit(try c.declare(scope, hidden, .let, c.tok.start));
            c.with_depth += 1;
            try substatement(p);
            c.with_depth -= 1;
            try c.closeScope();
        } else if (std.mem.eql(u8, word, "class")) {
            try classDeclaration(p, false);
        } else if (same(word, "import") or same(word, "export")) {
            try moduleItem(p, item);
        } else if (std.mem.eql(u8, word, "debugger")) {
            try p.advance();
            try p.semicolon();
        } else try expressionStatement(p);
    } else if (try p.eat(";")) {} else if (p.is("{")) {
        try block(p);
    } else try expressionStatement(p);
    assert(c.func.depth == depth);
}

/// An `import` or `export` declaration, which stands only as a module item, or an
/// expression that starts with `import(` or `import.`.
fn moduleItem(p: Parser, item: bool) Error!void {
    const c = p.c;
    const is_import = same(p.text(), "import");
    if (is_import and importAhead(p)) {
        if (modules or c.image_import) return expressionStatement(p);
        return c.fail(c.tok.start, "unsupported syntax");
    }
    const allowed = if (modules) c.is_module and item else item or
        (!c.image_import and c.is_module and c.scope.parent == null);
    if (!allowed) return c.fail(c.tok.start, "unsupported syntax");
    if (typescript and c.typed and try Ts.moduleItemAhead(p, is_import)) return;
    if (is_import) return importDeclaration(p);
    if (modules) return exportDeclaration(p);
    return c.fail(c.tok.start, "unsupported syntax");
}

/// `import.meta`, which reads a hidden binding of the module's environment that the linker
/// fills with the module's meta object (ECMA-262 13.3.12).
fn importMeta(p: Parser) Error!Target {
    const c = p.c;
    try p.advance();
    try p.expect(".");
    if (p.is("defer")) return importCall(p, .import_defer);
    if (p.is("source")) return importCall(p, .import_source);
    if (!c.is_module) return p.unexpected();
    if (c.tok.kind != .ident or !same(p.text(), "meta")) return p.unexpected();
    try p.advance();
    if (c.meta.meta_decl == null) {
        const saved = c.exporting;
        c.exporting = null;
        defer c.exporting = saved;
        c.meta.meta_decl = try c.declare(c.funcs.items[0].body.?, "import.meta", .@"const", c.tok.start);
    }
    c.meta.linked = true;
    try c.emitRef("import.meta", .get);
    return .value;
}

/// `import(specifier [, options])` (ECMA-262 13.3.10): `[specifier, options, referrer] ->
/// [promise]`, where the referrer is the key of the module the call is in, or null.
fn importCall(p: Parser, op: Op) Error!Target {
    const c = p.c;
    try p.advance();
    try p.expect("(");
    if (p.is(")")) return p.unexpected();
    try assignment(p);
    if (try p.eat(",") and !p.is(")")) {
        try assignment(p);
        _ = try p.eat(",");
    } else try c.emit(.push_undefined);
    try p.expect(")");
    if (c.referrer) |r| try c.emitU16(.push_const, try c.nameConst(r)) else try c.emit(.push_null);
    try c.emit(op);
    return .value;
}

/// Whether `import` here starts `import(...)` or `import.meta`, not a declaration.
fn importAhead(p: Parser) bool {
    const saved = p.save();
    defer p.restore(saved);
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    return p.is("(") or p.is(".");
}

/// Parse the bindings for a linker or image hook. Without either, record the failed load.
fn importDeclaration(p: Parser) Error!void {
    const c = p.c;
    if (modules or c.image_import) return moduleImport(p);
    try p.advance();
    while (c.tok.kind != .string) {
        if (c.tok.kind == .eof) return p.unexpected();
        try p.advance();
    }
    const raw = p.text();
    if (c.import_name == null) c.import_name = raw[1 .. raw.len - 1];
    try p.advance();
    try p.semicolon();
}

/// A binding an import declaration makes: `name` null binds the namespace.
const ImportBinding = struct { local: []const u8, name: ?[]const u16, at: u32 };

/// An image resolves constant keys at entry, after the host supplies the grants.
const ImageBinding = struct { specifier: u16, name: ?u16 = null, decl: ?u16 = null };

fn imageImport(p: Parser, bindings: []const ImportBinding) Error!void {
    const c = p.c;
    assert(c.image_import);
    assert(c.func.parent == null);
    const specifier = try c.addConst(.{ .string = try stringToken(p) });
    try p.semicolon();
    if (bindings.len == 0) try c.image_bindings.append(c.alloc(), .{ .specifier = specifier });
    for (bindings) |b| {
        const decl = try c.declare(c.scope, b.local, .@"const", b.at);
        const name = if (b.name) |s| try c.addConst(.{ .string = s }) else null;
        try c.image_bindings.append(c.alloc(), .{ .specifier = specifier, .name = name, .decl = decl });
    }
}

fn moduleImport(p: Parser) Error!void {
    const c = p.c;
    if (modules) c.meta.linked = true;
    try p.advance();
    if (c.tok.kind == .string) {
        if (!modules) return imageImport(p, &.{});
        _ = try moduleRequest(p);
        return p.semicolon();
    }
    var bindings: std.ArrayList(ImportBinding) = .empty;
    const deferred = p.is("defer") and nextIs(p, "*");
    if (deferred) try p.advance();
    if (p.is("source") and !nextIs(p, ",")) {
        const saved = p.save();
        try p.advance();
        if (nextIs(p, "from")) {
            const at = c.tok.start;
            const local = try p.bindingName();
            return importFrom(p, &.{.{ .local = local, .name = try c.utf16("default"), .at = at }}, .source);
        }
        p.restore(saved);
    }
    if (!p.is("{") and !p.is("*")) {
        const at = c.tok.start;
        const local = try p.bindingName();
        try bindings.append(c.alloc(), .{ .local = local, .name = try c.utf16("default"), .at = at });
        if (!try p.eat(",")) return importFrom(p, bindings.items, .evaluation);
        if (!p.is("{") and !p.is("*")) return p.unexpected();
    }
    if (try p.eat("*")) {
        try expectWord(p, "as");
        const at = c.tok.start;
        try bindings.append(c.alloc(), .{ .local = try p.bindingName(), .name = null, .at = at });
    } else try namedImports(p, &bindings);
    return importFrom(p, bindings.items, if (deferred) .deferred else .evaluation);
}

/// `from 'specifier'` and the end of an import declaration, which binds `bindings` as
/// immutable declarations of the module's top level.
fn importFrom(p: Parser, bindings: []const ImportBinding, phase: Phase) Error!void {
    const c = p.c;
    try expectWord(p, "from");
    if (!modules) {
        if (phase != .evaluation) return p.unexpected();
        return imageImport(p, bindings);
    }
    const request = try phasedRequest(p, phase);
    try p.semicolon();
    assert(request < c.meta.requests.items.len);
    const top = c.funcs.items[0].body.?;
    for (bindings) |b| {
        const d = try c.declare(top, b.local, .@"const", b.at);
        try c.meta.imports.append(c.alloc(), .{ .decl = d, .request = request, .name = b.name });
    }
}

/// `{ a, b as c, 'd' as e }` of an import declaration.
fn namedImports(p: Parser, bindings: *std.ArrayList(ImportBinding)) Error!void {
    const c = p.c;
    try p.expect("{");
    while (!p.is("}")) {
        if (c.tok.kind != .string and !nextIs(p, "as")) {
            const at = c.tok.start;
            const local = try p.bindingName();
            try bindings.append(c.alloc(), .{ .local = local, .name = try c.utf16(local), .at = at });
        } else {
            const name = try exportName(p);
            try expectWord(p, "as");
            const at = c.tok.start;
            try bindings.append(c.alloc(), .{ .local = try p.bindingName(), .name = name, .at = at });
        }
        if (!try p.eat(",")) break;
    }
    try p.expect("}");
}

/// A contextual keyword, which may not contain escapes.
fn expectWord(p: Parser, word: []const u8) Error!void {
    if (p.c.tok.kind != .ident or !same(p.text(), word)) return p.unexpected();
    try p.advance();
}

fn eatWord(p: Parser, word: []const u8) Error!bool {
    if (p.c.tok.kind != .ident or !same(p.text(), word)) return false;
    try p.advance();
    return true;
}

/// The string value of the string literal at the current token, after it.
fn stringToken(p: Parser) Error![]const u16 {
    if (p.c.tok.kind != .string) return p.unexpected();
    const s = try decodeString(p.c, p.text());
    try p.advance();
    return s;
}

/// A ModuleExportName: an IdentifierName, or a string literal that holds no lone surrogate
/// (ECMA-262 16.2.2.1, IsStringWellFormedUnicode).
fn exportName(p: Parser) Error![]const u16 {
    const c = p.c;
    if (c.tok.kind != .string) return c.utf16(try p.identName());
    const at = c.tok.start;
    const s = try stringToken(p);
    var i: u32 = 0;
    while (i < s.len) : (i += 1) {
        const u = s[i];
        if (u < 0xD800 or u > 0xDFFF) continue;
        const pair = u < 0xDC00 and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] <= 0xDFFF;
        if (!pair) return c.fail(at, "invalid module export name");
        i += 1;
    }
    return s;
}

/// The module specifier at the current token and its `with` clause: the index of the
/// request, which repeats share (ECMA-262 16.2.1.3, ModuleRequests).
fn moduleRequest(p: Parser) Error!u16 {
    return phasedRequest(p, .evaluation);
}

fn phasedRequest(p: Parser, phase: Phase) Error!u16 {
    const c = p.c;
    var request: Request = .{ .specifier = try stringToken(p), .type = null, .unsupported = false, .phase = phase };
    if (p.is("with")) try attributes(p, &request);
    for (c.meta.requests.items, 0..) |r, i| {
        if (!std.mem.eql(u16, r.specifier, request.specifier)) continue;
        if (r.unsupported != request.unsupported or r.phase != phase) continue;
        const same_type = if (r.type) |t| (request.type != null and std.mem.eql(u16, t, request.type.?)) else request.type == null;
        if (same_type) return @intCast(i);
    }
    if (c.meta.requests.items.len >= std.math.maxInt(u16)) return c.fail(c.tok.start, "too many module requests");
    try c.meta.requests.append(c.alloc(), request);
    return @intCast(c.meta.requests.items.len - 1);
}

/// `with { key: 'value', ... }`. zembed serves the `type` key, and a request with
/// any other key fails when it loads.
fn attributes(p: Parser, request: *Request) Error!void {
    const c = p.c;
    try p.advance();
    try p.expect("{");
    var keys: std.ArrayList([]const u16) = .empty;
    while (!p.is("}")) {
        const at = c.tok.start;
        const key = if (c.tok.kind == .string) try stringToken(p) else try c.utf16(try p.identName());
        for (keys.items) |k| if (std.mem.eql(u16, k, key)) return c.fail(at, "duplicate import attribute");
        try keys.append(c.alloc(), key);
        try p.expect(":");
        const value = try stringToken(p);
        if (std.mem.eql(u16, key, &[_]u16{ 't', 'y', 'p', 'e' })) request.type = value else request.unsupported = true;
        if (!try p.eat(",")) break;
    }
    try p.expect("}");
}

/// An `export` declaration (ECMA-262 16.2.3).
fn exportDeclaration(p: Parser) Error!void {
    const c = p.c;
    comptime assert(modules);
    c.meta.linked = true;
    const start = c.tok.start;
    try p.advance();
    if (p.is("default")) return exportDefault(p);
    if (try p.eat("*")) {
        if (try eatWord(p, "as")) {
            const name = try exportName(p);
            try expectWord(p, "from");
            const request = try moduleRequest(p);
            try c.meta.indirect.append(c.alloc(), .{ .name = name, .request = request, .import_name = null });
        } else {
            try expectWord(p, "from");
            try c.meta.stars.append(c.alloc(), try moduleRequest(p));
        }
        return p.semicolon();
    }
    if (p.is("{")) return exportList(p);
    var names: std.ArrayList([]const u8) = .empty;
    c.exporting = &names;
    try exportedDeclaration(p);
    c.exporting = null;
    for (names.items) |n| {
        try c.meta.pending.append(c.alloc(), .{ .name = try c.utf16(n), .local = n, .at = start });
    }
}

/// The declaration after `export`, whose top-level names `declare` collects.
fn exportedDeclaration(p: Parser) Error!void {
    const c = p.c;
    if (c.tok.kind != .ident) return p.unexpected();
    const word = p.text();
    if (same(word, "var") or same(word, "let") or same(word, "const")) {
        try declaration(p);
        return p.semicolon();
    }
    if (same(word, "function")) return functionDeclaration(p, false, c.tok.start);
    if (same(word, "async") and isAsyncFunction(p)) {
        const at = c.tok.start;
        try p.advance();
        return functionDeclaration(p, true, at);
    }
    if (same(word, "class")) return classDeclaration(p, false);
    return p.unexpected();
}

/// `export default`: a hoisted function, a class, or an expression, bound to `*default*`
/// when it has no name of its own (ECMA-262 16.2.3.7).
fn exportDefault(p: Parser) Error!void {
    const c = p.c;
    const start = c.tok.start;
    try p.advance();
    const default = try c.utf16("default");
    const is_fn = p.is("function") or (p.is("async") and isAsyncFunction(p));
    if ((is_fn or p.is("class")) and defaultNamed(p)) {
        var names: std.ArrayList([]const u8) = .empty;
        c.exporting = &names;
        try exportedDeclaration(p);
        c.exporting = null;
        assert(names.items.len == 1);
        return c.meta.pending.append(c.alloc(), .{ .name = default, .local = names.items[0], .at = start });
    }
    const top = c.funcs.items[0].body.?;
    try c.meta.pending.append(c.alloc(), .{ .name = default, .local = default_binding, .at = start });
    if (is_fn) {
        const at = c.tok.start;
        const loc = c.tok.loc;
        const is_async = try eatWord(p, "async");
        const k = try function(p, .{ .start = at, .loc = loc, .kind = .expression, .is_async = is_async, .name = "default" });
        const d = try c.declare(top, default_binding, .function, start);
        return c.scope.hoisted.append(c.alloc(), .{ .decl = d, .func = k });
    }
    const d = try c.declare(top, default_binding, .let, start);
    const is_class = p.is("class");
    c.hint = .{ .name = "default", .at = c.tok.start };
    if (is_class) try classExpression(p, "", false) else try assignment(p);
    c.hint = null;
    try c.emitInit(d);
    if (!is_class) try p.semicolon();
}

/// The binding of an anonymous default export (ECMA-262 16.2.3.7, `*default*`).
const default_binding = "*default*";

/// Whether the function or class at the current token has a name.
fn defaultNamed(p: Parser) bool {
    const saved = p.save();
    defer p.restore(saved);
    if (p.is("async")) p.advance() catch {
        p.forget(saved);
        return false;
    };
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    if (p.is("*")) p.advance() catch {
        p.forget(saved);
        return false;
    };
    return (p.c.tok.kind == .ident and !p.is("extends")) or p.c.tok.kind == .escaped_ident;
}

/// `export { a, b as c } [from 'm']`.
fn exportList(p: Parser) Error!void {
    const c = p.c;
    try p.expect("{");
    const Entry = struct { local: []const u16, text: ?[]const u8, name: []const u16, at: u32 };
    var entries: std.ArrayList(Entry) = .empty;
    while (!p.is("}")) {
        const at = c.tok.start;
        const plain = c.tok.kind == .ident and !isReserved(p.text());
        const text: ?[]const u8 = if (plain or c.tok.kind == .escaped_ident) p.text() else null;
        const local = try exportName(p);
        const name = if (try eatWord(p, "as")) try exportName(p) else local;
        try entries.append(c.alloc(), .{ .local = local, .text = text, .name = name, .at = at });
        if (!try p.eat(",")) break;
    }
    try p.expect("}");
    if (try eatWord(p, "from")) {
        const request = try moduleRequest(p);
        for (entries.items) |e| {
            try c.meta.indirect.append(c.alloc(), .{ .name = e.name, .request = request, .import_name = e.local });
        }
        return p.semicolon();
    }
    for (entries.items) |e| {
        const text = e.text orelse return c.fail(e.at, "identifier expected");
        if (isReserved(text) or (awaitReserved(c) and same(text, "await"))) {
            return c.fail(e.at, "identifier expected");
        }
        try c.meta.pending.append(c.alloc(), .{ .name = e.name, .local = text, .at = e.at });
    }
    try p.semicolon();
}

fn expressionStatement(p: Parser) Error!void {
    // The engine records a location at each expression statement, each identifier read, each
    // call's first argument, each `new`, each binary operator's right side, and each `throw`.
    const c = p.c;
    const top = c.cell_value and c.func.parent == null and c.tok.start == c.top_start;
    if (top) {
        c.top_nesting = c.nesting + 1;
        c.top_assigned = false;
    }
    try c.mark(c.tok.loc);
    try expression(p);
    // Eval code keeps the value of each expression statement of its top function.
    if (c.completion and c.func.parent == null) {
        try c.emitRef("%completion", .set);
    } else if (top) {
        assert(c.top_nesting != 0);
        if (c.top_assigned) {
            try c.emit(.pop);
            try c.emit(.push_undefined);
        }
        try c.emitRef("%completion", .set);
    } else try c.emit(.pop);
    try p.semicolon();
}

fn isAsyncFunction(p: Parser) bool {
    const saved = p.save();
    defer p.restore(saved);
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    return !p.c.tok.newline and p.is("function");
}

fn block(p: Parser) Error!void {
    try p.expect("{");
    if (try p.eat("}")) return;
    _ = try p.c.openScope(false);
    try statementList(p);
    try p.c.closeScope();
    try p.expect("}");
}

/// In a non-strict script `let` can also start an expression.
fn letDeclaration(p: Parser) bool {
    if (!p.is("let")) return false;
    if (!p.c.sloppy()) return true;
    const saved = p.save();
    defer p.restore(saved);
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    return p.is("[") or p.is("{") or p.c.tok.kind == .escaped_ident or
        (p.c.tok.kind == .ident and !p.is("in") and !p.is("instanceof"));
}

fn declaration(p: Parser) Error!void {
    const word = p.text();
    const kind: DeclKind = if (word[0] == 'l') .let else if (word[0] == 'c') .@"const" else .@"var";
    try p.advance();
    while (true) {
        const t = p.c.tok;
        if (t.kind == .escaped_ident and p.c.reservedName(p.text())) return p.escapedReserved();
        const named = (t.kind == .ident or t.kind == .escaped_ident) and !p.c.reservedName(p.text());
        if (!named and !p.is("[") and !p.is("{")) return p.c.fail(t.start, "variable name expected");
        if (!named) {
            try patternDeclaration(p, kind);
            if (!try p.eat(",")) break;
            continue;
        }
        const pattern = p.save();
        const simple = p.c.tok.kind == .ident;
        const name = p.text();
        try skipPattern(p);
        if (typescript and p.c.typed) {
            if (!p.c.tok.newline and p.is("!") and nextIs(p, ":")) try p.advance();
            try Ts.annotation(p);
        }
        if (try p.eat("=")) {
            if (kind == .@"var" and p.c.with_depth != 0) {
                const at = t.start;
                _ = try p.c.declare(bindingScope(p, kind), name, kind, at);
                const target = try resolveTarget(p.c, .{ .name = .{ .name = name, .at = at } });
                if (simple) try namedValue(p, name) else try assignment(p);
                try store(p, target);
                try p.c.emit(.pop);
                if (!try p.eat(",")) break;
                continue;
            }
            if (simple) try namedValue(p, name) else try assignment(p);
        } else if (kind == .@"const") {
            return p.c.fail(p.c.tok.start, "missing initializer for variable");
        } else if (kind == .@"var") {
            // `var x` declares `x` and stores nothing, so an earlier value or argument stays.
            // A new binding starts as undefined at the function's entry.
            const after = p.save();
            p.restore(pattern);
            const at = p.c.tok.start;
            const bound = try p.bindingNameOf(kind == .param);
            _ = try p.c.declare(bindingScope(p, kind), bound, kind, at);
            p.restore(after);
            if (!try p.eat(",")) break;
            continue;
        } else try p.c.emit(.push_undefined);
        const after = p.save();
        p.restore(pattern);
        try bindPattern(p, kind);
        p.restore(after);
        if (!try p.eat(",")) break;
    }
}

/// For `[a, b] = init` or `{ a } = init`, emit the pattern before the initializer and join
/// them with jumps. Error positions follow code order.
fn patternDeclaration(p: Parser, kind: DeclKind) Error!void {
    const c = p.c;
    const to_init = try c.emitJump(.jump);
    const assign = c.here();
    c.func.depth += 1;
    c.func.max_depth = @max(c.func.max_depth, c.func.depth);
    try bindPattern(p, kind);
    if (typescript and c.typed) try Ts.annotation(p);
    const done = try c.emitJump(.jump);
    if (!p.is("=")) return c.fail(c.tok.start, "missing initializer for variable");
    try p.advance();
    c.patch(to_init);
    try assignment(p);
    try c.emitLoop(assign);
    c.func.depth -= 1;
    c.patch(done);
}

/// Whether a pattern and then `=` start here, for a destructuring assignment.
fn patternAhead(p: Parser) bool {
    const saved = p.save();
    defer p.restore(saved);
    skipPattern(p) catch {
        p.forget(saved);
        return false;
    };
    return p.is("=");
}

/// `[a, b] = value` or `({ a } = value)`, laid out as `patternDeclaration` is, and leaving the
/// value on the stack as the expression's result.
fn patternAssignment(p: Parser) Error!void {
    const c = p.c;
    const to_init = try c.emitJump(.jump);
    const assign = c.here();
    c.func.depth += 1;
    try c.emit(.dup);
    try bindPattern(p, .assign);
    const done = try c.emitJump(.jump);
    try p.expect("=");
    c.patch(to_init);
    c.func.depth -= 1;
    try assignment(p);
    try c.emitLoop(assign);
    c.patch(done);
}

/// Skips a binding pattern, to evaluate its initializer before binding it.
fn skipPattern(p: Parser) Error!void {
    if (p.is("[") or p.is("{")) {
        try p.advance();
        var depth: u32 = 1;
        while (depth > 0) {
            if (p.c.tok.kind == .eof) return p.unexpected();
            if (p.is("[") or p.is("{") or p.is("(")) depth += 1;
            if (p.is("]") or p.is("}") or p.is(")")) depth -= 1;
            if (p.c.tok.kind == .template_head) try p.skipTemplate();
            try p.advance();
        }
        return;
    }
    _ = try p.bindingName();
}

fn bindingScope(p: Parser, kind: DeclKind) *Scope {
    if (kind != .@"var") return p.c.scope;
    var s = p.c.scope;
    while (!s.is_body and !s.holds_vars) s = s.parent.?;
    assert(s.func == p.c.func);
    return s;
}

/// Annex B.3.4 hoists the var but assigns through the innermost catch parameter.
fn bindName(p: Parser, name: []const u8, kind: DeclKind, at: u32) Error!void {
    const c = p.c;
    if ((kind == .let or kind == .@"const") and same(name, "let")) return c.fail(at, "invalid lexical binding");
    const target = bindingScope(p, kind);
    const d = try c.declare(target, name, kind, at);
    if (kind == .@"var" and try objectRef(c, name, .set, false)) return c.emit(.pop);
    var scope = c.scope;
    while (scope != target) : (scope = scope.parent.?) {
        assert(kind == .@"var");
        assert(scope.func == c.func);
        if (scope.catch_param) |id| {
            if (same(c.func.decls.items[id].name, name)) return c.emitU16(.ref_set, id);
        }
    }
    try c.emitInit(d);
}

/// Binds the value on the stack to a pattern, declaring its names as `kind`, and pops it.
fn bindPattern(p: Parser, kind: DeclKind) Error!void {
    const c = p.c;
    try c.enter();
    defer c.leave();
    if (kind == .assign and !(try nestedTarget(p))) return assignTarget(p);
    if (p.is("[")) return arrayPattern(p, kind);
    if (p.is("{")) return objectPattern(p, kind);
    const at = c.tok.start;
    const name = try p.bindingNameOf(kind == .param);
    try bindName(p, name, kind, at);
}

/// Stores the value on the stack into the target an assignment pattern names, and pops it.
fn assignTarget(p: Parser) Error!void {
    const c = p.c;
    const t = try callMember(p);
    switch (t) {
        .name => {},
        .field, .private => try c.emit(.swap),
        .elem, .super_field => {
            try c.emit(.rot3);
            try c.emit(.rot3);
        },
        .value, .call_result, .optional => return c.fail(c.tok.start, "invalid destructuring target"),
    }
    try store(p, t);
    try c.emit(.pop);
}

/// A pattern inside a pattern. With a default, the compiler puts the pattern's code before the
/// default's, as `patternDeclaration` does.
fn nestedPattern(p: Parser, kind: DeclKind) Error!void {
    const c = p.c;
    const start = p.save();
    try skipPattern(p);
    const has_default = p.is("=");
    p.restore(start);
    if (!has_default) return bindPattern(p, kind);
    try c.emit(.dup);
    try c.emit(.push_undefined);
    try c.emit(.seq);
    const to_default = try c.emitJump(.jump_true);
    const assign = c.here();
    try bindPattern(p, kind);
    const done = try c.emitJump(.jump);
    c.func.depth += 1;
    try p.expect("=");
    c.patch(to_default);
    try c.emit(.pop);
    try assignment(p);
    try c.emitLoop(assign);
    c.func.depth -= 1;
    c.patch(done);
}

/// Compiles an assignment expression whose anonymous function or class takes `name`, only
/// when the function is the whole value (ECMA-262 IsAnonymousFunctionDefinition). In
/// `x = function () {}.name` and `x = (() => 0)()` the function keeps the empty name.
fn namedValue(p: Parser, name: []const u8) Error!void {
    const c = p.c;
    // A value nested in an outer one's, such as `x = (() => 0)({ k: v })`, keeps the outer's
    // record for the outer's check.
    const outer = c.hinted;
    defer c.hinted = outer;
    c.hint = .{ .name = name, .at = c.tok.start };
    c.hinted = null;
    try assignment(p);
    c.hint = null;
    const hint = c.hinted orelse return;
    assert(hint.end <= c.prev_end);
    if (!onlyParens(c.lex.src[hint.end..c.prev_end])) {
        hint.func.name = try c.utf16("");
    } else if (name.len == 0) {
        // A computed key lies just below the anonymous function on the stack.
        try c.emit(.name_property);
    }
}

/// Whether `text` holds only closing parentheses, white space, and comments.
fn onlyParens(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "/*")) {
            const end = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return false;
            i = end + 2;
        } else if (std.mem.startsWith(u8, text[i..], "//")) {
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        } else if (text[i] == ')' or std.ascii.isWhitespace(text[i]) or text[i] >= 0x80) {
            i += 1;
        } else return false;
    }
    assert(i == text.len);
    return true;
}

/// Compiles `= value` after a binding or target, which applies when the value is undefined. An
/// anonymous function or class there takes `name` (ECMA-262 NamedEvaluation), unless empty.
fn defaultValue(p: Parser, name: []const u8) Error!void {
    if (!try p.eat("=")) return;
    const skip = try p.c.emitJump(.jump_not_undefined);
    try p.c.emit(.pop);
    if (name.len > 0) try namedValue(p, name) else try assignment(p);
    p.c.patch(skip);
}

fn arrayPattern(p: Parser, kind: DeclKind) Error!void {
    const c = p.c;
    const loc = c.tok.loc;
    try p.expect("[");
    // The pattern reads its source through the iteration protocol, as `for-of` does.
    try c.emit(.get_iter);
    while (!p.is("]")) {
        if (try p.eat(",")) {
            try c.emit(.iter_value);
            try c.emit(.pop);
            continue;
        }
        if (try p.eat("...")) {
            try bindElement(p, kind, .rest);
            break;
        }
        try bindElement(p, kind, .step);
        if (!p.is("]")) try p.expect(",");
    }
    try p.expect("]");
    // The engine records the `[` before it closes the iterator.
    try c.mark(loc);
    try c.emit(.iter_close);
}

const ElementSource = union(enum) { step, rest, computed, field: u16 };

/// A literal followed by a member access is a reference, not a nested pattern.
fn nestedTarget(p: Parser) Error!bool {
    if (!p.is("[") and !p.is("{")) return false;
    const start = p.save();
    defer p.restore(start);
    try skipPattern(p);
    return !p.is(".") and !p.is("[") and !p.is("(");
}

/// Evaluate the reference before IteratorStep or GetV. Its base and unconverted key must
/// survive a suspended getter or default without moving the iterator's handler slots.
fn bindElement(p: Parser, kind: DeclKind, source: ElementSource) Error!void {
    const c = p.c;
    var target: ?Target = null;
    var saved: [2]u16 = undefined;
    var count: u32 = 0;
    if (kind == .@"var" and c.with_depth != 0 and c.tok.kind == .ident and source != .rest) {
        const at = c.tok.start;
        const name = try p.bindingName();
        _ = try c.declare(bindingScope(p, kind), name, kind, at);
        target = try resolveTarget(c, .{ .name = .{ .name = name, .at = at } });
        if (target.?.name.resolved) {
            count = 1;
            saved[0] = try c.declare(c.scope, "", .internal, 0);
            try c.emitInit(saved[0]);
        }
    } else if (kind == .assign and !try nestedTarget(p)) {
        // A plain identifier produces no code before the step that captures `next`.
        if (source == .step or source == .rest) {
            const simple = c.tok.kind == .ident and
                (nextIs(p, ",") or nextIs(p, "]") or nextIs(p, "="));
            if (!simple) try c.emit(.iter_open);
        }
        const t = try callMember(p);
        target = t;
        count = switch (t) {
            .name => 0,
            .field, .private => 1,
            .elem, .super_field => 2,
            else => return c.fail(c.tok.start, "invalid destructuring target"),
        };
        for (saved[0..count]) |*slot| {
            slot.* = try c.declare(c.scope, "", .internal, 0);
            try c.emitInit(slot.*);
        }
    }
    switch (source) {
        .step => try c.emit(.iter_value),
        .rest => try c.emit(.iter_rest),
        .computed => try c.emit(.get_elem),
        .field => |k| try c.emitU16(.get_field, k),
    }
    if (target) |t| {
        if (source != .rest) try defaultValue(p, if (t == .name) t.name.name else "");
        while (count > 0) {
            count -= 1;
            try c.emitU16(.ref_get, saved[count]);
            try c.emit(.swap);
        }
        try store(p, t);
        try c.emit(.pop);
        return;
    }
    if (source == .rest) return bindPattern(p, kind);
    if (p.is("[") or p.is("{")) return nestedPattern(p, kind);
    const at = p.c.tok.start;
    const name = try p.bindingName();
    try defaultValue(p, name);
    try bindName(p, name, kind, at);
}

/// Whether the object pattern after its `{` ends in a rest element.
fn patternHasRest(p: Parser) Error!bool {
    const saved = p.save();
    defer p.restore(saved);
    var guard: u32 = 0;
    while (!p.is("}") and guard < 1 << 20) : (guard += 1) {
        if (p.is("...")) return true;
        try p.skipBalanced();
        if (!try p.eat(",")) break;
    }
    assert(guard < 1 << 20);
    return false;
}

/// Compiles an object pattern on the object on top of the stack. Before a rest element, each
/// computed key stays on the stack under the object, and `object_rest` counts those keys in
/// its high byte and the constant keys it pops in its low byte.
fn objectPattern(p: Parser, kind: DeclKind) Error!void {
    const c = p.c;
    try p.expect("{");
    try c.emit(.to_object);
    const has_rest = try patternHasRest(p);
    var keys: std.ArrayList(u16) = .empty;
    var computed: u32 = 0;
    while (!p.is("}")) {
        try c.emit(.dup);
        if (try p.eat("...")) {
            if (keys.items.len > 0xff or computed > 0xff) return c.fail(c.tok.start, "too many keys");
            for (keys.items) |k| try c.emitU16(.push_const, k);
            try c.emitU16(.object_rest, @intCast(keys.items.len | computed << 8));
            try bindPattern(p, kind);
            break;
        }
        const at = c.tok.start;
        if (try p.eat("[")) {
            try assignment(p);
            try p.expect("]");
            if (kind == .assign or has_rest or c.with_depth != 0) try c.emit(.to_property_key);
            if (has_rest) {
                // `obj obj key` to `key obj obj key`, which keeps the key for the rest.
                try c.emit(.dup);
                try c.emit(.rot4);
                computed += 1;
            }
            try p.expect(":");
            try bindElement(p, kind, .computed);
        } else {
            const is_name = c.tok.kind == .ident;
            const key = try propertyKey(p);
            try keys.append(c.alloc(), key);
            if (try p.eat(":")) {
                try bindElement(p, kind, .{ .field = key });
            } else {
                try c.emitU16(.get_field, key);
                if (!is_name) return p.unexpected();
                const name = c.lex.src[at..c.prev_end];
                // The engine names every shorthand `eval` or `arguments` a destructuring target.
                if (!c.sloppy() and strictReserved(name)) {
                    return c.fail(c.tok.start, "invalid destructuring target");
                }
                // ECMA-262 14.3.3 and 13.15.5: a shorthand binds an identifier, never a
                // reserved word, and `await` only where it is no keyword.
                if (c.reservedName(name) or (same(name, "await") and awaitReserved(c))) {
                    return c.fail(at, "invalid destructuring target");
                }
                try defaultValue(p, name);
                if (kind == .assign) {
                    try store(p, .{ .name = .{ .name = name, .at = at } });
                    try c.emit(.pop);
                } else {
                    try bindName(p, name, kind, at);
                }
            }
        }
        if (!p.is("}")) try p.expect(",");
    }
    try p.expect("}");
    try c.emit(.pop);
    var i: u32 = 0;
    while (i < computed) : (i += 1) try c.emit(.pop);
}

/// A property name: an identifier, string, or number, as a string constant.
fn propertyKey(p: Parser) Error!u16 {
    const c = p.c;
    const t = c.tok;
    const key = switch (t.kind) {
        .ident, .escaped_ident => try c.nameConst(p.text()),
        .string => try c.addConst(.{ .string = try decodeString(c, p.text()) }),
        .number => try c.addConst(.{ .string = try c.utf16(try numberKey(c, p.text())) }),
        .bigint => try c.addConst(.{ .string = try c.utf16(try bigintKey(c, p.text())) }),
        else => return p.unexpected(),
    };
    try p.advance();
    return key;
}

// ECMA-262 UpdateEmpty, as in djs 21eda41a, compiler/stmt.rs. Reset outside the loop
// so an empty iteration preserves the last value from an earlier iteration.
fn resetCompletion(p: Parser) Error!void {
    if (!p.c.completion or p.c.func.parent != null) return;
    try p.c.emit(.push_undefined);
    try p.c.emitRef("%completion", .set);
}

fn ifStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    try p.advance();
    try p.expect("(");
    try expression(p);
    try p.expect(")");
    const skip = try c.emitJump(.jump_false);
    try ifBranch(p);
    if (p.is("else")) {
        try p.advance();
        const over = try c.emitJump(.jump);
        c.patch(skip);
        try ifBranch(p);
        c.patch(over);
    } else c.patch(skip);
}

fn ifBranch(p: Parser) Error!void {
    if (!p.c.sloppy() or !p.is("function") or nextIs(p, "*")) return substatement(p);
    _ = try p.c.openScope(false);
    try statement(p);
    try p.c.closeScope();
}

/// Whether a declaration starts here, which a single-statement context refuses (ECMA-262 14.6,
/// 14.7, and 14.13): `let`, `const`, a function, a class, or an async function.
fn declarationStarts(p: Parser) bool {
    if (p.is("let")) return !p.c.sloppy() or nextIs(p, "[");
    if (p.is("const") or p.is("function") or p.is("class")) return true;
    return p.is("async") and isAsyncFunction(p);
}

/// A statement in the body of `if`, a loop, or a label: a lexical declaration needs a block.
fn substatement(p: Parser) Error!void {
    if (p.c.sloppy() and p.c.tok.kind == .ident and nextIs(p, ":")) {
        const saved = p.save();
        while (p.c.tok.kind == .ident and nextIs(p, ":")) {
            try p.advance();
            try p.advance();
        }
        if (p.is("function")) return p.c.fail(p.c.tok.start, "invalid labelled function");
        p.restore(saved);
    }
    if (declarationStarts(p)) {
        return p.c.fail(p.c.tok.start, "lexical declaration cannot appear in a single-statement context");
    }
    _ = try p.c.openScope(false);
    if (p.is("let")) try expressionStatement(p) else try statement(p);
    try p.c.closeScope();
}

fn pushLoop(p: Parser, keep: u32, is_switch: bool) Error!*Loop {
    const c = p.c;
    const loop = try c.alloc().create(Loop);
    loop.* = .{ .depth = c.func.depth, .keep = keep, .tries = @intCast(c.func.tries.items.len), .is_switch = is_switch };
    loop.labels = try c.alloc().dupe([]const u8, c.func.labels.items);
    c.func.labels.clearRetainingCapacity();
    try c.func.loops.append(c.alloc(), loop);
    return loop;
}

fn popLoop(p: Parser, loop: *Loop, continue_target: u32) void {
    const c = p.c;
    for (loop.continues.items) |j| c.patchTo(j, continue_target);
    for (loop.breaks.items) |j| c.patch(j);
    assert(c.func.loops.getLast() == loop);
    _ = c.func.loops.pop();
}

fn whileStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    try p.advance();
    const top = c.here();
    try p.expect("(");
    try expression(p);
    try p.expect(")");
    const exit = try c.emitJump(.jump_false);
    const loop = try pushLoop(p, 0, false);
    try substatement(p);
    try c.emitLoop(top);
    c.patch(exit);
    popLoop(p, loop, top);
}

fn doStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    try p.advance();
    const top = c.here();
    const loop = try pushLoop(p, 0, false);
    try substatement(p);
    const cont = c.here();
    if (!p.is("while")) return p.unexpected();
    try p.advance();
    try p.expect("(");
    try expression(p);
    try p.expect(")");
    _ = try p.eat(";");
    const back = try c.emitJump(.jump_true);
    c.patchTo(back, top);
    popLoop(p, loop, cont);
}

fn forStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    const loc = c.tok.loc;
    try p.advance();
    if (p.is("await")) {
        if (!c.func.is_async) return c.fail(c.tok.start, "unsupported syntax");
        try p.advance();
        return forAwait(p, loc);
    }
    try p.expect("(");
    const head = try c.openScope(false);
    const start = p.save();
    var kind: ?DeclKind = null;
    const using_kind = forUsingAhead(p);
    if (using_kind != .none) {
        if (using_kind == .async) try p.advance();
        try p.advance();
        const binding = p.save();
        _ = try p.identName();
        try forEachUsing(p, binding, using_kind == .async, loc);
        try c.closeScope();
        return;
    }
    const resource = usingAhead(p);
    if (resource != .none) {
        const frame = try usingOpen(p);
        try usingDeclaration(p, resource == .async);
        try forClassic(p, head);
        try usingClose(p, frame, resource == .async);
        try c.closeScope();
        return;
    }
    if (letDeclaration(p) or p.is("const") or p.is("var")) {
        kind = if (p.is("let")) .let else if (p.is("const")) .@"const" else .@"var";
        try p.advance();
        const binding = p.save();
        try skipPattern(p);
        if (p.is("=")) {
            try p.advance();
            const init = p.save();
            if (try forTargetAhead(p) and p.is("in")) {
                if (!c.sloppy() or kind != .@"var" or binding.tok.kind != .ident)
                    return c.fail(c.tok.start, "invalid for-in initializer");
                const previous = c.for_separator;
                c.for_separator = c.tok.start;
                p.restore(init);
                try namedValue(p, c.lex.src[binding.tok.start..binding.tok.end]);
                c.for_separator = previous;
                if (!p.is("in")) return p.unexpected();
                const end = p.save();
                p.restore(binding);
                try bindPattern(p, .@"var");
                p.restore(end);
                try forEach(p, binding, .@"var", loc);
                return c.closeScope();
            }
            p.restore(start);
            try forInit(p);
            try forClassic(p, head);
            return c.closeScope();
        }
        if (p.is("of") or p.is("in")) {
            try forEach(p, binding, kind.?, loc);
            try c.closeScope();
            return;
        }
    } else if (p.is("async") and try arrowAhead(p) != null) {
        try forInit(p);
        try forClassic(p, head);
        try c.closeScope();
        return;
    } else if (c.tok.kind == .ident and !c.reservedName(p.text())) {
        const binding = p.save();
        const is_async = p.is("async");
        _ = try p.identName();
        // ECMA-262 14.7.5: `for (async of` is refused, for its likeness to an async arrow.
        if (is_async and p.is("of")) return c.fail(c.tok.start, "invalid for-of left-hand side");
        if (p.is("of") or p.is("in")) {
            try forEach(p, binding, null, loc);
            try c.closeScope();
            return;
        }
    }
    p.restore(start);
    // Any other target, such as `o[k]`, `a.b`, or `[x, y]`, ends at a top-level `of` or `in`.
    const starts_let = p.is("let");
    if (try forTargetAhead(p)) {
        if (starts_let and p.is("of")) return c.fail(c.tok.start, "invalid for-of left-hand side");
        try forEach(p, start, .assign, loc);
        try c.closeScope();
        return;
    }
    p.restore(start);
    try forInit(p);
    try forClassic(p, head);
    try c.closeScope();
}

fn forInit(p: Parser) Error!void {
    if (try p.eat(";")) return;
    if (letDeclaration(p) or p.is("const") or p.is("var")) {
        const start = p.save();
        const previous = p.c.for_separator;
        defer p.c.for_separator = previous;
        while (!try forTargetAhead(p) and p.is("=")) try p.advance();
        if (p.is("in")) p.c.for_separator = p.c.tok.start;
        p.restore(start);
        try declaration(p);
    } else {
        try expression(p);
        try p.c.emit(.pop);
    }
    try p.expect(";");
}

fn forClassic(p: Parser, head: *Scope) Error!void {
    const c = p.c;
    // The first test already runs in a fresh iteration environment.
    for (head.decls.items) |d| if (c.func.decls.items[d].kind == .let) {
        try c.emitU16(.ref_copy, d);
    };
    const top = c.here();
    var exit: ?u32 = null;
    if (!p.is(";")) {
        try expression(p);
        exit = try c.emitJump(.jump_false);
    }
    try p.expect(";");
    // With a test and an update, the compiler moves the update after the body, so the locations
    // an error reports follow the same order. The update is parsed after the body here.
    if (exit != null and !p.is(")")) return forUpdateLast(p, head, top, exit.?);
    const to_body = try c.emitJump(.jump);
    const update = c.here();
    for (head.decls.items) |d| try c.emitU16(.ref_copy, d);
    if (!p.is(")")) {
        try expression(p);
        try c.emit(.pop);
    }
    try p.expect(")");
    try c.emitLoop(top);
    c.patch(to_body);
    const loop = try pushLoop(p, 0, false);
    try substatement(p);
    try c.emitLoop(update);
    if (exit) |e| c.patch(e);
    popLoop(p, loop, update);
}

/// The body, then the update and the jump back to the test at `top`.
fn forUpdateLast(p: Parser, head: *Scope, top: u32, exit: u32) Error!void {
    const c = p.c;
    const update_at = p.save();
    // The update may be a comma expression, so the scan stops only at the closing `)`.
    try p.skipUntil(.closing);
    try p.expect(")");
    const loop = try pushLoop(p, 0, false);
    try substatement(p);
    const after = p.save();
    const update = c.here();
    p.restore(update_at);
    for (head.decls.items) |d| try c.emitU16(.ref_copy, d);
    try expression(p);
    try c.emit(.pop);
    if (!p.is(")")) return p.unexpected();
    p.restore(after);
    try c.emitLoop(top);
    c.patch(exit);
    popLoop(p, loop, update);
    assert(update > top);
}

/// Whether the `for` head at the cursor holds an assignment target and then `of` or `in` at
/// its top level, before any `;` or unmatched closing bracket. Leaves the cursor at that `of`
/// or `in`, or where the scan stopped.
fn forTargetAhead(p: Parser) Error!bool {
    var depth: u32 = 0;
    var consequent: u32 = 0;
    var prev: ?Token = null;
    var value = false;
    var tokens: u32 = 0;
    while (p.c.tok.kind != .eof) : (tokens += 1) {
        assert(tokens < std.math.maxInt(u32));
        if (depth == 0 and p.is("?")) consequent += 1;
        if (depth == 0 and p.is(":")) consequent -|= 1;
        const after_dot = p.follows(prev, ".") or p.follows(prev, "?.");
        if (depth == 0 and consequent == 0 and tokens > 0 and !after_dot and
            (p.is("of") or p.is("in"))) return true;
        const closes = p.is("]") or p.is("}") or p.is(")");
        if (depth == 0 and (closes or p.is(";") or p.is("="))) return false;
        if (p.is("[") or p.is("{") or p.is("(")) depth += 1;
        if (closes) depth -= 1;
        // A regular expression can hold brackets and quotes that are not tokens.
        if (!value and (p.is("/") or p.is("/="))) p.c.tok = p.c.lex.regexp(p.c.tok.start);
        if (p.c.tok.kind == .template_head) try p.skipTemplate();
        value = p.endsValue(prev, value);
        prev = p.c.tok;
        try p.advance();
    }
    return false;
}

/// Stores the value on the stack into a `for` head's target and pops it: a pattern, or a
/// member or name that parentheses may wrap, as in `for ((o.p) of xs)`.
fn forAssign(p: Parser) Error!void {
    const c = p.c;
    if (try nestedTarget(p)) return bindPattern(p, .assign);
    try c.enter();
    defer c.leave();
    var parens: u32 = 0;
    while (try p.eat("(")) parens += 1;
    const t = try callMember(p);
    for (0..parens) |_| try p.expect(")");
    switch (t) {
        .name => {},
        .field, .private => try c.emit(.swap),
        .elem, .super_field => {
            try c.emit(.rot3);
            try c.emit(.rot3);
        },
        .call_result => {
            try c.emit(.throw_call_target);
            try c.emit(.pop);
            return c.emit(.pop);
        },
        .value, .optional => return c.fail(c.tok.start, "invalid for in/of left hand-side"),
    }
    // The scan found `of` or `in`, but a head such as `a b of xs` holds more than a target.
    if (!p.is("of") and !p.is("in")) {
        return c.fail(c.tok.start, "expected 'of' or 'in' in for control expression");
    }
    try store(p, t);
    try c.emit(.pop);
}

/// `for (binding of iterable)` and `for (binding in object)`. `binding` is the saved position
/// of the pattern, which binds on each iteration in a fresh scope.
fn forEach(p: Parser, binding: Saved, kind: ?DeclKind, loc: u32) Error!void {
    const c = p.c;
    const is_of = p.is("of");
    try p.advance();
    if (is_of) try assignment(p) else try expression(p);
    try p.expect(")");
    if (is_of) try c.emit(.get_iter) else {
        // `for_in` leaves the keys, and the position starts at 0.
        try c.emit(.for_in);
        try c.emitU8(.push_i8, 0);
    }
    const top = c.here();
    const exit = try c.emitJump(.iter_next);
    const body = p.save();
    p.restore(binding);
    const iteration = try c.openScope(false);
    if (kind == .assign) try forAssign(p) else if (kind) |k| try bindPattern(p, k) else {
        const at = c.tok.start;
        const name = try p.identName();
        if (!c.sloppy() and strictReserved(name)) return c.fail(at, "invalid lvalue in strict mode");
        try c.emitRef(name, .set);
    }
    // The right side captures distinct bindings that never leave the temporal dead zone.
    if (kind == .let or kind == .@"const") {
        const head = iteration.parent.?;
        for (head.refs.items) |index| {
            const name = c.refs.items[index].name;
            if (iteration.names.contains(name) and !head.names.contains(name)) {
                _ = try c.declare(head, name, .let, loc);
            }
        }
    }
    p.restore(body);
    const loop = try pushLoop(p, 2, false);
    loop.depth -= 2;
    try substatement(p);
    try c.closeScope();
    try c.emitLoop(top);
    c.patch(exit);
    // The engine records the `for` token's location where the loop closes its iterator.
    if (is_of) try c.mark(loc);
    try c.emit(.iter_close);
    popLoop(p, loop, top);
}

/// Whether a `for` head starts `using name of` or `await using name of`.
fn forUsingAhead(p: Parser) Using {
    const kind = usingAhead(p);
    if (kind == .none) return .none;
    const saved = p.save();
    defer p.restore(saved);
    if (kind == .async) p.advance() catch {
        p.forget(saved);
        return .none;
    };
    p.advance() catch {
        p.forget(saved);
        return .none;
    };
    p.advance() catch {
        p.forget(saved);
        return .none;
    };
    return if (p.is("of")) kind else .none;
}

/// `for (using x of iterable)`: each value joins a resource list of its own iteration, which
/// the iteration's finally block disposes of, as a block with `using x = value` would.
fn forEachUsing(p: Parser, binding: Saved, is_async: bool, loc: u32) Error!void {
    const c = p.c;
    try p.expect("of");
    try assignment(p);
    try p.expect(")");
    try c.emit(.get_iter);
    const top = c.here();
    const exit = try c.emitJump(.iter_next);
    const body = p.save();
    _ = try c.openScope(false);
    const item = try c.declare(c.scope, "%item", .let, loc);
    try c.emitInit(item);
    const loop = try pushLoop(p, 2, false);
    loop.depth -= 2;
    const frame = try usingOpen(p);
    p.restore(binding);
    const at = c.tok.start;
    const name = try p.identName();
    try c.emitRef("%using", .get);
    try c.emitRef("%item", .get);
    try c.emitU8(.using_add, @intFromBool(is_async));
    try c.emitInit(try c.declare(c.scope, name, .@"const", at));
    // The iterable sees an uninitialized binding distinct from the iteration's binding.
    _ = try c.declare(c.scope.parent.?, name, .@"const", at);
    p.restore(body);
    try substatement(p);
    try usingClose(p, frame, is_async);
    try c.closeScope();
    try c.emitLoop(top);
    c.patch(exit);
    try c.mark(loc);
    try c.emit(.iter_close);
    popLoop(p, loop, top);
}

/// `for await (binding of iterable)`, compiled as ECMA-262's ForIn/OfBodyEvaluation with an
/// async iterator. The loop runs inside a try block whose catch closes the iterator and throws
/// again, and a finally block that closes it on `break` and `return`, awaiting `return()`.
/// Running out of values leaves both blocks without closing. The iterator record lives in a
/// hidden constant of the loop's head scope.
fn forAwait(p: Parser, loc: u32) Error!void {
    const c = p.c;
    try p.expect("(");
    const head = try c.openScope(false);
    var kind: ?DeclKind = null;
    if (p.is("let") or p.is("const") or p.is("var")) {
        kind = if (p.is("let")) .let else if (p.is("const")) .@"const" else .@"var";
        try p.advance();
    }
    const binding = p.save();
    try skipPattern(p);
    if (!p.is("of")) return p.unexpected();
    try p.advance();
    const marks = c.func.lines.items.len;
    try assignment(p);
    // The engine reports a bad step result at the last position the iterable recorded.
    const lines = c.func.lines.items;
    const source_loc = if (lines.len > marks) lines[lines.len - 1] else loc;
    try p.expect(")");
    // The engine reports a failure to open the iterator at the function's own position.
    try c.mark(c.func.pos);
    try c.emitU8(.async_iter, async_open);
    const record = try c.declare(head, "%async", .@"const", loc);
    try c.emitInit(record);
    const open = try c.declare(head, "%open", .let, loc);
    try c.emitU8(.push_i8, 0);
    try c.emitInit(open);
    const base = c.func.depth;
    const loop = try pushLoop(p, 0, false);
    const finally_jumps = try c.alloc().create(Jumps);
    finally_jumps.* = .empty;
    const finally_handler = try c.emitJump(.try_finally);
    try c.func.tries.append(c.alloc(), .{ .finally = finally_jumps, .depth = base });
    const catch_handler = try c.emitJump(.try_begin);
    try c.func.tries.append(c.alloc(), .{ .finally = null, .depth = base });
    loop.continue_tries = @intCast(c.func.tries.items.len);
    const top = c.here();
    try c.emitU8(.push_i8, 0);
    try c.emitRef("%open", .set);
    try c.emitRef("%async", .get);
    try c.emitU8(.async_iter, async_next);
    try c.emitAwait();
    try c.mark(source_loc);
    try c.emitU8(.async_iter, async_check);
    try c.emit(.dup);
    try c.emitU16(.get_field, try c.nameConst("done"));
    const done = try c.emitJump(.jump_true);
    try c.emitU16(.get_field, try c.nameConst("value"));
    try c.emitU8(.push_i8, 1);
    try c.emitRef("%open", .set);
    try forAwaitBody(p, binding, kind);
    try c.emitLoop(top);
    c.patch(done);
    c.func.depth = base + 1;
    try c.emit(.pop);
    _ = c.func.tries.pop();
    try c.emit(.try_end);
    _ = c.func.tries.pop();
    try c.emit(.try_end);
    const exit = try c.emitJump(.jump);
    try forAwaitClose(p, .{ catch_handler, finally_handler }, finally_jumps, base, loc);
    c.patch(exit);
    c.func.depth = base;
    popLoop(p, loop, top);
    try c.closeScope();
}

/// Binds the value on the stack in a fresh scope and compiles the loop body.
fn forAwaitBody(p: Parser, binding: Saved, kind: ?DeclKind) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    const body = p.save();
    p.restore(binding);
    _ = try c.openScope(false);
    if (kind) |k| try bindPattern(p, k) else try bindPattern(p, .assign);
    p.restore(body);
    try substatement(p);
    try c.closeScope();
    assert(c.func.depth + 1 == depth);
}

/// The handlers of a `for await` loop: the catch closes the iterator, ignoring what closing
/// throws, and throws the first exception again. The finally closes it and requires an object
/// from `return()`.
fn forAwaitClose(p: Parser, handlers: [2]u32, jumps: *Jumps, base: u32, loc: u32) Error!void {
    const catch_handler = handlers[0];
    const finally_handler = handlers[1];
    const c = p.c;
    c.patch(catch_handler);
    c.func.depth = base + 1;
    // A failure of `next()`, of awaiting it, or of reading its result closes nothing.
    try c.emitRef("%open", .get);
    const shut = try c.emitJump(.jump_false);
    const inner = try c.emitJump(.try_begin);
    try forAwaitReturn(p, false, loc);
    try c.emit(.try_end);
    const rethrow = try c.emitJump(.jump);
    c.patch(inner);
    c.func.depth = base + 2;
    try c.emit(.pop);
    c.patch(rethrow);
    c.patch(shut);
    try c.emit(.try_end);
    try c.emit(.throw);
    c.patch(finally_handler);
    for (jumps.items) |j| c.patch(j);
    c.func.depth = base + 2;
    try forAwaitReturn(p, true, loc);
    try c.emit(.finally_end);
    assert(c.func.depth == base);
}

/// Calls the iterator's `return()` if it has one and awaits what it returns.
fn forAwaitReturn(p: Parser, check: bool, loc: u32) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    try c.emitRef("%async", .get);
    try c.emitU8(.async_iter, async_return);
    try c.emit(.dup);
    try c.emitRef("%async", .get);
    try c.emit(.seq);
    const absent = try c.emitJump(.jump_true);
    try c.emitAwait();
    if (check) {
        try c.mark(loc);
        try c.emitU8(.async_iter, async_object);
    }
    c.patch(absent);
    try c.emit(.pop);
    assert(c.func.depth == depth);
}

/// The operand of `async_iter`.
pub const async_open: u8 = 0;
pub const async_next: u8 = 1;
pub const async_return: u8 = 2;
pub const async_check: u8 = 3;
pub const async_object: u8 = 4;
pub const async_await: u8 = 5;
pub const async_delegate: u8 = 6;

fn returnStatement(p: Parser) Error!void {
    const c = p.c;
    // ECMA-262 15.7.1: a static block or field initializer is no function body for `return`.
    // A cell's top level accepts one and returns its value, as djs's script bodies do.
    const cell_top = c.func.parent == null and c.cell_value and c.func.is_async;
    if ((c.func.parent == null and !cell_top) or c.func.is_initializer) {
        return c.fail(c.tok.start, "return not in a function");
    }
    try p.advance();
    if (p.is(";") or p.is("}") or c.tok.kind == .eof or c.tok.newline) {
        try c.emit(.push_undefined);
    } else {
        try expression(p);
        if (c.func.is_async and c.func.is_generator) try c.emitAwait();
    }
    try c.emit(.ret);
    try p.semicolon();
}

/// `break` or `continue`: unwinds the operand stack and the try blocks it leaves, running
/// each `finally` on the way through a chain of returns from each.
fn jumpStatement(p: Parser, is_break: bool) Error!void {
    const c = p.c;
    try p.advance();
    var label: ?[]const u8 = null;
    var label_at = c.tok.start;
    if (c.tok.kind == .ident and !c.tok.newline and !isReserved(p.text())) {
        label = p.text();
        label_at = c.tok.start;
        try p.advance();
    }
    const loops = c.func.loops.items;
    var i = loops.len;
    const loop = while (i > 0) {
        i -= 1;
        const l = loops[i];
        if (label) |name| {
            if (!hasLabel(l, name)) continue;
            if (!is_break and (l.is_switch or l.is_label)) return c.fail(c.tok.start, "continue must be inside loop");
            break l;
        }
        if (l.is_label) continue;
        if (is_break or !l.is_switch) break l;
    } else return c.fail(if (label != null) label_at else c.tok.start, if (label != null) "break/continue label not found" else if (is_break) "break must be inside loop or switch" else "continue must be inside loop");
    try p.semicolon();
    const keep: u32 = if (is_break) 0 else loop.keep;
    const depth = c.func.depth;
    const left = try closeLoops(p, i, is_break);
    const outer = if (is_break) loop.tries else loop.continue_tries orelse loop.tries;
    try leaveTries(p, outer, left);
    while (c.func.depth > loop.depth + keep) try c.emit(.pop);
    const j = try c.emitJump(.jump);
    try (if (is_break) &loop.breaks else &loop.continues).append(c.alloc(), j);
    c.func.depth = depth;
}

/// Closes the iterator of each for-of loop that a jump to loop `target` leaves, innermost first,
/// leaving the try blocks inside each one before it. A `continue` keeps the target's own.
/// Returns how many try blocks stay entered.
fn closeLoops(p: Parser, target: usize, is_break: bool) Error!u32 {
    const c = p.c;
    const loops = c.func.loops.items;
    var left: u32 = @intCast(c.func.tries.items.len);
    var i = loops.len;
    while (i > target) {
        i -= 1;
        const l = loops[i];
        if (l.keep != 2) continue;
        if (i == target and !is_break) break;
        try leaveTries(p, l.tries, left);
        left = @min(left, l.tries);
        while (c.func.depth > l.depth + 2) try c.emit(.pop);
        try c.emit(.iter_close);
    }
    assert(i >= target);
    return left;
}

fn hasLabel(loop: *const Loop, name: []const u8) bool {
    for (loop.labels) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

/// `name: statement`. A loop or switch takes the label itself, and any other statement runs
/// inside a label-only entry that `break name` leaves.
fn labeledStatement(p: Parser) Error!void {
    const c = p.c;
    if (awaitReserved(c) and same(p.text(), "await")) return c.fail(c.tok.start, "invalid use of 'await'");
    // ECMA-262 14.13.1 ContainsDuplicateLabels: a label never nests inside itself.
    const nested = for (c.func.loops.items) |l| {
        if (hasLabel(l, p.text())) break true;
    } else for (c.func.labels.items) |l| {
        if (same(l, p.text())) break true;
    } else false;
    if (nested) return c.fail(c.tok.start, "duplicate label");
    try c.func.labels.append(c.alloc(), p.text());
    try p.advance();
    try p.expect(":");
    // ECMA-262 14.13.1: strict code has no labelled function declarations, and a label never
    // takes a lexical declaration.
    if (p.is("function")) {
        if (!c.sloppy() or nextIs(p, "*")) return c.fail(c.tok.start, "function declarations can't be labelled");
    } else if (declarationStarts(p)) {
        const message = "lexical declaration cannot appear in a single-statement context";
        return c.fail(c.tok.start, message);
    }
    const takes = p.is("for") or p.is("while") or p.is("do") or p.is("switch") or
        (c.tok.kind == .ident and !isReserved(p.text()) and nextIs(p, ":"));
    if (takes) return statement(p);
    const loop = try pushLoop(p, 0, false);
    loop.is_label = true;
    if (p.is("let")) try expressionStatement(p) else try statement(p);
    popLoop(p, loop, c.here());
}

/// Leaves the try blocks above index `outer`, innermost first, down to stack depth `depth`.
/// Leaves the try blocks from index `from` down to `outer`, running each `finally`.
fn leaveTries(p: Parser, outer: u32, from: u32) Error!void {
    const c = p.c;
    var t: u32 = from;
    while (t > outer) {
        t -= 1;
        const entry = c.func.tries.items[t];
        while (c.func.depth > entry.depth) try c.emit(.pop);
        try c.emit(.try_end);
        if (entry.finally) |jumps| {
            // The finally block's `finally_end` jumps to the code after this jump. The address
            // is a jump operand, so the peephole pass moves it with the code.
            const resume_at = try c.emitJump(.push_resume);
            try c.emitU8(.push_i8, 3);
            try jumps.append(c.alloc(), try c.emitJump(.jump));
            c.func.depth -= 2;
            c.patch(resume_at);
        }
    }
    assert(t <= from);
}

fn tryStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    try p.advance();
    const finally_jumps = try c.alloc().create(Jumps);
    finally_jumps.* = .empty;
    // Look ahead for a finally clause to install its handler outside the catch.
    const has_finally = try hasFinally(p);
    var finally_handler: u32 = 0;
    if (has_finally) {
        finally_handler = try c.emitJump(.try_finally);
        try c.func.tries.append(c.alloc(), .{ .finally = finally_jumps, .depth = c.func.depth });
    }
    const catch_handler = try c.emitJump(.try_begin);
    try c.func.tries.append(c.alloc(), .{ .finally = null, .depth = c.func.depth });
    try block(p);
    _ = c.func.tries.pop();
    try c.emit(.try_end);
    const over = try c.emitJump(.jump);
    c.patch(catch_handler);
    c.func.depth += 1;
    if (p.is("catch")) {
        try resetCompletion(p);
        try p.advance();
        try catchClause(p);
    } else try c.emit(.throw);
    c.patch(over);
    if (!has_finally) return;
    _ = c.func.tries.pop();
    try p.expect("finally");
    try c.emit(.try_end);
    try c.emit(.push_undefined);
    try c.emitU8(.push_i8, 0);
    c.patch(finally_handler);
    for (finally_jumps.items) |j| c.patch(j);
    // Only a normal exit from finally restores the try or catch value.
    const save = c.completion and c.func.parent == null;
    if (save) {
        try c.emitRef("%completion", .get);
        try resetCompletion(p);
    }
    try block(p);
    if (save) try c.emitRef("%completion", .set);
    try c.emit(.finally_end);
}

fn hasFinally(p: Parser) Error!bool {
    const saved = p.save();
    defer p.restore(saved);
    try skipBlock(p);
    if (p.is("catch")) {
        try p.advance();
        if (try p.eat("(")) {
            try p.skipUntil(.closing);
            try p.expect(")");
        }
        try skipBlock(p);
    }
    return p.is("finally");
}

fn skipBlock(p: Parser) Error!void {
    try p.expect("{");
    try p.skipUntil(.closing);
    try p.expect("}");
    assert(p.c.prev_end > 0);
}

fn catchClause(p: Parser) Error!void {
    const c = p.c;
    const scope = try c.openScope(false);
    if (try p.eat("(")) {
        const simple = c.tok.kind == .ident;
        if (simple) {
            const at = c.tok.start;
            const name = try p.bindingName();
            try c.emitInit(try c.declare(scope, name, .let, at));
        } else try bindPattern(p, .let);
        if (typescript and c.typed) try Ts.annotation(p);
        if (simple and scope.decls.items.len == 1) scope.catch_param = scope.decls.items[0];
        try p.expect(")");
        // A parameter initializer sees the catch bindings but not the block's declarations.
        // Keep the names in scope to reject a lexical redeclaration in that block.
        for (scope.refs.items) |index| try c.resolve(scope, index);
        scope.refs.clearRetainingCapacity();
    } else try c.emit(.pop);
    try p.expect("{");
    try statementList(p);
    try p.expect("}");
    try c.closeScope();
}

fn switchStatement(p: Parser) Error!void {
    const c = p.c;
    try resetCompletion(p);
    try p.advance();
    try p.expect("(");
    try expression(p);
    try p.expect(")");
    try p.expect("{");
    _ = try c.openScope(false);
    const loop = try pushLoop(p, 0, true);
    var next_test: ?u32 = try c.emitJump(.jump);
    var default_at: ?u32 = null;
    while (!p.is("}")) {
        const into_body = try c.emitJump(.jump);
        if (p.is("default")) {
            // ECMA-262 14.12: a CaseBlock has at most one DefaultClause.
            if (default_at != null) return c.fail(c.tok.start, "duplicate default clause");
            try p.advance();
            default_at = c.here();
        } else {
            if (!p.is("case")) return p.unexpected();
            try p.advance();
            if (next_test) |j| c.patch(j);
            c.func.depth = loop.depth;
            try c.emit(.dup);
            try expression(p);
            try c.emit(.seq);
            next_test = try c.emitJump(.jump_false);
        }
        try p.expect(":");
        c.patch(into_body);
        while (!p.is("case") and !p.is("default") and !p.is("}")) try statement(p);
    }
    const to_end = try c.emitJump(.jump);
    if (next_test) |j| {
        if (default_at) |d| c.patchTo(j, d) else c.patch(j);
    } else if (default_at) |d| try c.emitLoop(d);
    c.patch(to_end);
    try c.closeScope();
    try p.expect("}");
    popLoop(p, loop, c.here());
    try c.emit(.pop);
}

fn expression(p: Parser) Error!void {
    try assignment(p);
    while (try p.eat(",")) {
        try p.c.emit(.pop);
        try assignment(p);
    }
}

// Object Environment Records resolve from inside out. The fallback remains a normal
// lexical reference, including when a closure outlives the `with` statement.
fn objectRef(c: *Compiler, name: []const u8, access: Access, method: bool) Error!bool {
    if (c.with_depth == 0) return false;
    var scope: ?*Scope = c.scope;
    var exits: std.ArrayList(u32) = .empty;
    const depth = c.func.depth;
    environments: while (scope) |s| : (scope = s.parent) {
        if (s.names.get(name)) |id| {
            const kind = s.func.decls.items[id].kind;
            if (s.parent != null or !s.eval_object or !s.func.non_strict or
                (kind != .@"var" and kind != .function)) break;
        }
        const hidden = s.with_object orelse continue;
        if (s.func.parent == null and c.eval_scope != 0) {
            // Eval captures arrive innermost first. A nearer local shadows this object.
            for (s.func.caps.items) |cap| {
                if (same(cap.name, hidden)) break;
                if (same(cap.name, name)) break :environments;
            }
        }
        const skip = if (s != c.scope) try c.emitJump(.jump) else null;
        const key = try c.nameConst(name);
        try c.emitRef(hidden, .get);
        try c.emitU16(.push_const, key);
        try c.emit(.with_has);
        const miss = try c.emitJump(.jump_false);
        if (method and s.eval_object) try c.emit(.push_undefined);
        try c.emitRef(hidden, .get);
        switch (access) {
            .get, .typeof => {
                if (method and !s.eval_object) try c.emit(.dup);
                try c.emitU16(.push_const, key);
                try c.emit(.with_get);
            },
            .delete => try c.emitU16(.delete_field, key),
            .set => {
                try c.emit(.swap);
                try c.emitU16(.push_const, key);
                try c.emit(.with_set);
            },
            .base => {},
        }
        try exits.append(c.alloc(), try c.emitJump(.jump));
        c.func.depth = depth;
        c.patch(miss);
        if (skip) |at| try c.func.lookups.append(c.alloc(), .{
            .scope = c.scope,
            .env = s,
            .name = name,
            .skip = at,
            .miss = c.here(),
        });
    }
    if (exits.items.len == 0) return false;
    if (method) try c.emit(.push_undefined);
    if (access == .set) try c.emit(.dup);
    if (access == .base) try c.emit(.push_undefined) else try c.emitRef(name, access);
    for (exits.items) |exit| c.patch(exit);
    return true;
}

// Resolve before the getter or right-hand side can change the environment. An undefined
// base selects the ordinary lexical store, even if eval introduces a closer binding.
fn resolveTarget(c: *Compiler, target: Target) Error!Target {
    var t = target;
    if (t == .name) t.name.resolved = try objectRef(c, t.name.name, .base, false);
    return t;
}

fn materialize(p: Parser, t: Target) Error!void {
    const c = p.c;
    switch (t) {
        .value, .call_result => {},
        .optional => |ref| {
            if (ref.field) |k| try c.emitU16(.get_field, k) else try c.emit(.get_elem);
            for (ref.exits) |j| c.patch(j);
        },
        .name => |n| {
            try c.mark(n.at);
            if (!try objectRef(c, n.name, .get, false)) try c.emitRef(n.name, .get);
        },
        .field => |k| try c.emitU16(.get_field, k),
        .elem => try c.emit(.get_elem),
        .private => |name| {
            try c.emitRef(name, .get);
            try c.emit(.get_private);
        },
        .super_field => {
            try c.emitRef("this", .get);
            try c.emit(.get_super);
        },
    }
}

/// `yield value`, `yield`, or `yield* iterable`, which `delegate` runs to the end.
fn yieldExpression(p: Parser) Error!void {
    const c = p.c;
    if (c.func.in_params) return c.fail(c.tok.start, "yield is not allowed in parameters");
    try p.advance();
    // `yield` takes no `*` across a line break (ECMA-262 15.5, `[no LineTerminator here]`).
    if (!c.tok.newline and try p.eat("*")) {
        try assignment(p);
        if (c.func.is_async) {
            try c.emitU8(.async_iter, async_delegate);
            return c.emit(.yield);
        }
        try c.emit(.get_iter_all);
        return c.emit(.delegate);
    }
    const ends = [_][]const u8{ ")", "]", "}", ",", ";", ":" };
    const bare = c.tok.newline or c.tok.kind == .eof or for (ends) |e| {
        if (p.is(e)) break true;
    } else false;
    if (bare) try c.emit(.push_undefined) else try assignment(p);
    try c.emit(.yield);
}

fn assignment(p: Parser) Error!void {
    const c = p.c;
    try c.enter();
    defer c.leave();
    if (try arrowAhead(p)) |is_async| {
        const start = c.tok.start;
        const loc = c.tok.loc;
        if (is_async) try p.advance();
        const k = try function(p, .{ .start = start, .loc = loc, .kind = .arrow, .is_async = is_async });
        return c.emitU16(.make_closure, k);
    }
    if (c.func.is_generator and p.is("yield")) return yieldExpression(p);
    const top = c.nesting == c.top_nesting;
    if ((p.is("[") or p.is("{")) and patternAhead(p)) {
        if (top) c.top_assigned = true;
        return patternAssignment(p);
    }
    const t = try conditional(p);
    if (top) c.top_assigned = c.tok.kind == .punct and isAssignOp(p.text());
    return assignmentRest(p, t);
}

/// Whether `op` is `=`, a compound assignment, or a logical assignment.
fn isAssignOp(op: []const u8) bool {
    assert(op.len > 0);
    if (op[op.len - 1] != '=' or op.len == 1) return op.len == 1 and op[0] == '=';
    const comparison = [_][]const u8{ "==", "===", "!=", "!==", "<=", ">=" };
    for (comparison) |other| if (std.mem.eql(u8, op, other)) return false;
    assert(op.len >= 2);
    return true;
}

/// The rest of an assignment expression after its left side `t`: an assignment operator and
/// its right side, or nothing.
fn assignmentRest(p: Parser, t: Target) Error!void {
    const c = p.c;
    assert(c.nesting > 0);
    if (c.tok.kind != .punct) return materialize(p, t);
    const op = p.text();
    // Annex B evaluates the call and throws before the right side runs.
    if (t == .call_result) {
        const assign = for (compound) |entry| {
            if (same(op, entry[0])) break true;
        } else same(op, "=");
        if (assign) {
            try p.advance();
            try c.emit(.throw_call_target);
            try c.emit(.pop);
            return assignment(p);
        }
    }
    if (std.mem.eql(u8, op, "=")) {
        try p.advance();
        if (t == .value or t == .optional) return c.fail(c.tok.start, "invalid assignment left-hand side");
        if (t == .name and c.with_depth == 0 and !c.sloppy() and !c.scope.names.contains(t.name.name)) {
            const lhs = c.here();
            try c.emitU16(.skip2, 0);
            c.func.depth += 1;
            if (!t.name.grouped) try namedValue(p, t.name.name) else try assignment(p);
            c.func.depth -= 1;
            try store(p, t);
            c.refs.items[c.refs.items.len - 1].lhs = lhs;
            return;
        }
        const target = try resolveTarget(c, t);
        if (t == .name and !t.name.grouped) try namedValue(p, t.name.name) else try assignment(p);
        return store(p, target);
    }
    for (compound) |entry| {
        if (!std.mem.eql(u8, op, entry[0])) continue;
        try p.advance();
        if (t == .value or t == .optional) return c.fail(c.tok.start, "invalid assignment left-hand side");
        const target = try resolveTarget(c, t);
        try loadForUpdate(p, target);
        try assignment(p);
        try c.emit(entry[1]);
        return store(p, target);
    }
    if (std.mem.eql(u8, op, "??=") or std.mem.eql(u8, op, "||=") or std.mem.eql(u8, op, "&&=")) {
        try p.advance();
        if (t == .value or t == .call_result or t == .optional) return c.fail(c.tok.start, "invalid assignment left-hand side");
        return logicalAssign(p, try resolveTarget(c, t), op[0]);
    }
    return materialize(p, t);
}

/// Duplicates a reference's object and key and reads it, for `+=` and `++`.
fn loadForUpdate(p: Parser, t: Target) Error!void {
    const c = p.c;
    switch (t) {
        .value, .call_result, .optional => unreachable,
        .name => |n| {
            if (!n.resolved) return materialize(p, t);
            const lexical = try c.emitJump(.jump_nullish_keep);
            try c.emit(.dup);
            try c.emitU16(.push_const, try c.nameConst(n.name));
            try c.emit(.with_get);
            const done = try c.emitJump(.jump);
            c.patch(lexical);
            c.func.depth -= 1;
            try c.emitRef(n.name, .get);
            c.patch(done);
        },
        .field => |k| {
            try c.emit(.dup);
            try c.emitU16(.get_field, k);
        },
        .elem => {
            try c.emit(.dup_ref);
            try c.emit(.get_elem);
        },
        .private => |name| {
            try c.emit(.dup);
            try c.emitRef(name, .get);
            try c.emit(.get_private);
        },
        .super_field => {
            try c.emit(.dup2);
            try materialize(p, t);
        },
    }
}

/// Stores the value on top into the reference, leaving the value.
fn store(p: Parser, t: Target) Error!void {
    const c = p.c;
    switch (t) {
        .value, .call_result, .optional => unreachable,
        .name => |n| {
            // Strict code assigns neither `eval` nor `arguments` (ECMA-262 13.15.1).
            if (!c.sloppy() and strictReserved(n.name)) return c.fail(c.tok.start, "invalid lvalue in strict mode");
            if (n.resolved) {
                try c.emit(.swap);
                const lexical = try c.emitJump(.jump_nullish_keep);
                try c.emit(.swap);
                const key = try c.nameConst(n.name);
                try c.emitU16(.push_const, key);
                try c.emit(.with_set);
                const done = try c.emitJump(.jump);
                c.patch(lexical);
                c.func.depth += 1;
                try c.emit(.pop);
                try c.emit(.dup);
                try c.emitRef(n.name, .set);
                c.patch(done);
                return;
            }
            if (try objectRef(c, n.name, .set, false)) return;
            try c.emit(.dup);
            try c.mark(n.at);
            try c.emitRef(n.name, .set);
        },
        .field => |k| if (c.func.strict_region) {
            try c.emitU16(.push_const, k);
            try c.emit(.swap);
            try c.emit(.strict_set);
        } else try c.emitU16(.set_field, k),
        .elem => try c.emit(if (c.func.strict_region) .strict_set else .set_elem),
        .private => |name| {
            try c.emitRef(name, .get);
            try c.emit(.set_private);
        },
        .super_field => {
            try c.emitRef("this", .get);
            try c.emit(.set_super);
        },
    }
}

fn logicalAssign(p: Parser, t: Target, kind: u8) Error!void {
    const c = p.c;
    try loadForUpdate(p, t);
    const jump_op: Op = switch (kind) {
        '?' => .jump_not_nullish_keep,
        '|' => .jump_true_keep,
        else => .jump_false_keep,
    };
    const skip = try c.emitJump(jump_op);
    try c.emit(.pop);
    if (t == .name and !t.name.grouped) try namedValue(p, t.name.name) else try assignment(p);
    try store(p, t);
    const depth = c.func.depth;
    const done = try c.emitJump(.jump);
    c.patch(skip);
    // The kept value sits above the reference's object and key, which it replaces.
    const extra: u32 = switch (t) {
        .name => |n| @intFromBool(n.resolved),
        .field, .private => 1,
        .elem, .super_field => 2,
        else => 0,
    };
    // The skip path starts with the reference and the kept value on the stack, where the
    // store path ended with the value alone.
    c.func.depth = depth + extra;
    var i: u32 = 0;
    while (i < extra) : (i += 1) {
        try c.emit(.swap);
        try c.emit(.pop);
    }
    c.patch(done);
    assert(c.func.depth == depth);
}

/// Whether a unary operator starts here, whose operand may not stand before `**`.
fn isUnaryPrefix(p: Parser) bool {
    const k = p.c.tok.kind;
    if (k != .punct and k != .ident) return false;
    const words = [_][]const u8{ "-", "+", "!", "~", "typeof", "void", "delete", "await" };
    for (words) |word| if (p.is(word)) return true;
    return false;
}

fn conditional(p: Parser) Error!Target {
    const c = p.c;
    const t = try binary(p, .none);
    if (!p.is("?")) return t;
    try materialize(p, t);
    try p.advance();
    const otherwise = try c.emitJump(.jump_false);
    const outer = c.arm_start;
    if (typescript and c.typed) c.arm_start = c.tok.start;
    try assignment(p);
    if (typescript and c.typed) c.arm_start = outer;
    const done = try c.emitJump(.jump);
    c.func.depth -= 1;
    try p.expect(":");
    c.patch(otherwise);
    try assignment(p);
    c.patch(done);
    return .value;
}

fn findBinop(p: Parser) ?BinOp {
    if (p.c.for_separator == p.c.tok.start) return null;
    const k = p.c.tok.kind;
    if (k != .punct and k != .ident) return null;
    const s = p.text();
    for (binops) |b| if (same(b.text, s)) return b;
    return null;
}

/// `#name in obj`, a brand check (ECMA-262 13.10.1), whose right side binds as `in`'s does.
fn privateIn(p: Parser, min: Prec) Error!Target {
    const c = p.c;
    assert(c.tok.kind == .private_name);
    const name = p.text();
    try c.usePrivate(name, c.tok.start);
    try p.advance();
    if (!p.is("in") or @backingInt(min) >= @backingInt(Prec.relational)) return p.unexpected();
    try p.advance();
    try materialize(p, try binary(p, .relational));
    try c.emitRef(name, .get);
    try c.emit(.has_private);
    return .value;
}

fn binary(p: Parser, min: Prec) Error!Target {
    const c = p.c;
    const prefixed = isUnaryPrefix(p);
    var t = if (c.tok.kind == .private_name) try privateIn(p, min) else try unary(p);
    if (prefixed and p.is("**")) {
        return c.fail(c.tok.start, "unparenthesized unary expression can't appear on the left-hand side of '**'");
    }
    // ECMA-262 13.13: `??` takes no unparenthesized `&&` or `||` on either side.
    var coalesced = false;
    var logical = false;
    while (true) {
        if (typescript and c.typed and c.tok.kind == .ident and !c.tok.newline and
            @backingInt(min) < @backingInt(Prec.relational) and (p.is("as") or p.is("satisfies")))
        {
            try Ts.assertion(p);
            continue;
        }
        const b = findBinop(p) orelse break;
        const right_assoc = b.prec == .exponent;
        if (@backingInt(b.prec) < @backingInt(min) or
            (@backingInt(b.prec) == @backingInt(min) and !right_assoc)) break;
        if (b.prec == .exponent and @backingInt(min) == @backingInt(Prec.exponent) and false) break;
        if (b.prec == .coalesce) coalesced = true;
        if (b.prec == .@"or" or b.prec == .@"and") logical = true;
        if (coalesced and logical) return c.fail(c.tok.start, "cannot mix ?? with && or ||");
        try materialize(p, t);
        t = .value;
        try p.advance();
        if (b.op == .nop) {
            const jump_op: Op = switch (b.text[0]) {
                '?' => .jump_not_nullish_keep,
                '|' => .jump_true_keep,
                else => .jump_false_keep,
            };
            const skip = try c.emitJump(jump_op);
            try c.emit(.pop);
            // The right side of `??` stops before `&&` and `||`, which this loop then refuses.
            const rhs_min: Prec = if (b.prec == .coalesce) .@"and" else b.prec;
            try materialize(p, try binary(p, rhs_min));
            c.patch(skip);
        } else {
            const rhs_min: Prec = if (right_assoc) @fromBackingInt(@backingInt(b.prec) - 1) else b.prec;
            if (!right_assoc) try c.mark(c.tok.loc);
            try materialize(p, try binary(p, rhs_min));
            try c.emit(b.op);
        }
    }
    return t;
}

fn unary(p: Parser) Error!Target {
    const c = p.c;
    try c.enter();
    defer c.leave();
    if (typescript and c.typed) while (p.is("<")) {
        const start = c.tok.start;
        try p.advance();
        try Ts.read(p);
        try Ts.closeAngle(p);
        if (c.hint) |*hint| if (hint.at == start) {
            hint.at = c.tok.start;
        };
    };
    const t = c.tok;
    if (t.kind == .punct or t.kind == .ident) {
        const s = p.text();
        const simple = [_]struct { []const u8, Op }{
            .{ "!", .not }, .{ "-", .neg }, .{ "+", .plus }, .{ "~", .bnot },
        };
        for (simple) |entry| {
            if (t.kind != .punct or !std.mem.eql(u8, s, entry[0])) continue;
            try p.advance();
            try materialize(p, try unary(p));
            try c.emit(entry[1]);
            return .value;
        }
        if (t.kind == .ident) {
            if (std.mem.eql(u8, s, "typeof")) return typeofExpr(p);
            if (std.mem.eql(u8, s, "void")) {
                try p.advance();
                try materialize(p, try unary(p));
                try c.emit(.pop);
                try c.emit(.push_undefined);
                return .value;
            }
            if (std.mem.eql(u8, s, "delete")) return deleteExpr(p);
            if (std.mem.eql(u8, s, "await") and c.func.is_async) {
                if (c.func.in_params) return c.fail(t.start, "await is not allowed in parameters");
                try p.advance();
                try materialize(p, try unary(p));
                try c.emitAwait();
                return .value;
            }
        }
        if (t.kind == .punct and (std.mem.eql(u8, s, "++") or std.mem.eql(u8, s, "--"))) {
            try p.advance();
            const target = try resolveTarget(c, try unary(p));
            if (target == .call_result) {
                try c.emit(.throw_call_target);
                return .value;
            }
            if (target == .value or target == .optional)
                return c.fail(c.tok.start, "invalid increment/decrement operand");
            try loadForUpdate(p, target);
            try c.emit(if (s[0] == '+') .inc else .dec);
            try store(p, target);
            return .value;
        }
    }
    return postfix(p);
}

fn typeofExpr(p: Parser) Error!Target {
    const c = p.c;
    try p.advance();
    // An unresolvable reference reads as "undefined", also inside parentheses (13.5.3.1).
    const t = try unary(p);
    if (t == .name) {
        try c.mark(t.name.at);
        if (!try objectRef(c, t.name.name, .typeof, false)) try c.emitRef(t.name.name, .typeof);
    } else try materialize(p, t);
    try c.emit(.typeof);
    return .value;
}

fn deleteExpr(p: Parser) Error!Target {
    const c = p.c;
    try p.advance();
    const t = try unary(p);
    switch (t) {
        .field => |k| try c.emitU16(.delete_field, k),
        .elem => try c.emit(.delete_elem),
        .optional => |ref| {
            if (ref.field) |k| try c.emitU16(.delete_field, k) else try c.emit(.delete_elem);
            for (ref.exits) |j| c.patch(j);
            // Strict delete either throws or succeeds, including a skipped chain.
            try c.emit(.pop);
            try c.emit(.push_true);
        },
        .name => |name| {
            if (!c.sloppy()) return c.fail(c.tok.start, "cannot delete a direct reference in strict mode");
            if (!try objectRef(c, name.name, .delete, false)) try c.emitRef(name.name, .delete);
        },
        .private => return c.fail(c.tok.start, "cannot delete a private class field"),
        .super_field => try c.emit(.delete_super),
        .value, .call_result => {
            try c.emit(.pop);
            try c.emit(.push_true);
        },
    }
    return .value;
}

fn postfix(p: Parser) Error!Target {
    const c = p.c;
    var t = try callMember(p);
    if (c.tok.kind != .punct or c.tok.newline or !(p.is("++") or p.is("--"))) return t;
    if (t == .value or t == .optional)
        return c.fail(c.tok.start, "invalid increment/decrement operand");
    const inc = p.is("++");
    try p.advance();
    if (t == .call_result) {
        try c.emit(.throw_call_target);
        return .value;
    }
    t = try resolveTarget(c, t);
    try loadForUpdate(p, t);
    try c.emit(.to_numeric);
    switch (t) {
        .name => {
            try c.emit(.dup);
            if (t.name.resolved) try c.emit(.rot3);
            try c.emit(if (inc) .inc else .dec);
            try store(p, t);
            try c.emit(.pop);
        },
        .field, .private => {
            try c.emit(.dup);
            try c.emit(.rot3);
            try c.emit(if (inc) .inc else .dec);
            try store(p, t);
            try c.emit(.pop);
        },
        .elem, .super_field => {
            try c.emit(.dup);
            try c.emit(.rot4);
            try c.emit(if (inc) .inc else .dec);
            try store(p, t);
            try c.emit(.pop);
        },
        .value, .call_result, .optional => unreachable,
    }
    return .value;
}

fn callMember(p: Parser) Error!Target {
    const c = p.c;
    var t: Target = if (p.is("new")) try newExpression(p) else try primary(p);
    var chain: std.ArrayList(u32) = .empty;
    while (true) {
        if (typescript and c.typed) {
            if (!c.tok.newline and p.is("!")) {
                const before = c.prev_end;
                try p.advance();
                if (c.hinted) |*hint| {
                    if (onlyParens(c.lex.src[hint.end..before])) hint.end = c.prev_end;
                }
                continue;
            }
            if (p.is("<")) try Ts.callTypes(p);
        }
        if (try p.eat(".")) {
            try materialize(p, t);
            if (c.tok.kind == .private_name) {
                try c.usePrivate(p.text(), c.tok.start);
                t = .{ .private = p.text() };
                try p.advance();
            } else t = .{ .field = try memberName(p) };
        } else if (try p.eat("?.")) {
            if (typescript and c.typed and p.is("<")) try Ts.callTypes(p);
            if (p.is("(") and t != .value and t != .name and t != .call_result) {
                try optionalMethodCall(p, t, &chain);
                t = .value;
                continue;
            }
            try materialize(p, t);
            try chain.append(c.alloc(), try c.emitJump(.jump_nullish_undefined));
            if (p.is("(")) {
                try callArgs(p, false);
                t = .value;
            } else if (try p.eat("[")) {
                try expression(p);
                try p.expect("]");
                t = .elem;
            } else if (c.tok.kind == .private_name) {
                try c.usePrivate(p.text(), c.tok.start);
                t = .{ .private = p.text() };
                try p.advance();
            } else t = .{ .field = try memberName(p) };
        } else if (try p.eat("[")) {
            try materialize(p, t);
            try expression(p);
            try p.expect("]");
            t = .elem;
        } else if (p.is("(")) {
            try call(p, t);
            t = if (c.sloppy()) .call_result else .value;
        } else if (c.tok.kind == .template_full or c.tok.kind == .template_head) {
            // ECMA-262 13.3.1.1: an optional chain is never a template's tag.
            if (chain.items.len > 0) return c.fail(c.tok.start, "invalid optional chain tag");
            try taggedTemplate(p, t);
            t = .value;
        } else break;
    }
    if (chain.items.len > 0) {
        if (t == .field or t == .elem) return .{ .optional = .{
            .field = if (t == .field) t.field else null,
            .exits = chain.items,
        } };
        try materialize(p, t);
        for (chain.items) |j| c.patch(j);
        return .value;
    }
    return t;
}

/// `o.m?.()` and `o[k]?.()`: calls the method with `o` as `this`, or skips the rest of the
/// chain with `undefined` when the method is null or undefined.
fn optionalMethodCall(p: Parser, t: Target, chain: *std.ArrayList(u32)) Error!void {
    const c = p.c;
    _ = try callee(p, t);
    const depth = c.func.depth;
    const call_jump = try c.emitJump(.jump_not_nullish_keep);
    try c.emit(.pop);
    try c.emit(.pop);
    try c.emit(.push_undefined);
    try chain.append(c.alloc(), try c.emitJump(.jump));
    c.func.depth = depth;
    c.patch(call_jump);
    try callArgs(p, true);
    assert(c.func.depth + 1 == depth);
}

fn memberName(p: Parser) Error!u16 {
    const k = p.c.tok.kind;
    if (k != .ident and k != .escaped_ident) return p.c.fail(p.c.tok.start, "expecting field name");
    const key = try p.c.nameConst(p.text());
    try p.advance();
    return key;
}

fn call(p: Parser, t: Target) Error!void {
    const method = try callee(p, t);
    const c = p.c;
    if (t == .name and same(t.name.name, "eval") and (!c.sloppy() or c.scope.parent != null or c.eval_scope != 0)) {
        const site = try c.newFunc(c.func);
        var owner = c.func;
        while (owner.is_arrow and owner.parent != null) {
            owner.lexical_super = true;
            owner = owner.parent.?;
        }
        if (!owner.is_initializer) try c.useArguments();
        if (owner.new_target_at != no_args) try useNewTarget(c, owner);
        site.is_initializer = owner.is_initializer;
        site.is_method = !owner.is_initializer and (owner.is_method or owner.is_class);
        if (owner.is_derived or owner.lexical_call) {
            site.lexical_call = true;
            var current = c.func;
            while (current != owner) : (current = current.parent.?) current.lexical_call = true;
        }
        site.non_strict = c.sloppy();
        site.in_params = c.func.in_params;
        site.max_depth = 1;
        try site.code.appendSlice(c.alloc(), &.{ @backingInt(Op.push_undefined), @backingInt(Op.ret) });
        try c.scope.eval_sites.append(c.alloc(), site);
        try c.emitU16(.strict_eval, try c.addConst(.{ .func = site.index }));
    }
    try callArgs(p, method);
}

/// Pushes the function a call on `t` calls, under its receiver for a method call. Returns
/// whether the call is a method call.
fn callee(p: Parser, t: Target) Error!bool {
    const c = p.c;
    const depth = c.func.depth;
    switch (t) {
        .optional => |ref| {
            if (ref.field) |k| try c.emitU16(.get_method, k) else try c.emit(.get_method_elem);
            const done = try c.emitJump(.jump);
            // A skipped chain left only undefined. Supply the missing receiver slot.
            c.func.depth -= 1;
            for (ref.exits) |j| c.patch(j);
            try c.emit(.push_undefined);
            c.patch(done);
        },
        .field => |k| try c.emitU16(.get_method, k),
        .elem => try c.emit(.get_method_elem),
        .name => {
            if (try objectRef(c, t.name.name, .get, true)) return true;
            try materialize(p, t);
            return false;
        },
        .value, .call_result => return false,
        .private => |name| {
            try c.emit(.dup);
            try c.emitRef(name, .get);
            try c.emit(.get_private);
        },
        .super_field => {
            try c.emitRef("this", .get);
            try c.emit(.rot3);
            try materialize(p, t);
        },
    }
    assert(c.func.depth >= depth);
    return true;
}

/// All closures of one function share its template sites. Only the first visit builds
/// the frozen arrays, but every visit evaluates the substitutions.
fn taggedTemplate(p: Parser, t: Target) Error!void {
    const c = p.c;
    const method = try callee(p, t);
    try c.mark(c.tok.loc);
    const saved = p.save();
    var chunks: std.ArrayList([]const u8) = .empty;
    while (true) {
        const raw = p.text();
        const is_tail = c.tok.kind == .template_full;
        try chunks.append(c.alloc(), raw[1 .. raw.len - @as(u32, if (is_tail) 1 else 2)]);
        if (is_tail) break;
        try p.advance();
        try p.skipBalanced();
        if (!p.is("}")) return p.unexpected();
        c.tok = c.lex.template();
        if (c.tok.kind == .invalid) return c.fail(c.tok.start, c.tok.message);
    }
    p.restore(saved);
    const n = chunks.items.len;
    if (n > 255) return c.fail(c.tok.start, "too many arguments");
    const site = try c.addConst(.template_site);
    const key = try c.nameConst("value");
    try c.emitU16(.push_const, site);
    try c.emitU16(.get_field, key);
    const hit = try c.emitJump(.jump_not_nullish_keep);
    try c.emit(.pop);
    try c.emitU16(.push_const, site);
    for (chunks.items) |body| {
        const cooked = decodeEscapes(c, body, c.tok.start, false) catch |err| {
            if (err != error.Syntax) return err;
            p.forget(saved);
            try c.emit(.push_undefined);
            continue;
        };
        try c.emitU16(.push_const, try c.addConst(.{ .string = cooked }));
    }
    try c.emitU16(.make_array, @intCast(n));
    for (chunks.items) |body| {
        try c.emitU16(.push_const, try c.addConst(.{ .string = try rawString(c, body) }));
    }
    try c.emitU16(.make_array, @intCast(n));
    try c.emit(.make_template);
    try c.emitU16(.set_field, key);
    c.patch(hit);
    var i: usize = 0;
    while (i + 1 < n) : (i += 1) {
        try p.advance();
        try expression(p);
        if (!p.is("}")) return p.unexpected();
        c.tok = c.lex.template();
        assert(c.tok.kind != .invalid);
    }
    assert(c.tok.kind == .template_full);
    try p.advance();
    try c.emitU8(if (method) .call_method else .call, @intCast(n));
}

/// A template chunk's raw text, with each CRLF or CR as LF (ECMA-262 TRV).
fn rawString(c: *Compiler, body: []const u8) Error![]const u16 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(c.alloc(), body.len);
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] != '\r') {
            out.appendAssumeCapacity(body[i]);
            continue;
        }
        out.appendAssumeCapacity('\n');
        if (i + 1 < body.len and body[i + 1] == '\n') i += 1;
    }
    assert(out.items.len <= body.len);
    return c.utf16(out.items);
}

/// Parses arguments and emits the call. A method call has the receiver under the function.
fn callArgs(p: Parser, method: bool) Error!void {
    const c = p.c;
    const n = try arguments(p, true);
    if (n) |count| {
        try c.emitU8(if (method) .call_method else .call, count);
        return;
    }
    if (!method) {
        try c.emit(.push_undefined);
        try c.emit(.rot3);
    }
    try c.emit(.call_spread);
}

/// Parses `(args)`. Returns the count, or null when a spread made them one array on the stack.
fn arguments(p: Parser, mark: bool) Error!?u8 {
    const c = p.c;
    try p.expect("(");
    if (mark) try c.mark(c.tok.loc);
    var n: u32 = 0;
    var spread = false;
    while (!p.is(")")) {
        if (try p.eat("...")) {
            if (!spread) try c.emitU16(.make_array, @intCast(n));
            spread = true;
            try assignment(p);
            try c.emit(.array_spread);
        } else {
            try assignment(p);
            if (spread) try c.emit(.array_append) else n += 1;
        }
        if (n > 255) return c.fail(c.tok.start, "too many arguments");
        if (!p.is(")")) try p.expect(",");
    }
    try p.expect(")");
    if (spread) return null;
    return @intCast(n);
}

/// The name of the binding that holds a function's `new.target`, which no identifier can spell.
const new_target = "new.target";

/// Keeps room in a function's prologue for `new.target`, which the first use fills: a binding
/// the frame fills at entry, as `this` is filled. An arrow function has none, so it captures
/// its parent's. Two `skip2`s, which the peephole pass drops when nothing fills them.
fn declareNewTarget(c: *Compiler, body: *Scope) Error!void {
    assert(body.is_body);
    assert(!c.func.is_arrow);
    c.func.new_target_at = c.here();
    try c.emitU16(.skip2, 0);
    try c.emitU16(.skip2, 0);
}

/// Declares `new.target` in function `f` on its first use, in the room its prologue keeps.
fn useNewTarget(c: *Compiler, f: *Func) Error!void {
    assert(!f.is_arrow);
    if (f.new_target_decl != null) return;
    if (f.new_target_at == no_args) return c.fail(c.tok.start, "unsupported syntax");
    const d = try c.declare(f.body.?, new_target, .this, c.tok.start);
    f.new_target_decl = d;
    const code = f.code.items;
    assert(code[f.new_target_at] == @backingInt(Op.skip2));
    code[f.new_target_at] = @backingInt(Op.ref_this);
    std.mem.writeInt(u16, code[f.new_target_at + 1 ..][0..2], d, .little);
    code[f.new_target_at + 3] = @backingInt(Op.ref_param);
    std.mem.writeInt(u16, code[f.new_target_at + 4 ..][0..2], d, .little);
}

fn newExpression(p: Parser) Error!Target {
    const c = p.c;
    try p.advance();
    if (try p.eat(".")) {
        if (!p.is("target")) return c.fail(c.tok.start, "expecting target");
        var f: ?*Func = c.func;
        while (f != null and f.?.is_arrow) f = f.?.parent;
        if (f == null or f.?.parent == null) {
            for (c.funcs.items[0].caps.items) |cap| {
                if (same(cap.name, new_target)) break;
            } else return c.fail(c.tok.start, "new.target only allowed within functions");
        } else try useNewTarget(c, f.?);
        try p.advance();
        try c.emitRef(new_target, .get);
        return .value;
    }
    try c.mark(c.tok.loc);
    // `import(...)` is no MemberExpression, so `new` takes none (ECMA-262 13.3).
    if (modules and p.is("import")) {
        const saved = p.save();
        defer p.restore(saved);
        try p.advance();
        if (!p.is(".") or !nextIs(p, "meta")) return c.fail(c.tok.start, "invalid use of 'import'");
    }
    var t: Target = if (p.is("new")) try newExpression(p) else try primary(p);
    while (true) {
        if (try p.eat(".")) {
            try materialize(p, t);
            t = .{ .field = try memberName(p) };
        } else if (try p.eat("[")) {
            try materialize(p, t);
            try expression(p);
            try p.expect("]");
            t = .elem;
        } else if (c.tok.kind == .template_full or c.tok.kind == .template_head) {
            try taggedTemplate(p, t);
            t = .value;
        } else break;
    }
    try materialize(p, t);
    if (typescript and c.typed and p.is("<")) try Ts.callTypes(p);
    if (p.is("?.")) return c.fail(c.tok.start, "invalid optional chain in constructor");
    if (!p.is("(")) {
        try c.emitU8(.new, 0);
        return .value;
    }
    if (try arguments(p, false)) |n| try c.emitU8(.new, n) else try c.emit(.new_spread);
    return .value;
}

/// Whether an arrow function starts here: null when not, else whether it is async.
fn arrowAhead(p: Parser) Error!?bool {
    const c = p.c;
    const t = c.tok;
    if (t.kind != .ident and !p.is("(") and !(typescript and c.typed and p.is("<"))) return null;
    const saved = p.save();
    defer p.restore(saved);
    var is_async = false;
    if (t.kind == .ident and std.mem.eql(u8, p.text(), "async")) {
        try p.advance();
        if (c.tok.newline) return null;
        if (p.is("=>")) return false;
        is_async = true;
        if (c.tok.kind != .ident and !p.is("(") and
            !(typescript and c.typed and p.is("<"))) return null;
    }
    if (typescript and c.typed and p.is("<")) {
        Ts.parameters(p) catch |err| {
            if (err != error.Syntax) return err;
            p.forget(saved);
            return null;
        };
        if (!p.is("(")) return null;
    }
    if (c.tok.kind == .ident) {
        if (c.reservedName(p.text())) return null;
        try p.advance();
        return if (p.is("=>") and !c.tok.newline) is_async else null;
    }
    try p.advance();
    while (!p.is(")")) {
        p.skipBalanced() catch {
            p.forget(saved);
            return null;
        };
        if (!p.is(",") and !p.is(")")) return null;
        if (p.is(",")) try p.advance();
    }
    try p.advance();
    if (typescript and c.typed and p.is(":")) {
        Ts.annotation(p) catch |err| {
            if (err != error.Syntax) return err;
            p.forget(saved);
            return null;
        };
        // In `q ? (a) : b => b`, the colon belongs to the conditional. A typed
        // arrow in the first arm must leave another colon after its body.
        if (p.is("=>") and !c.tok.newline and c.arm_start == t.start) {
            try p.advance();
            p.skipUntil(.colon) catch |err| {
                if (err != error.Syntax) return err;
                p.forget(saved);
                return null;
            };
            return if (p.is(":")) is_async else null;
        }
    }
    return if (p.is("=>") and !c.tok.newline) is_async else null;
}

fn primary(p: Parser) Error!Target {
    const c = p.c;
    const t = c.tok;
    switch (t.kind) {
        .number => {
            try pushNumber(p, try numberValue(c, p.text()));
            try p.advance();
        },
        .string => {
            const units = try decodeString(c, p.text());
            // Leave space for names when a large literal fills the constant pool.
            if (units.len == 1 and c.func.consts.items.len >= 1 << 15) {
                try c.emitU16(.push_unit, units[0]);
            } else try c.emitU16(.push_const, try c.addConst(.{ .string = units }));
            try p.advance();
        },
        .template_full, .template_head => try template(p),
        .punct => {
            const paren_at = c.tok.start;
            if (try p.eat("(")) {
                // A parenthesized anonymous function still takes the name an assignment gives.
                if (c.hint) |h| {
                    if (h.at == paren_at) c.hint.?.at = c.tok.start;
                }
                return parenthesized(p);
            } else if (p.is("[")) {
                try arrayLiteral(p);
            } else if (p.is("{")) {
                try objectLiteral(p);
            } else if (p.is("/") or p.is("/=")) {
                try regexpLiteral(p);
            } else if (p.is("@")) {
                try decorators(p);
                if (!p.is("class")) {
                    return c.fail(c.tok.start, "decorators must be followed by a class");
                }
                // A decorated anonymous class still takes the name an assignment gives.
                if (c.hint) |h| {
                    if (h.at == t.start) c.hint.?.at = c.tok.start;
                }
                try classExpression(p, "", true);
            } else return p.unexpectedInExpression();
        },
        .ident, .escaped_ident => return identPrimary(p),
        .bigint => {
            try c.emitU16(.push_const, try c.addConst(.{ .bigint = try bigintValue(c, p.text()) }));
            try p.advance();
        },
        else => return p.unexpectedInExpression(),
    }
    return .value;
}

/// `( expression )` after its `(`. Parentheses around a lone reference keep it a reference,
/// so `(a.b) = 1` assigns, `(o.m)()` calls with `o` as `this`, and `delete (this.#m)` fails
/// (ECMA-262 13.2.9.1, ParenthesizedExpression evaluation).
fn parenthesized(p: Parser) Error!Target {
    const c = p.c;
    const plain = (try arrowAhead(p)) == null and !(c.func.is_generator and p.is("yield")) and
        !((p.is("[") or p.is("{")) and patternAhead(p));
    if (!plain) {
        try expression(p);
        try p.expect(")");
        return .value;
    }
    try c.enter();
    var t = try conditional(p);
    if (p.is(")")) {
        c.leave();
        try p.advance();
        if (t == .name) t.name.grouped = true;
        return t;
    }
    try assignmentRest(p, t);
    c.leave();
    while (try p.eat(",")) {
        try c.emit(.pop);
        try assignment(p);
    }
    try p.expect(")");
    return .value;
}

fn identPrimary(p: Parser) Error!Target {
    const c = p.c;
    const t = c.tok;
    const s = p.text();
    if (t.kind == .escaped_ident and c.reservedName(s)) return p.escapedReserved();
    if (t.kind == .escaped_ident and awaitReserved(c) and same(s, "await")) {
        return c.fail(t.start, "invalid use of 'await'");
    }
    const constants = [_]struct { []const u8, Op }{
        .{ "true", .push_true }, .{ "false", .push_false }, .{ "null", .push_null },
    };
    for (constants) |entry| {
        if (t.kind != .ident or !std.mem.eql(u8, s, entry[0])) continue;
        try p.advance();
        try c.emit(entry[1]);
        return .value;
    }
    // `this` is a value, never an assignment target (ECMA-262 13.15.1, AssignmentTargetType).
    if (t.kind == .ident and std.mem.eql(u8, s, "this")) {
        try p.advance();
        try c.mark(t.start);
        try c.emitRef("this", .get);
        return .value;
    }
    if (t.kind == .ident and std.mem.eql(u8, s, "function")) {
        try functionExpression(p, .{ .start = t.start, .loc = t.loc, .kind = .expression });
        return .value;
    }
    if (t.kind == .ident and std.mem.eql(u8, s, "async") and isAsyncFunction(p)) {
        try p.advance();
        try functionExpression(p, .{ .start = t.start, .loc = t.loc, .kind = .expression, .is_async = true });
        return .value;
    }
    // In a script outside async code, `await` is an identifier (ECMA-262 13.1).
    if (t.kind == .ident and std.mem.eql(u8, s, "await") and awaitReserved(c)) {
        return c.fail(t.start, "unexpected 'await' keyword");
    }
    if (t.kind == .ident and std.mem.eql(u8, s, "class")) {
        try classExpression(p, "", false);
        return .value;
    }
    if (t.kind == .ident and std.mem.eql(u8, s, "super")) return superExpression(p);
    if (t.kind == .ident and c.reservedName(s)) {
        if (std.mem.eql(u8, s, "import")) {
            if (modules and nextIs(p, ".")) return importMeta(p);
            if ((modules or c.image_import) and nextIs(p, "(")) return importCall(p, .import_call);
            return c.fail(t.start, "unsupported syntax");
        }
        return p.unexpectedInExpression();
    }
    try p.advance();
    return .{ .name = .{ .name = s, .at = t.start } };
}

/// `super(args)` in a derived class's constructor, or `super.name` in a method.
fn superExpression(p: Parser) Error!Target {
    const c = p.c;
    const at = c.tok.start;
    try p.advance();
    var f = c.func;
    var depth: u32 = 0;
    while (f.is_arrow and f.parent != null and depth < 1_000) : (depth += 1) {
        f.lexical_super = true;
        if (p.is("(")) f.lexical_call = true;
        f = f.parent.?;
    }
    if (p.is("(")) {
        if (!f.is_derived and !f.lexical_call) return c.fail(at, "super() is only valid in a derived class constructor");
        try c.emit(.super_constructor);
        if (try arguments(p, true)) |n| try c.emitU8(.super_call, n) else try c.emit(.super_call_spread);
        try c.emit(.super_done);
        try c.emit(.swap);
        try c.emit(.pop);
        if (f.lexical_call) return .value;
        if (c.func == f) {
            try c.emit(.dup);
            try c.emitInit(f.this_decl.?);
        } else {
            const receiver = &f.decls.items[f.this_decl.?];
            receiver.used = true;
            receiver.captured = true;
        }
        return .value;
    }
    // ECMA-262 15.2.1 and 15.5.1: `super.x` needs a method, a constructor, a field
    // initializer, or a static block, through any arrows.
    if (!f.is_method and !f.is_class and !f.is_initializer) {
        return c.fail(at, "'super' is only valid in a method");
    }
    // GetThisBinding precedes the key expression. GetSuperBase follows it, before coercion.
    try c.emitRef("this", .get);
    try c.emit(.pop);
    if (try p.eat("[")) {
        try expression(p);
        try p.expect("]");
    } else {
        if (!try p.eat(".")) return c.fail(at, "invalid use of 'super'");
        try c.emitU16(.push_const, try memberName(p));
    }
    try c.emit(.super_base);
    return .super_field;
}

fn pushNumber(p: Parser, x: f64) Error!void {
    const c = p.c;
    if (x == @trunc(x) and x >= -128 and x <= 127 and !(x == 0 and std.math.signbit(x))) {
        const i: i8 = @intFromFloat(x);
        return c.emitU8(.push_i8, @bitCast(i));
    }
    try c.emitU16(.push_const, try c.addConst(.{ .number = x }));
}

fn template(p: Parser) Error!void {
    const c = p.c;
    var first = true;
    while (true) {
        const t = c.tok;
        const raw = p.text();
        const is_tail = t.kind == .template_full;
        const body = raw[1 .. raw.len - @as(u32, if (is_tail) 1 else 2)];
        const cooked = try decodeEscapes(c, body, t.start, false);
        if (first or cooked.len > 0) {
            try c.emitU16(.push_const, try c.addConst(.{ .string = cooked }));
            if (!first) try c.emit(.add);
        }
        first = false;
        if (is_tail) {
            try p.advance();
            return;
        }
        try p.advance();
        try expression(p);
        if (!p.is("}")) return p.unexpected();
        try c.emit(.to_string);
        try c.emit(.add);
        c.tok = c.lex.template();
        if (c.tok.kind == .invalid) return c.fail(c.tok.start, c.tok.message);
    }
}

fn regexpLiteral(p: Parser) Error!void {
    const c = p.c;
    c.tok = c.lex.regexp(c.tok.start);
    if (c.tok.kind == .invalid) return c.fail(c.tok.start, c.tok.message);
    const raw = p.text();
    const close = std.mem.lastIndexOfScalar(u8, raw, '/').?;
    const source = try c.utf16(raw[1..close]);
    const flags = regexp.parseFlags(raw[close + 1 ..]) orelse
        return c.failBare("invalid regular expression flags");
    var message: []const u8 = "";
    const program = regexp.compile(c.alloc(), source, flags, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => return c.failBare(message),
    };
    // The program, its source, and its flags take three adjacent constants.
    const consts = &c.func.consts;
    if (consts.items.len + 3 >= std.math.maxInt(u16)) return c.fail(c.tok.start, "too many constants");
    const k: u16 = @intCast(consts.items.len);
    try consts.append(c.alloc(), .{ .regexp = .{ .source = source, .program = program } });
    try consts.append(c.alloc(), .{ .string = source });
    try consts.append(c.alloc(), .{ .string = try c.utf16(raw[close + 1 ..]) });
    try c.emitU16(.make_regexp, k);
    try p.advance();
}

fn arrayLiteral(p: Parser) Error!void {
    const c = p.c;
    try p.expect("[");
    var n: u32 = 0;
    var spread = false;
    while (!p.is("]")) {
        // Bound the live operand stack even for literals larger than a frame.
        if (!spread and n == 256) {
            try c.emitU16(.make_array, @intCast(n));
            spread = true;
        }
        if (p.is(",")) {
            try p.advance();
            try c.emit(.push_hole);
            if (spread) try c.emit(.array_append) else n += 1;
            continue;
        }
        if (try p.eat("...")) {
            if (!spread) try c.emitU16(.make_array, @intCast(n));
            spread = true;
            try assignment(p);
            try c.emit(.array_spread);
        } else {
            try assignment(p);
            if (spread) try c.emit(.array_append) else n += 1;
        }
        if (!p.is("]")) try p.expect(",");
    }
    try p.expect("]");
    if (!spread) try c.emitU16(.make_array, @intCast(n));
}

fn objectLiteral(p: Parser) Error!void {
    const c = p.c;
    try p.expect("{");
    const make = c.here();
    try c.emitU8(.make_object, 0);
    // ECMA-262 13.2.5.1: a literal sets `__proto__` once. A pattern never reaches here.
    var protos: u32 = 0;
    var members: u32 = 0;
    // addConst interns decoded strings within this function. Only a prefix of distinct
    // data keys can fill inline slots without looking up earlier definitions.
    var keys: [heap_mod.max_inline]u16 = undefined;
    var direct = true;
    while (!p.is("}")) {
        const at = c.tok.start;
        var data_key: ?u16 = null;
        if (try property(p, &data_key)) protos += 1;
        if (direct and members < keys.len) {
            if (data_key) |key| {
                direct = std.mem.indexOfScalar(u16, keys[0..members], key) == null;
                if (direct) {
                    keys[members] = key;
                    const pc = c.here() - bc.size(.define_field);
                    assert(c.func.code.items[pc] == @backingInt(Op.define_field));
                    c.func.code.items[pc] = @backingInt(Op.init_field);
                }
            } else direct = false;
        }
        if (protos > 1) return c.fail(at, "duplicate __proto__ property");
        members += 1;
        if (!p.is("}")) try p.expect(",");
    }
    try p.expect("}");
    // The object's inline room: one entry per member, which a spread or `__proto__` overcounts
    // by at most its own entry, and a getter and setter pair by one.
    assert(c.func.code.items[make] == @backingInt(Op.make_object));
    c.func.code.items[make + 1] = @intCast(@min(members, heap_mod.max_inline));
}

/// A method's name: `name` itself, or `get name` and `set name` for an accessor of `kind` 1
/// and 2 (ECMA-262 15.4.5).
fn accessorName(c: *Compiler, kind: u8, name: []const u8) Error![]const u8 {
    assert(kind <= 2);
    if (kind == 0 or name.len == 0) return name;
    const out = try c.alloc().print("{s} {s}", .{ if (kind == 1) "get" else "set", name });
    assert(out.len == name.len + 4);
    return out;
}

/// One property definition, which returns whether it was `__proto__: value`.
fn property(p: Parser, data_key: *?u16) Error!bool {
    const c = p.c;
    const t = c.tok;
    if (try p.eat("...")) {
        try assignment(p);
        try c.emit(.copy_props);
        return false;
    }
    var is_async = false;
    var kind: u8 = 0;
    if (t.kind == .ident and (p.is("get") or p.is("set") or p.is("async"))) {
        const saved = p.save();
        try p.advance();
        const word = p.c.lex.src[t.start..t.end];
        // ECMA-262 15.8: no line terminator follows `async` in a method.
        const is_key = !(p.is(",") or p.is(":") or p.is("(") or p.is("}") or p.is("=")) and
            !(word[0] == 'a' and c.tok.newline);
        if (is_key and std.mem.eql(u8, word, "async")) {
            is_async = true;
        } else if (is_key) {
            kind = if (word[0] == 'g') 1 else 2;
        } else p.restore(saved);
    }
    const is_generator = kind == 0 and try p.eat("*");
    if (try p.eat("[")) {
        try assignment(p);
        try p.expect("]");
        try c.emit(.to_property_key);
        if (typescript and c.typed and p.is("<")) try Ts.parameters(p);
        if ((is_generator or is_async) and !p.is("(")) return p.unexpected();
        if (p.is("(")) {
            const k = try function(p, .{
                .start = t.start,
                .loc = c.tok.loc,
                .kind = .method,
                .object_method = true,
                .is_async = is_async,
                .is_generator = is_generator,
                .accessor = kind,
            });
            try c.emitU16(.make_closure, k);
            try c.emitU8(.define_member_elem, kind | 4);
            return false;
        }
        if (kind != 0) return p.unexpected();
        try p.expect(":");
        try namedValue(p, "");
        try c.emit(.define_elem);
        return false;
    }
    const name_tok = c.tok;
    const key = try propertyKey(p);
    const name = c.lex.src[name_tok.start..name_tok.end];
    if (typescript and c.typed and p.is("<")) try Ts.parameters(p);
    if ((is_generator or is_async) and !p.is("(")) return p.unexpected();
    if (kind != 0 or p.is("(")) {
        const fn_name = try accessorName(c, kind, if (name_tok.kind == .ident) name else "");
        const k = try function(p, .{
            .start = t.start,
            .loc = name_tok.loc,
            .kind = .method,
            .object_method = true,
            .is_async = is_async,
            .is_generator = is_generator,
            .name = fn_name,
            .accessor = kind,
        });
        try c.emitU16(.make_closure, k);
        try c.emitU16U8(.define_member, key, kind | 4);
        return false;
    }
    if (name_tok.kind == .ident and (p.is(",") or p.is("}"))) {
        // ECMA-262 13.2.5.1: a shorthand names an IdentifierReference, never a reserved word.
        const keyword = c.reservedName(name) or (same(name, "await") and awaitReserved(c));
        if (keyword) return c.fail(name_tok.start, "invalid shorthand property");
        if (!try objectRef(c, name, .get, false)) try c.emitRef(name, .get);
        try c.emitU16(.define_field, key);
        data_key.* = key;
        return false;
    }
    const is_proto = std.mem.eql(u8, name, "__proto__") or std.mem.eql(u8, name, "'__proto__'") or
        std.mem.eql(u8, name, "\"__proto__\"");
    try p.expect(":");
    if (!is_proto and name_tok.kind != .ident) {
        // Use the decoded key, including numeric canonicalization and string escapes.
        try c.emitU16(.push_const, key);
        try namedValue(p, "");
        try c.emit(.define_elem);
        return false;
    }
    if (!is_proto) try namedValue(p, name) else try assignment(p);
    // `__proto__: v` sets the prototype (ECMA-262 PropertyDefinitionEvaluation).
    if (is_proto) {
        try c.emit(.set_proto);
        return true;
    }
    try c.emitU16(.define_field, key);
    data_key.* = key;
    return false;
}

const FnKind = enum { declaration, expression, arrow, method, constructor };

const FnOptions = struct {
    start: u32,
    /// The start token's location (`Token.loc`).
    loc: u32,
    kind: FnKind,
    object_method: bool = false,
    is_async: bool = false,
    is_generator: bool = false,
    is_derived: bool = false,
    forward_args: bool = false,
    name: []const u8 = "",
    /// 1 for a getter, which takes no parameter, and 2 for a setter, which takes one.
    accessor: u8 = 0,
};

fn functionDeclaration(p: Parser, is_async: bool, start: u32) Error!void {
    const c = p.c;
    const loc = c.tok.loc;
    try p.expect("function");
    const is_generator = try p.eat("*");
    const at = c.tok.start;
    const name = try p.functionName();
    if (typescript and c.typed and !is_generator and try Ts.signature(p)) return;
    const k = try function(p, .{ .start = start, .loc = loc, .kind = .declaration, .is_async = is_async, .is_generator = is_generator, .name = name });
    const ordinary = !is_async and !is_generator;
    const old = c.scope.names.get(name);
    const d = if (ordinary and c.sloppy() and old != null and c.func.decls.items[old.?].ordinary_function)
        old.?
    else
        try c.declare(c.scope, name, .function, at);
    c.func.decls.items[d].ordinary_function = ordinary;
    try c.scope.hoisted.append(c.alloc(), .{ .decl = d, .func = k });
    if (c.sloppy() and !is_async and !is_generator and !c.scope.is_body and !c.scope.holds_vars) {
        const body = bindingScope(p, .@"var");
        try c.emitU16(.ref_get, d);
        try body.block_functions.append(c.alloc(), .{ .block = c.scope, .name = name, .store = c.here() });
        try c.emit(.pop);
        try c.emit(.nop);
        try c.emit(.nop);
        if (body.parent == null and c.eval_environment != null) {
            for (0..5) |_| try c.emit(.nop);
        }
    }
}

/// Compiles a function expression and pushes its closure. A named one sees its own name in a
/// scope between the enclosing one and its body, bound to the closure (ECMA-262 15.2.5).
fn functionExpression(p: Parser, options: FnOptions) Error!void {
    const c = p.c;
    assert(options.kind == .expression);
    const saved = p.save();
    try p.expect("function");
    _ = try p.eat("*");
    const at = c.tok.start;
    const named = c.tok.kind == .ident and !p.is("(");
    const name = if (named) c.lex.src[at..c.tok.end] else "";
    p.restore(saved);
    if (!named) return c.emitU16(.make_closure, try function(p, options));
    const scope = try c.openScope(false);
    const d = try c.declare(scope, name, .@"const", at);
    c.func.decls.items[d].function_name = true;
    try c.emitU16(.make_closure, try function(p, options));
    try c.emit(.dup);
    try c.emitInit(d);
    try c.closeScope();
    assert(c.scope != scope);
}

/// Compiles a function and returns its constant index in the enclosing function.
fn function(p: Parser, options: FnOptions) Error!u16 {
    const c = p.c;
    var is_generator = options.is_generator;
    var named: []const u8 = if (options.kind == .declaration) options.name else "";
    if (options.kind == .expression) {
        try p.expect("function");
        is_generator = try p.eat("*");
        // A function expression's name takes the expression's own `[Await]`, not the
        // enclosing one (ECMA-262 15.2, 15.5, and 15.8, BindingIdentifier of each).
        const own_await = c.tok.kind == .ident and same(p.text(), "await") and
            !c.is_module and !options.is_async;
        if (own_await or (c.sloppy() and !is_generator and p.is("yield"))) {
            named = p.text();
            try p.advance();
        } else if (options.is_async and p.is("await")) {
            return c.fail(c.tok.start, "invalid use of 'await'");
        } else if (is_generator and p.is("yield")) {
            return c.fail(c.tok.start, "invalid use of 'yield'");
        } else if (c.tok.kind == .ident and !p.is("(")) named = try p.functionName();
    }
    const parent = c.func;
    const parent_scope = c.scope;
    const f = try c.newFunc(parent);
    f.is_arrow = options.kind == .arrow;
    f.is_method = options.kind == .method;
    f.is_class = options.kind == .constructor;
    f.non_strict = parent.non_strict and !f.is_class and (!f.is_method or options.object_method);
    f.is_derived = options.is_derived;
    f.pos = options.loc;
    f.is_async = options.is_async;
    f.await_head = f.is_arrow and awaitReserved(c);
    f.is_generator = is_generator;
    f.is_named = named.len > 0;
    const hinted = if (c.hint) |h| (if (h.at == options.start) h.name else "") else "";
    const own_name = if (options.name.len > 0) options.name else named;
    const took_hint = own_name.len == 0 and c.hint != null and c.hint.?.at == options.start;
    f.name = try c.utf16(if (own_name.len > 0) own_name else hinted);
    c.hint = null;
    c.func = f;
    const body = try c.alloc().create(Scope);
    body.* = .{ .func = f, .parent = parent_scope, .is_body = true };
    f.body = body;
    c.scope = body;
    f.text_start = options.start;
    const params_at = c.tok.start;
    if (typescript and c.typed and p.is("<")) try Ts.parameters(p);
    try functionHead(p, f, body);
    if (typescript and c.typed) try Ts.annotation(p);
    f.await_head = false;
    // ECMA-262 15.4.1: a getter has no parameters and a setter has exactly one, not a rest.
    if (options.accessor == 1 and f.nparams != 0) return c.fail(params_at, "invalid getter");
    if (options.accessor == 2 and (f.nparams != 1 or f.has_rest)) {
        return c.fail(params_at, "invalid setter");
    }
    if (options.forward_args) {
        // A default derived constructor forwards the argument list without consulting @@iterator.
        assert(f.is_derived);
        assert(f.has_rest);
        try c.emit(.super_constructor);
        try c.emitRef("args", .get);
        try c.emit(.super_call_spread);
        try c.emit(.super_done);
        try c.emit(.pop);
        try c.emit(.pop);
    }
    try functionBody(p, f);
    if (!f.non_strict and strictReserved(named)) return c.fail(options.start, "invalid function name in strict code");
    f.text_end = c.prev_end;
    if (took_hint) c.hinted = .{ .func = f, .end = f.text_end };
    const body_end = f.code.items.len;
    try c.closeScope();
    if (body.eval_object) c.with_depth -= 1;
    // A generator's `return` resumes at its code's final `ret` (`generator.finalRet`), so one
    // follows the body scope's entry block when the scope emitted one.
    if (f.is_generator and f.code.items.len != body_end) {
        try f.code.append(c.alloc(), @backingInt(Op.ret));
    }
    try c.finish(f);
    c.func = parent;
    c.scope = parent_scope;
    return c.addConst(.{ .func = f.index });
}

// Closures created before a sloppy direct eval must also observe its new bindings.
fn prepareEval(c: *Compiler, body: *Scope) Error!void {
    if (!c.sloppy() or std.mem.indexOf(u8, c.lex.src[c.tok.start..], "eval") == null) return;
    const name = try c.alloc().print("%eval:{d}", .{body.func.index});
    const id = try c.declare(body, name, .internal, 0);
    body.with_object = name;
    body.eval_object = true;
    c.with_depth += 1;
    try c.emit(.eval_environment);
    try c.emitInit(id);
}

/// Declares the parameters, emits the prologue and the defaults and patterns.
fn functionHead(p: Parser, f: *Func, body: *Scope) Error!void {
    const c = p.c;
    if (f.is_arrow and c.tok.kind == .ident) {
        const at = c.tok.start;
        _ = try c.declare(body, try p.bindingNameOf(true), .param, at);
        f.nparams = 1;
        f.length = 1;
        try c.emitU16(.ref_param, 0);
        body.entry = try c.emitJump(.jump);
        try prepareEval(c, body);
        return;
    }
    try p.expect("(");
    // A receiver annotation reserves no argument slot and does not affect length.
    if (typescript and c.typed and !f.is_arrow and !f.is_class and try p.eat("this")) {
        try p.expect(":");
        try Ts.read(p);
        if (!p.is(")")) try p.expect(",");
    }
    const list = p.save();
    var n: u16 = 0;
    var counting = true;
    var duplicate = false;
    while (!p.is(")")) : (n += 1) {
        const rest = try p.eat("...");
        if (rest) {
            f.has_rest = true;
            f.simple = false;
            counting = false;
        }
        if (counting) f.length = n;
        const at = c.tok.start;
        if (c.tok.kind == .ident) {
            const name = try p.bindingNameOf(true);
            // Keep each argument slot, but resolve reads to the last occurrence.
            if (c.sloppy() and body.names.remove(name)) duplicate = true;
            _ = try c.declare(body, name, .param, at);
        } else {
            _ = try c.declare(body, "", .param, at);
            f.simple = false;
            try skipPattern(p);
        }
        if (typescript and c.typed) try Ts.parameterType(p, rest);
        // A rest parameter comes last, with no initializer or trailing comma (ECMA-262 15.1).
        if (rest and !p.is(")")) return c.fail(c.tok.start, "rest parameter must be last");
        if (p.is("=")) {
            counting = false;
            f.simple = false;
            try p.skipBalanced();
        }
        if (counting) f.length = n + 1;
        if (!p.is(")")) try p.expect(",");
    }
    if (duplicate and (!f.simple or f.is_arrow or f.is_method)) return c.fail(c.tok.start, "duplicate parameter name");
    f.nparams = n;
    if (!f.is_arrow) {
        f.this_decl = try c.declare(body, "this", .this, c.tok.start);
        try c.emitU16(.ref_this, f.this_decl.?);
        // A derived constructor with captured this receives its box from construct.
        if (!f.is_derived) try c.emitU16(.ref_param, f.this_decl.?);
        try declareNewTarget(c, body);
    }
    var i: u16 = 0;
    while (i < n) : (i += 1) try c.emitU16(.ref_param, i);
    body.entry = try c.emitJump(.jump);
    if (!f.is_arrow) {
        // Room for `get_args` and its init, which a reference to `arguments` fills in and the
        // peephole pass removes otherwise.
        f.args_at = c.here();
        try c.emitU16(.skip2, 0);
        try c.emit(.nop);
    }
    p.restore(list);
    try prepareEval(c, body);
    try initializeParameters(p, f, body);
}

fn initializeParameters(p: Parser, f: *Func, body: *Scope) Error!void {
    const c = p.c;
    const n = f.nparams;
    const sources = try holeParameters(c, f, body, n);
    var i: u16 = 0;
    f.in_params = true;
    while (!p.is(")")) : (i += 1) {
        if (i == n) return p.unexpected();
        try parameter(p, f, i, sources[i]);
    }
    if (i != n) return p.unexpected();
    f.in_params = false;
    // A dynamic function's parameters end at the `)` its constructor wrote (`Dynamic`).
    if (c.dynamic) |d| if (f.parent != null and f.parent.?.parent == null and c.tok.start != d.params_close) {
        return c.fail(c.tok.start, "parameters end before the parameter list");
    };
    try p.expect(")");
}

/// In a list that is not simple, moves each argument into a hidden declaration and leaves its
/// parameter uninitialized, so a default that reads a later parameter throws a ReferenceError
/// (ECMA-262 10.2.11 step 26, IteratorBindingInitialization in order). Returns where each
/// parameter's argument is. A rest parameter reads the frame's arguments itself.
fn holeParameters(c: *Compiler, f: *Func, body: *Scope, n: u16) Error![]const u16 {
    const sources = try c.alloc().alloc(u16, n);
    for (sources, 0..) |*source, i| source.* = @intCast(i);
    if (f.simple) return sources;
    const holed: u16 = if (f.has_rest) n - 1 else n;
    for (0..holed) |i| {
        const at: u16 = @intCast(i);
        const temp = try c.declare(body, "", .internal, 0);
        try c.emitU16(.ref_get, at);
        try c.emitInit(temp);
        try c.emit(.push_hole);
        try c.emitInit(at);
        sources[i] = temp;
    }
    assert(sources.len == n);
    return sources;
}

fn parameter(p: Parser, f: *Func, i: u16, source: u16) Error!void {
    const c = p.c;
    if (try p.eat("...")) {
        try c.emitU16(.rest_args, i);
        try c.emitInit(i);
    }
    f.decls.items[i].used = true;
    if (c.tok.kind == .ident) {
        const name = try p.bindingName();
        if (typescript and c.typed) try Ts.parameterType(p, false);
        if (p.is("=")) {
            try c.emitU16(.ref_get, source);
            try defaultValue(p, name);
            try c.emitInit(i);
        } else if (source != i) {
            try c.emitU16(.ref_get, source);
            try c.emitInit(i);
        }
    } else {
        try c.emitU16(.ref_get, source);
        const pattern = p.save();
        try skipPattern(p);
        if (typescript and c.typed) try Ts.parameterType(p, false);
        if (p.is("=")) try defaultValue(p, "");
        const after = p.save();
        p.restore(pattern);
        try bindPattern(p, .let);
        p.restore(after);
    }
    if (!p.is(")")) try p.expect(",");
}

/// Read the directive prologue before validating a dynamic function's parameters.
pub fn useStrict(src: []const u8) bool {
    var lex = lexer.Lexer.init(src);
    var token = lex.next();
    while (token.kind == .string) {
        const strict = isUseStrict(src[token.start..token.end]);
        token = lex.next();
        const text = src[token.start..token.end];
        const semi = same(text, ";");
        if (!semi and !token.newline and token.kind != .eof and !same(text, "}")) return false;
        if (strict) return true;
        if (semi) token = lex.next();
    }
    return false;
}

/// Whether a string token is the directive `"use strict"`, written without escapes.
fn isUseStrict(text: []const u8) bool {
    if (text.len != 12) return false;
    return std.mem.eql(u8, text[1..11], "use strict") and text[0] == text[11];
}

fn functionBody(p: Parser, f: *Func) Error!void {
    const c = p.c;
    if (f.is_arrow) {
        try p.expect("=>");
        if (!p.is("{")) {
            try assignment(p);
            try c.emit(.ret);
            return;
        }
    }
    try p.expect("{");
    // ECMA-262 15.2.1: a body with a "use strict" directive needs simple parameters.
    if (f.non_strict and c.tok.kind == .string and useStrict(c.lex.src[c.tok.start..])) {
        f.non_strict = false;
        for (f.decls.items[0..f.nparams], 0..) |param, i| {
            if (strictReserved(param.name)) return c.fail(c.tok.start, "invalid argument name in strict code");
            if (param.name.len > 0 and f.body.?.names.get(param.name).? != i) {
                return c.fail(c.tok.start, "duplicate parameter name");
            }
        }
    }
    if (!f.simple and c.tok.kind == .string and useStrict(c.lex.src[c.tok.start..])) {
        return c.fail(c.tok.start, "\"use strict\" not allowed in function with default or destructuring parameter");
    }
    // A generator returns its generator once the parameters ran, before the body.
    if (f.is_generator) try c.emit(.gen_start);
    const vars = if (f.simple) null else try c.openScope(false);
    if (vars) |s| s.holds_vars = true;
    const loops = c.func.loops;
    c.func.loops = .empty;
    try statementList(p);
    c.func.loops = loops;
    try p.expect("}");
    try c.emit(.push_undefined);
    try c.emit(.ret);
    const ret_end = f.code.items.len;
    if (vars != null) try c.closeScope();
    // A generator's `return` resumes at its code's final `ret` (`generator.finalRet`), so one
    // follows the var scope's entry block when the scope emitted one.
    if (f.is_generator and f.code.items.len != ret_end) {
        try f.code.append(c.alloc(), @backingInt(Op.ret));
    }
    assert(c.scope == f.body.?);
    if (f.is_generator) assert(f.code.items[f.code.items.len - 1] == @backingInt(Op.ret));
}

/// A class statement declares its `let` binding after the body parses, so a redefinition
/// reports the token after the class.
fn classDeclaration(p: Parser, decorated: bool) Error!void {
    const c = p.c;
    const saved = p.save();
    try p.advance();
    const name = try p.bindingName();
    p.restore(saved);
    try classExpression(p, name, decorated);
    const d = try c.declare(c.scope, name, .let, c.tok.start);
    try c.emitInit(d);
}

/// `@a.b @c.#d(args) @(e)`: pushes the array of receiver and decorator pairs, in source order
/// (TC39 2023-11, Decorator). A member decorator's object is its receiver, as for a call.
fn decorators(p: Parser) Error!void {
    const c = p.c;
    var n: u32 = 0;
    while (p.is("@")) : (n += 2) {
        if (n >= std.math.maxInt(u16) - 1) return c.fail(c.tok.start, "too many decorators");
        try decorator(p);
    }
    assert(n > 0);
    try c.emitU16(.make_array, @intCast(n));
}

/// One `@` DecoratorMemberExpression, DecoratorCallExpression, or `( Expression )`: a name,
/// then `.x` and `.#x`, then at most one call. Pushes the receiver and the decorator.
fn decorator(p: Parser) Error!void {
    const c = p.c;
    const at = c.tok.start;
    try p.advance();
    var t: Target = .value;
    if (p.is("(")) {
        // A parenthesized member expression keeps its object as the receiver, as a
        // parenthesized callee does.
        t = try primary(p);
    } else if ((c.tok.kind == .ident and !c.reservedName(p.text())) or c.tok.kind == .escaped_ident) {
        t = try primary(p);
        while (try p.eat(".")) {
            try materialize(p, t);
            if (c.tok.kind == .private_name) {
                try c.usePrivate(p.text(), c.tok.start);
                t = .{ .private = p.text() };
                try p.advance();
            } else t = .{ .field = try memberName(p) };
        }
        if (p.is("(")) {
            try call(p, t);
            t = .value;
        }
    } else return c.fail(at, "invalid decorator");
    if (!try callee(p, t)) {
        try c.emit(.push_undefined);
        try c.emit(.swap);
    }
}

/// A class body's two hidden methods: the instance field initializer, which runs on each new
/// object, and the static initializer, which runs once on the constructor. Each opens on
/// first use, and its code grows while the class body emits the rest into the enclosing
/// function.
const Initializer = struct {
    func: ?*Func = null,
    scope: *Scope = undefined,
    /// The private methods to install on `this` before any field, in source order.
    methods: std.ArrayList(PrivateMethod) = .empty,
    /// The operand of the jump at the initializer's start to the block that installs them.
    install: u32 = 0,
    /// The hidden binding of the class's decoration state, whose extra initializers of this
    /// placement run after the private methods install.
    extras: []const u8 = "",
    /// The list in the state that holds them: `instanceExtras` or `staticExtras`.
    extras_list: []const u8 = "",

    /// Makes the current function and scope the initializer's, opening it first.
    fn enter(init: *Initializer, p: Parser, class_scope: *Scope, saved: *Swap) Error!void {
        const c = p.c;
        saved.* = .{ .func = c.func, .scope = c.scope };
        if (init.func == null) {
            const f = try c.newFunc(c.func);
            f.is_method = true;
            f.is_initializer = true;
            f.pos = std.math.maxInt(u32);
            const body = try c.alloc().create(Scope);
            body.* = .{ .func = f, .parent = class_scope, .is_body = true };
            f.body = body;
            c.func = f;
            c.scope = body;
            f.this_decl = try c.declare(body, "this", .this, c.tok.start);
            try c.emitU16(.ref_this, f.this_decl.?);
            try c.emitU16(.ref_param, f.this_decl.?);
            try declareNewTarget(c, body);
            body.entry = try c.emitJump(.jump);
            init.install = try c.emitJump(.jump);
            init.func = f;
            init.scope = body;
            return;
        }
        c.func = init.func.?;
        c.scope = init.scope;
    }

    /// Ends the initializer and returns its constant in the enclosing function.
    fn close(init: *Initializer, p: Parser) Error!u16 {
        const c = p.c;
        const saved: Swap = .{ .func = c.func, .scope = c.scope };
        const f = init.func.?;
        c.func = f;
        c.scope = init.scope;
        try init.emitInstall(c);
        try c.emit(.push_undefined);
        try c.emit(.ret);
        try c.closeScope();
        try c.finish(f);
        c.func = saved.func;
        c.scope = saved.scope;
        assert(c.func != f);
        return c.addConst(.{ .func = f.index });
    }

    /// Emits the block that installs the private methods, which the jump at the start reaches.
    fn emitInstall(init: *Initializer, c: *Compiler) Error!void {
        assert(c.func == init.func.?);
        if (init.methods.items.len == 0 and init.extras.len == 0) {
            return c.patchTo(init.install, init.install + 4);
        }
        const over = try c.emitJump(.jump);
        c.patch(init.install);
        for (init.methods.items) |m| {
            try c.emitRef("this", .get);
            try c.emitRef(m.method, .get);
            try c.emitRef(m.name, .get);
            try c.emitU8(.define_private_accessor, m.kind);
            try c.emit(.pop);
        }
        if (init.extras.len > 0) {
            try c.emitRef("this", .get);
            try emitExtras(c, init.extras, init.extras_list);
            try c.emit(.pop);
        }
        try c.emitLoop(init.install + 4);
        c.patch(over);
    }
};

/// A private method's hidden binding, its private name, and its kind (0 method, 1 getter,
/// 2 setter).
const PrivateMethod = struct { method: []const u8, name: []const u8, kind: u8 };

const Swap = struct { func: *Func, scope: *Scope };

/// The key of a decorated element: a constant, the hidden binding of a computed key, or a
/// private name.
const DecKey = union(enum) { constant: u16, hidden: []const u8, private: []const u8 };

/// A decorated class element, which the class decorates once its body is defined.
const DecElem = struct {
    /// `decApply`'s kind: 1 method, 2 getter, 3 setter, 4 auto-accessor, 5 field.
    kind: u8,
    is_static: bool,
    key: DecKey,
    /// The hidden binding of the decorator list.
    decs: []const u8,
    /// A private method's hidden binding, or a private auto-accessor's getter.
    value: []const u8 = "",
    /// A private auto-accessor's setter.
    value_set: []const u8 = "",
    /// A field's or auto-accessor's record, by name and declaration.
    rec: []const u8 = "",
    rec_decl: u16 = 0,

    fn flags(e: DecElem) u8 {
        const private: u8 = if (e.key == .private) 16 else 0;
        const static: u8 = if (e.is_static) 8 else 0;
        assert(e.kind >= 1);
        assert(e.kind <= 5);
        return e.kind | static | private;
    }
};

/// What one class element is.
const Member = struct {
    /// The hidden binding of the element's decorators.
    decs: ?[]const u8 = null,
    is_static: bool = false,
    is_async: bool = false,
    is_generator: bool = false,
    /// 0 for a method or field, 1 for a getter, 2 for a setter.
    kind: u8 = 0,
    /// Where the element's text starts after `static`, which a method's `toString` begins at.
    start: u32 = 0,
};

/// `class Name extends Base { ... }`, leaving the constructor on the stack. A declaration's
/// caller binds the name outside. Inside, the name is a constant binding of its own scope.
fn classExpression(p: Parser, outer_name: []const u8, decorated: bool) Error!void {
    const c = p.c;
    const outer = c.func;
    const non_strict = outer.non_strict;
    // Class keys and heritage expressions run in the enclosing frame, even in loose code.
    const region = outer.strict_region;
    outer.strict_region = region or non_strict;
    defer outer.strict_region = region;
    outer.non_strict = false;
    defer outer.non_strict = non_strict;
    const start = c.tok.start;
    const loc = c.tok.loc;
    try p.expect("class");
    var name = outer_name;
    var took_hint = false;
    var inner: ?u16 = null;
    const scope = try c.openScope(false);
    const class_decs = if (decorated) try hiddenConst(c, scope, "%cdecs") else null;
    if ((c.tok.kind == .ident or c.tok.kind == .escaped_ident) and !p.is("extends") and
        !(typescript and c.typed and p.is("implements")))
    {
        const at = c.tok.start;
        name = try p.bindingName();
        if (strictReserved(name)) return c.fail(at, "invalid variable name in strict mode");
        inner = try c.declare(scope, name, .@"const", at);
    } else if (name.len == 0) {
        if (c.hint) |h| {
            took_hint = h.at == start;
            if (took_hint) name = h.name;
        }
    }
    c.hint = null;
    if (typescript and c.typed and p.is("<")) try Ts.parameters(p);
    const derived = try p.eat("extends");
    if (derived) {
        try materialize(p, try callMember(p));
        try c.emit(.heritage);
    }
    if (typescript and c.typed) {
        if (derived and p.is("<")) _ = try Ts.typeArguments(p);
        try Ts.implements(p);
    }
    const make_at = c.here();
    try c.emitU16U8(.make_class, 0, @intFromBool(derived));
    if (derived) c.func.depth -= 2;
    var fields: Initializer = .{};
    var statics: Initializer = .{};
    var ctor: ?u16 = null;
    var decs: std.ArrayList(DecElem) = .empty;
    try p.expect("{");
    const privates = try c.alloc().create(Privates);
    privates.* = .{ .scope = scope };
    try c.privates.append(c.alloc(), privates);
    while (!try p.eat("}")) {
        if (try p.eat(";")) continue;
        try classElement(p, .{
            .scope = scope,
            .fields = &fields,
            .statics = &statics,
            .ctor = &ctor,
            .name = name,
            .loc = loc,
            .derived = derived,
            .decorated = &decs,
        });
    }
    const any = decorated or decs.items.len > 0;
    const state = if (any) try decorateElements(p, scope, decs.items, derived) else null;
    if (state) |st| {
        try elementExtras(p, scope, &fields, decs.items, st, false);
        try elementExtras(p, scope, &statics, decs.items, st, true);
    }
    try c.closePrivates();
    const k = ctor orelse try defaultConstructor(p, name, loc, derived);
    // A class's text, which its constructor's `toString` returns, is the whole class.
    const ctor_func = c.funcs.items[c.func.consts.items[k].func];
    ctor_func.text_start = start;
    ctor_func.text_end = c.prev_end;
    if (took_hint) c.hinted = .{ .func = ctor_func, .end = ctor_func.text_end };
    std.mem.writeInt(u16, c.func.code.items[make_at + 1 ..][0..2], k, .little);
    if (fields.func != null) try c.emitU16(.set_fields, try fields.close(p));
    try c.emit(.pop);
    if (state) |st| try decorateClass(c, name, class_decs, st);
    if (inner) |d| {
        try c.emit(.dup);
        try c.emitInit(d);
    }
    if (statics.func != null) try runStatics(p, &statics);
    if (state) |st| try emitExtras(c, st, "classExtras");
    try c.closeScope();
}

/// Calls the static initializer on the class on top of the stack, which stays.
fn runStatics(p: Parser, statics: *Initializer) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    try c.emit(.dup);
    try c.emitU16(.make_closure, try statics.close(p));
    try c.emitU8(.set_home, 0);
    try c.emitU8(.call_method, 0);
    try c.emit(.pop);
    assert(c.func.depth == depth);
}

/// Declares a hidden constant of scope `s` named `prefix` and a number, initialized from the
/// top of the stack, and returns its name.
fn hiddenConst(c: *Compiler, s: *Scope, prefix: []const u8) Error![]const u8 {
    assert(s.func == c.func);
    const name = try c.alloc().print("{s}{d}", .{ prefix, c.func.decls.items.len });
    const d = try c.declare(s, name, .@"const", c.tok.start);
    try c.emitInit(d);
    assert(d < c.func.decls.items.len);
    return name;
}

/// Calls the extra initializers of list `which` in decoration state `state` on the value on
/// top of the stack, which stays (the decorators proposal, RunClassElementInitializers).
fn emitExtras(c: *Compiler, state: []const u8, which: []const u8) Error!void {
    const depth = c.func.depth;
    try c.emit(.dup);
    try c.emitRef(state, .get);
    try c.emitU16(.push_const, try c.nameConst(which));
    try c.emitU16(.make_array, 3);
    try c.emitU8(.decorate, 3);
    try c.emit(.pop);
    assert(c.func.depth == depth);
}

/// Applies the class decorators to the class on top of the stack and replaces it with their
/// result, then defines `Symbol.metadata` on it (the decorators proposal,
/// ApplyDecoratorsToClassDefinition).
fn decorateClass(c: *Compiler, name: []const u8, decs: ?[]const u8, state: []const u8) Error!void {
    const depth = c.func.depth;
    try c.emit(.dup);
    if (name.len > 0) {
        try c.emitU16(.push_const, try c.nameConst(name));
    } else try c.emit(.push_undefined);
    try c.emit(.push_undefined);
    if (decs) |d| try c.emitRef(d, .get) else try c.emit(.push_undefined);
    try c.emitRef(state, .get);
    try c.emitU8(.push_i8, 0);
    try c.emitU16(.make_array, 6);
    try c.emitU8(.decorate, 1);
    try c.emit(.swap);
    try c.emit(.pop);
    assert(c.func.depth == depth);
}

/// Creates the class's decoration state and applies the decorated elements' decorators, with
/// the stack `[ctor, proto]` before and after: static non-fields, instance non-fields, static
/// fields, then instance fields (the decorators proposal, ClassDefinitionEvaluation). Returns
/// the state's hidden binding.
fn decorateElements(
    p: Parser,
    scope: *Scope,
    elems: []const DecElem,
    derived: bool,
) Error![]const u8 {
    const c = p.c;
    const depth = c.func.depth;
    try c.emit(.swap);
    try c.emit(.dup);
    try c.emit(if (derived) .push_true else .push_false);
    try c.emitU16(.make_array, 2);
    try c.emitU8(.decorate, 0);
    const state = try hiddenConst(c, scope, "%state");
    try c.emit(.swap);
    for (0..4) |pass| {
        for (elems) |e| {
            if (e.is_static != (pass & 1 == 0)) continue;
            if ((e.kind == 5) != (pass >= 2)) continue;
            try decorateOne(p, e, state);
        }
    }
    assert(c.func.depth == depth);
    return state;
}

/// Applies one element's decorators and stores the result: a field's record, a private
/// element's new function, or nothing for a public method, which `decApply` redefines.
fn decorateOne(p: Parser, e: DecElem, state: []const u8) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    if (e.is_static) try c.emit(.swap);
    switch (e.key) {
        .private => |name| try privateAccess(p, name, e.kind),
        else => try c.emit(.dup),
    }
    switch (e.key) {
        .constant => |k| try c.emitU16(.push_const, k),
        .hidden => |h| try c.emitRef(h, .get),
        .private => |name| try c.emitU16(.push_const, try c.nameConst(name)),
    }
    if (e.value.len == 0) try c.emit(.push_undefined) else try c.emitRef(e.value, .get);
    if (e.value_set.len > 0) {
        try c.emitRef(e.value_set, .get);
        try c.emitU16(.make_array, 2);
    }
    try c.emitRef(e.decs, .get);
    try c.emitRef(state, .get);
    try c.emitU8(.push_i8, e.flags());
    try c.emitU16(.make_array, 6);
    try c.emitU8(.decorate, 1);
    // A private element's hidden binding takes the decorated function. A public one's
    // property already holds it.
    const private = e.key == .private;
    if (private and e.value_set.len > 0) {
        try storeField(c, "getter", e.value);
        try storeField(c, "setter", e.value_set);
    }
    if (e.rec.len > 0) {
        try c.emitInit(e.rec_decl);
    } else if (private) try c.emitRef(e.value, .set) else try c.emit(.pop);
    if (e.is_static) try c.emit(.swap);
    assert(c.func.depth == depth);
}

/// Stores property `field` of the record on top of the stack, which stays, in `binding`.
fn storeField(c: *Compiler, field: []const u8, binding: []const u8) Error!void {
    try c.emit(.dup);
    try c.emitU16(.get_field, try c.nameConst(field));
    try c.emitRef(binding, .set);
    assert(binding.len > 0);
}

/// Pushes `[get, set, has]` for private name `name`: arrows compiled from text, as the class's
/// default constructor is, that read, write, and test it on an object. An element without a
/// getter or setter has undefined in that place.
fn privateAccess(p: Parser, name: []const u8, kind: u8) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    const texts = [_][]const u8{ "(o) => o.{s}", "(o, v) => {{ o.{s} = v }}", "(o) => {s} in o" };
    inline for (texts, 0..) |fmt, i| {
        const absent = (i == 0 and kind == 3) or (i == 1 and kind != 3 and kind != 4 and kind != 5);
        if (absent) try c.emit(.push_undefined) else {
            const saved = p.save();
            c.lex = .init(try c.alloc().print(fmt, .{name}));
            try p.advance();
            const k = try function(p, .{ .start = 0, .loc = c.tok.loc, .kind = .arrow });
            p.restore(saved);
            c.funcs.items[c.funcs.items.len - 1].lines.clearRetainingCapacity();
            try c.emitU16(.make_closure, k);
        }
    }
    try c.emitU16(.make_array, 3);
    assert(c.func.depth == depth + 1);
}

/// Has the instance or static initializer run its extra initializers once a decorated
/// element of that placement exists, creating the initializer when the class has none. They
/// run after the private methods install and before any field (the decorators proposal,
/// InitializeInstanceElements and ClassDefinitionEvaluation).
fn elementExtras(
    p: Parser,
    scope: *Scope,
    init: *Initializer,
    elems: []const DecElem,
    state: []const u8,
    is_static: bool,
) Error!void {
    const c = p.c;
    for (elems) |e| {
        if (e.is_static != is_static) continue;
        if (init.func == null) {
            var saved: Swap = undefined;
            try init.enter(p, scope, &saved);
            c.func = saved.func;
            c.scope = saved.scope;
        }
        init.extras = state;
        init.extras_list = if (is_static) "staticExtras" else "instanceExtras";
        break;
    }
    assert(c.scope == scope);
}

const ElementContext = struct {
    scope: *Scope,
    fields: *Initializer,
    statics: *Initializer,
    ctor: *?u16,
    name: []const u8,
    loc: u32,
    derived: bool,
    decorated: *std.ArrayList(DecElem),
};

/// One class element, with the stack `[ctor, proto]` before and after.
fn classElement(p: Parser, ctx: ElementContext) Error!void {
    const c = p.c;
    var m: Member = .{};
    if (p.is("@")) {
        try decorators(p);
        m.decs = try hiddenConst(c, ctx.scope, "%decs");
    }
    var erased = typescript and c.typed and try Ts.modifiers(p);
    if (p.is("static") and !nextIs(p, "(") and !nextIs(p, "=") and
        !nextIs(p, ";") and !nextIs(p, "}") and
        (!(typescript and c.typed) or Ts.modifier(p) or nextIs(p, "{")))
    {
        try p.advance();
        m.is_static = true;
        if (typescript and c.typed) erased = try Ts.modifiers(p) or erased;
        if (p.is("{")) {
            if (m.decs != null) return c.fail(c.tok.start, "decorators are not allowed here");
            return staticBlock(p, ctx);
        }
    }
    m.start = c.tok.start;
    if (typescript and c.typed and try Ts.indexSignature(p)) return;
    // An ambient key must not evaluate its expression or allocate a field.
    if (typescript and erased and try p.eat("[")) {
        try p.skipBalanced();
        try p.expect("]");
        if (try Ts.signature(p)) return;
        try Ts.fieldType(p);
        return p.semicolon();
    }
    if (accessorAhead(p)) return autoAccessor(p, ctx, m);
    try memberPrefix(p, &m);
    const key_tok = c.tok;
    const key_text = p.text();
    const key_at = p.save();
    if (c.tok.kind == .private_name) {
        if (erased) return p.unexpected();
        if (nextIs(p, "(") or (typescript and c.typed and nextIs(p, "<")))
            return privateMethod(p, ctx, m);
        return classField(p, ctx, m);
    }
    if (try p.eat("[")) {
        if (m.is_static) try c.emit(.swap);
        try assignment(p);
        try p.expect("]");
        try c.emit(.to_property_key);
        if (typescript and c.typed) {
            if (p.is("<")) try Ts.parameters(p) else try Ts.fieldType(p);
        }
        if (!p.is("(")) return computedField(p, ctx, m);
        return computedMethod(p, ctx, m);
    }
    // ECMA-262 15.7.1 judges a key by its PropName, so `'constructor'` names the constructor.
    const named_ctor = try keyIs(p, "constructor");
    const named_proto = try keyIs(p, "prototype");
    const key = try propertyKey(p);
    const is_ctor = !m.is_static and named_ctor;
    if (typescript and c.typed) {
        _ = try p.eat("?");
        if (!is_ctor and p.is("<")) try Ts.parameters(p);
        if (p.is("(") and try Ts.signature(p)) return;
        if (erased) {
            try Ts.fieldType(p);
            return p.semicolon();
        }
    }
    if (!p.is("(")) {
        if (m.is_generator) return p.unexpected();
        if (named_ctor or (m.is_static and named_proto)) {
            return c.fail(key_tok.start, "invalid field name");
        }
        p.restore(key_at);
        return classField(p, ctx, m);
    }
    if (m.is_static and named_proto) return c.fail(key_tok.start, "invalid method name");
    if (is_ctor) {
        if (m.decs != null) return c.fail(key_tok.start, "decorators are not allowed here");
        if (m.kind != 0 or m.is_async or m.is_generator) return c.fail(key_tok.start, "invalid constructor");
        if (ctx.ctor.* != null) return c.fail(key_tok.start, "duplicate constructor");
        const k = try function(p, .{ .start = key_tok.start, .loc = key_tok.loc, .kind = .constructor, .is_derived = ctx.derived, .name = ctx.name });
        ctx.ctor.* = k;
        return;
    }
    const fn_name = try accessorName(c, m.kind & 3, if (key_tok.kind == .ident) key_text else "");
    const k = try function(p, .{
        .start = m.start,
        .loc = key_tok.loc,
        .kind = .method,
        .is_async = m.is_async,
        .is_generator = m.is_generator,
        .name = fn_name,
        .accessor = m.kind & 3,
    });
    if (m.is_static) try c.emit(.swap);
    try c.emitU16(.make_closure, k);
    const value = try keepValue(c, ctx, m);
    try c.emitU16U8(.define_member, key, m.kind);
    if (m.is_static) try c.emit(.swap);
    if (m.decs) |decs| try recordDecorated(c, ctx, m, decs, .{ .constant = key }, value);
}

/// Reads a member's `async`, `get` or `set`, and `*` prefixes into `m`.
fn memberPrefix(p: Parser, m: *Member) Error!void {
    if (typescript and p.c.typed and p.c.tok.kind == .ident and !Ts.modifier(p)) return;
    if (p.is("async") and !nextIs(p, "(") and !nextIs(p, "=") and !nextNewline(p)) {
        try p.advance();
        m.is_async = true;
    }
    const ends = [_][]const u8{ "(", "=", ";", "}", "*" };
    const accessor = for (ends) |e| {
        if (nextIs(p, e)) break false;
    } else p.is("get") or p.is("set");
    if (accessor) {
        m.kind = if (p.is("get")) 1 else 2;
        try p.advance();
    }
    if (m.kind == 0 and try p.eat("*")) m.is_generator = true;
    assert(m.kind <= 2);
    if (m.is_generator) assert(m.kind == 0);
}

/// `[key]() { ... }` with the evaluated key on the stack: defines the method under it. A
/// decorated method keeps the converted key in a hidden constant for its decorators.
fn computedMethod(p: Parser, ctx: ElementContext, m: Member) Error!void {
    const c = p.c;
    const depth = c.func.depth;
    const key = if (m.decs == null) "" else key: {
        try c.emit(.dup);
        break :key try hiddenConst(c, ctx.scope, "%key");
    };
    const k = try function(p, .{
        .start = m.start,
        .loc = c.tok.loc,
        .kind = .method,
        .is_async = m.is_async,
        .is_generator = m.is_generator,
        .accessor = m.kind & 3,
    });
    try c.emitU16(.make_closure, k);
    const value = try keepValue(c, ctx, m);
    try c.emitU8(.define_member_elem, m.kind);
    if (m.is_static) try c.emit(.swap);
    if (m.decs) |decs| try recordDecorated(c, ctx, m, decs, .{ .hidden = key }, value);
    assert(c.func.depth + 1 == depth);
}

/// Whether the property key at the current token, an identifier or a string, has PropName
/// `name`. A number or a computed key never names `constructor` or `prototype`.
fn keyIs(p: Parser, name: []const u8) Error!bool {
    const c = p.c;
    assert(name.len > 0);
    switch (c.tok.kind) {
        .ident, .escaped_ident => return same(p.text(), name),
        .string => {
            const units = try decodeString(c, p.text());
            if (units.len != name.len) return false;
            for (units, name) |u, b| if (u != b) return false;
            return true;
        },
        else => return false,
    }
}

/// `[key] = value`: the class body converts the key once, in element order, into a hidden
/// constant of the class scope, and the initializer defines the field under it
/// (ECMA-262 15.7.10, ClassFieldDefinitionEvaluation).
fn computedField(p: Parser, ctx: ElementContext, m: Member) Error!void {
    const c = p.c;
    if (m.kind != 0 or m.is_async or m.is_generator) return p.unexpected();
    assert(ctx.scope.func == c.func);
    const name = try hiddenConst(c, ctx.scope, "%field");
    if (m.is_static) try c.emit(.swap);
    const rec = try fieldRecord(c, ctx, m, .{ .hidden = name }, 5);
    const init = if (m.is_static) ctx.statics else ctx.fields;
    var saved: Swap = undefined;
    try init.enter(p, ctx.scope, &saved);
    try c.emitRef("this", .get);
    try c.emitRef(name, .get);
    if (try p.eat("=")) try namedValue(p, "") else try c.emit(.push_undefined);
    try fieldInits(c, rec);
    try c.emit(.define_public);
    try c.emit(.pop);
    try fieldExtras(c, rec);
    c.func = saved.func;
    c.scope = saved.scope;
    try p.semicolon();
}

/// `name = value` or `#name = value`: code in the instance or static initializer that defines
/// the field on `this`. The key's constant belongs to the initializer, so it parses there.
fn classField(p: Parser, ctx: ElementContext, m: Member) Error!void {
    const c = p.c;
    if (m.kind != 0 or m.is_async) return c.fail(c.tok.start, "unsupported syntax");
    const rec = if (m.decs == null) "" else try fieldRecord(c, ctx, m, try decKey(p), 5);
    const init = if (m.is_static) ctx.statics else ctx.fields;
    var saved: Swap = undefined;
    try init.enter(p, ctx.scope, &saved);
    const private = c.tok.kind == .private_name;
    if (private and same(p.text(), "#constructor")) {
        return c.fail(c.tok.start, "invalid private name");
    }
    if (private) try c.declarePrivate(p.text(), 0, m.is_static, c.tok.start);
    const name = p.text();
    const k: u16 = if (private) 0 else try propertyKey(p);
    if (private) try p.advance();
    if (typescript and c.typed) try Ts.fieldType(p);
    try c.emitRef("this", .get);
    if (!private) try c.emitU16(.push_const, k);
    if (try p.eat("=")) try namedValue(p, if (private) name else "") else try c.emit(.push_undefined);
    try fieldInits(c, rec);
    if (private) {
        try c.emitRef(name, .get);
        try c.emit(.define_private);
    } else try c.emit(.define_public);
    try c.emit(.pop);
    try fieldExtras(c, rec);
    c.func = saved.func;
    c.scope = saved.scope;
    try p.semicolon();
}

/// `#name() { ... }`: the method, getter, or setter, made once where the class body lists it,
/// with its home object, in a hidden binding of the class scope. The instance or static
/// initializer installs it on `this` before any field (ECMA-262 15.7.14 steps 28 and 36, and
/// 7.3.34, InitializeInstanceElements).
fn privateMethod(p: Parser, ctx: ElementContext, m: Member) Error!void {
    const c = p.c;
    assert(c.tok.kind == .private_name);
    assert(c.scope == ctx.scope);
    const name = p.text();
    const start = c.tok.start;
    const loc = c.tok.loc;
    if (same(name, "#constructor")) return c.fail(start, "invalid private name");
    try c.declarePrivate(name, m.kind & 3, m.is_static, start);
    try p.advance();
    const hidden = try c.alloc().print("%method{d}", .{c.func.decls.items.len});
    // A decorator may replace the method, so a decorated one's binding takes a new value.
    const d = try c.declare(ctx.scope, hidden, if (m.decs == null) .@"const" else .let, start);
    const f = try function(p, .{
        .start = start,
        .loc = loc,
        .kind = .method,
        .is_async = m.is_async,
        .is_generator = m.is_generator,
        // Stack frames name a private accessor `<anonymous>`.
        .name = if (m.kind == 0) name else "",
        .accessor = m.kind & 3,
    });
    try c.emitU16(.make_closure, f);
    try c.emitU8(.set_home, @intFromBool(m.is_static));
    try c.emitInit(d);
    const init = if (m.is_static) ctx.statics else ctx.fields;
    var saved: Swap = undefined;
    try init.enter(p, ctx.scope, &saved);
    try init.methods.append(c.alloc(), .{ .method = hidden, .name = name, .kind = m.kind & 3 });
    c.func = saved.func;
    c.scope = saved.scope;
    if (m.decs) |decs| {
        try recordDecorated(c, ctx, m, decs, .{ .private = name }, hidden);
    }
}

/// Records a decorated method, getter, or setter of member `m`, with a private method's hidden
/// binding in `value`.
fn recordDecorated(
    c: *Compiler,
    ctx: ElementContext,
    m: Member,
    decs: []const u8,
    key: DecKey,
    value: []const u8,
) Error!void {
    assert(m.kind <= 2);
    assert(decs.len > 0);
    try ctx.decorated.append(c.alloc(), .{
        .kind = m.kind + 1,
        .is_static = m.is_static,
        .key = key,
        .decs = decs,
        .value = value,
    });
}

/// Keeps a decorated element's function, on top of the stack, in a hidden constant, and
/// returns its name, or "" for an undecorated element. A later element with the same key may
/// replace the property, and the decorators still receive this function.
fn keepValue(c: *Compiler, ctx: ElementContext, m: Member) Error![]const u8 {
    if (m.decs == null) return "";
    try c.emit(.dup);
    return hiddenConst(c, ctx.scope, "%value");
}

/// Whether the current token is the `accessor` keyword, which a key on the same line follows,
/// and moves past it if so.
fn accessorAhead(p: Parser) bool {
    if (!p.is("accessor") or nextNewline(p)) return false;
    const ends = [_][]const u8{ "(", "=", ";", "}" };
    for (ends) |e| if (nextIs(p, e)) return false;
    p.advance() catch return false;
    return true;
}

/// The key of the field at the current token, as a decorator reads it, without moving past it.
fn decKey(p: Parser) Error!DecKey {
    const saved = p.save();
    defer p.restore(saved);
    if (p.c.tok.kind == .private_name) return .{ .private = p.text() };
    // A computed key's hidden binding comes once the key evaluates.
    if (p.is("[")) return .{ .hidden = "" };
    return .{ .constant = try propertyKey(p) };
}

/// Records a decorated field or auto-accessor, whose record lives in a hidden constant of the
/// class scope, and returns the record's name, or "" for an undecorated element.
fn fieldRecord(
    c: *Compiler,
    ctx: ElementContext,
    m: Member,
    key: DecKey,
    kind: u8,
) Error![]const u8 {
    const decs = m.decs orelse return "";
    if (kind != 4) assert(kind == 5);
    const name = try c.alloc().print("%rec{d}", .{c.func.decls.items.len});
    const d = try c.declare(ctx.scope, name, .@"const", c.tok.start);
    try ctx.decorated.append(c.alloc(), .{
        .kind = kind,
        .is_static = m.is_static,
        .key = key,
        .decs = decs,
        .rec = name,
        .rec_decl = d,
    });
    return name;
}

/// Runs a decorated field's initializers on the value on top of the stack, above `this`.
fn fieldInits(c: *Compiler, rec: []const u8) Error!void {
    if (rec.len == 0) return;
    const depth = c.func.depth;
    try c.emitRef(rec, .get);
    try c.emitRef("this", .get);
    try c.emitU16(.make_array, 3);
    try c.emitU8(.decorate, 2);
    assert(c.func.depth == depth);
}

/// Runs a decorated field's extra initializers on `this`, after the field is defined.
fn fieldExtras(c: *Compiler, rec: []const u8) Error!void {
    if (rec.len == 0) return;
    const depth = c.func.depth;
    try c.emitRef("this", .get);
    try c.emitRef(rec, .get);
    try c.emitU16(.push_const, try c.nameConst("extras"));
    try c.emitU16(.make_array, 3);
    try c.emitU8(.decorate, 3);
    try c.emit(.pop);
    assert(c.func.depth == depth);
}

/// `accessor x = v`: a private storage field and a getter and setter pair over it (the
/// decorators proposal, ClassElementEvaluation of AutoAccessor). The storage's name starts
/// with `#<`, which no source text can spell, so its getter and setter compile without text.
fn autoAccessor(p: Parser, ctx: ElementContext, m: Member) Error!void {
    const c = p.c;
    assert(c.scope == ctx.scope);
    const storage = try c.alloc().print("#<accessor{d}>", .{c.func.decls.items.len});
    try c.declarePrivate(storage, 0, m.is_static, c.tok.start);
    var e: DecElem = .{ .kind = 4, .is_static = m.is_static, .key = try decKey(p), .decs = "" };
    const label = if (c.tok.kind == .ident or c.tok.kind == .private_name) p.text() else "";
    const getter = try accessorFunc(p, storage, false, try accessorName(c, 1, label));
    const setter = try accessorFunc(p, storage, true, try accessorName(c, 2, label));
    if (c.tok.kind == .private_name) {
        try privateAccessor(p, ctx, m, .{ getter, setter }, &e);
    } else e.key = try publicAccessor(p, ctx, m, .{ getter, setter }, &e);
    if (typescript and c.typed) try Ts.fieldType(p);
    const rec = try fieldRecord(c, ctx, m, e.key, 4);
    if (rec.len > 0) {
        const last = &ctx.decorated.items[ctx.decorated.items.len - 1];
        last.value = e.value;
        last.value_set = e.value_set;
    }
    const init = if (m.is_static) ctx.statics else ctx.fields;
    var saved: Swap = undefined;
    try init.enter(p, ctx.scope, &saved);
    try c.emitRef("this", .get);
    if (try p.eat("=")) try assignment(p) else try c.emit(.push_undefined);
    try fieldInits(c, rec);
    try c.emitRef(storage, .get);
    try c.emit(.define_private);
    try c.emit(.pop);
    try fieldExtras(c, rec);
    c.func = saved.func;
    c.scope = saved.scope;
    try p.semicolon();
}

/// `accessor #x`: the pair as private accessors in hidden bindings, which the initializer
/// installs as it installs private methods. A decorator may replace both.
fn privateAccessor(
    p: Parser,
    ctx: ElementContext,
    m: Member,
    pair: [2]u16,
    e: *DecElem,
) Error!void {
    const c = p.c;
    const name = p.text();
    const start = c.tok.start;
    if (same(name, "#constructor")) return c.fail(start, "invalid private name");
    const kind: DeclKind = if (m.decs == null) .@"const" else .let;
    const init = if (m.is_static) ctx.statics else ctx.fields;
    for (pair, 1..) |f, half| {
        try c.declarePrivate(name, @intCast(half), m.is_static, start);
        const hidden = try c.alloc().print("%accessor{d}", .{c.func.decls.items.len});
        const d = try c.declare(ctx.scope, hidden, kind, start);
        try c.emitU16(.make_closure, f);
        try c.emitInit(d);
        var saved: Swap = undefined;
        try init.enter(p, ctx.scope, &saved);
        const half_kind: u8 = @intCast(half);
        try init.methods.append(c.alloc(), .{ .method = hidden, .name = name, .kind = half_kind });
        c.func = saved.func;
        c.scope = saved.scope;
        if (half == 1) e.value = hidden else e.value_set = hidden;
    }
    try p.advance();
}

/// `accessor x` or `accessor [k]`: defines the pair on the prototype or the class, and
/// returns the key a decorator reads. A decorated pair also stays in `e`'s hidden constants.
fn publicAccessor(
    p: Parser,
    ctx: ElementContext,
    m: Member,
    pair: [2]u16,
    e: *DecElem,
) Error!DecKey {
    const c = p.c;
    const depth = c.func.depth;
    if (m.is_static) try c.emit(.swap);
    var key: DecKey = undefined;
    if (try p.eat("[")) {
        try assignment(p);
        try p.expect("]");
        try c.emit(.to_property_key);
        key = .{ .hidden = try hiddenConst(c, c.scope, "%key") };
        for (pair, 1..) |f, half| {
            try c.emitRef(key.hidden, .get);
            try c.emitU16(.make_closure, f);
            const value = try keepValue(c, ctx, m);
            if (half == 1) e.value = value else e.value_set = value;
            try c.emitU8(.define_member_elem, @intCast(half));
        }
    } else {
        const at = c.tok.start;
        if (try keyIs(p, "constructor")) return c.fail(at, "invalid field name");
        if (m.is_static and try keyIs(p, "prototype")) return c.fail(at, "invalid field name");
        const k = try propertyKey(p);
        key = .{ .constant = k };
        for (pair, 1..) |f, half| {
            try c.emitU16(.make_closure, f);
            const value = try keepValue(c, ctx, m);
            if (half == 1) e.value = value else e.value_set = value;
            try c.emitU16U8(.define_member, k, @intCast(half));
        }
    }
    if (m.is_static) try c.emit(.swap);
    assert(c.func.depth == depth);
    return key;
}

/// An auto-accessor's getter or setter over private name `storage`, built directly since no
/// source text can name the storage.
fn accessorFunc(p: Parser, storage: []const u8, is_set: bool, name: []const u8) Error!u16 {
    const c = p.c;
    const parent = c.func;
    const parent_scope = c.scope;
    const f = try c.newFunc(parent);
    f.is_method = true;
    f.pos = c.tok.loc;
    f.name = try c.utf16(name);
    const body = try c.alloc().create(Scope);
    body.* = .{ .func = f, .parent = parent_scope, .is_body = true };
    f.body = body;
    c.func = f;
    c.scope = body;
    if (is_set) {
        _ = try c.declare(body, "v", .param, c.tok.start);
        f.nparams = 1;
        f.length = 1;
    }
    f.this_decl = try c.declare(body, "this", .this, c.tok.start);
    try c.emitU16(.ref_this, f.this_decl.?);
    try c.emitU16(.ref_param, f.this_decl.?);
    try declareNewTarget(c, body);
    if (is_set) try c.emitU16(.ref_param, 0);
    body.entry = try c.emitJump(.jump);
    try c.emitRef("this", .get);
    if (is_set) try c.emitRef("v", .get);
    try c.emitRef(storage, .get);
    if (is_set) {
        // A setter returns undefined, not the value it stores.
        try c.emit(.set_private);
        try c.emit(.pop);
        try c.emit(.push_undefined);
    } else try c.emit(.get_private);
    try c.emit(.ret);
    try c.closeScope();
    try c.finish(f);
    c.func = parent;
    c.scope = parent_scope;
    return c.addConst(.{ .func = f.index });
}

/// `static { ... }`: statements of the static initializer, in a block scope of their own.
fn staticBlock(p: Parser, ctx: ElementContext) Error!void {
    const c = p.c;
    var saved: Swap = undefined;
    try ctx.statics.enter(p, ctx.scope, &saved);
    const outer = c.func.static_block;
    c.func.static_block = true;
    try p.expect("{");
    const scope = try c.openScope(false);
    scope.holds_vars = true;
    try statementList(p);
    try c.closeScope();
    try p.expect("}");
    c.func.static_block = outer;
    assert(c.func.is_initializer);
    c.func = saved.func;
    c.scope = saved.scope;
}

/// The constructor a class without one has: `constructor() {}`, or for a derived class
/// `constructor(...args) { super(...args) }`. It compiles from that text and keeps no
/// locations, so its frame reports the class's position.
fn defaultConstructor(p: Parser, name: []const u8, loc: u32, derived: bool) Error!u16 {
    const c = p.c;
    const saved = p.save();
    const text = if (derived) "(...args) {}" else "() {}";
    c.lex = .init(text);
    try p.advance();
    const k = try function(p, .{
        .start = 0,
        .loc = loc,
        .kind = .constructor,
        .is_derived = derived,
        .forward_args = derived,
        .name = name,
    });
    p.restore(saved);
    const f = c.funcs.items[c.funcs.items.len - 1];
    assert(f.is_class);
    f.lines.clearRetainingCapacity();
    return k;
}

/// Whether the token after the current one is `s`.
fn nextIs(p: Parser, s: []const u8) bool {
    const saved = p.save();
    defer p.restore(saved);
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    return p.is(s);
}

/// Whether a line terminator comes before the token after the current one.
fn nextNewline(p: Parser) bool {
    const saved = p.save();
    defer p.restore(saved);
    p.advance() catch {
        p.forget(saved);
        return false;
    };
    return p.c.tok.newline;
}

/// The value of a numeric literal: decimal, hex, octal, or binary, with `_` separators.
fn numberValue(c: *Compiler, text: []const u8) Error!f64 {
    var buf: [400]u8 = undefined;
    var n: u32 = 0;
    for (text) |ch| {
        if (ch == '_') continue;
        if (n >= buf.len) return std.fmt.parseFloat(f64, "Infinity") catch unreachable;
        buf[n] = ch;
        n += 1;
    }
    const digits = buf[0..n];
    if (digits.len > 2 and digits[0] == '0' and std.ascii.isAlphabetic(digits[1]) and
        std.ascii.toLower(digits[1]) != 'e')
    {
        const radix: f64 = switch (std.ascii.toLower(digits[1])) {
            'x' => 16,
            'o' => 8,
            else => 2,
        };
        var x: f64 = 0;
        for (digits[2..]) |ch| {
            const d = std.fmt.charToDigit(ch, @intFromFloat(radix)) catch
                return c.fail(c.tok.start, "invalid number literal");
            x = x * radix + @as(f64, @floatFromInt(d));
        }
        return x;
    }
    if (digits.len > 1 and digits[0] == '0' and lexer.isDigit(digits[1])) {
        if (!c.sloppy() or std.mem.indexOfScalar(u8, text, '_') != null)
            return c.fail(c.tok.start, "Octal literals are not allowed in strict mode");
        var value: f64 = 0;
        for (digits) |d| {
            if (d == '8' or d == '9') break;
            if (d < '0' or d > '7') return c.fail(c.tok.start, "invalid octal literal");
            value = value * 8 + @as(f64, @floatFromInt(d - '0'));
        } else return value;
    }
    return std.fmt.parseFloat(f64, digits) catch c.fail(c.tok.start, "invalid number literal");
}

/// A numeric property key's canonical string, as `{1.50: x}` names the key "1.5".
/// A BigInt literal's magnitude: its digits after any `0x`, `0o`, or `0b` prefix, without
/// separators or the `n`.
fn bigintValue(c: *Compiler, text: []const u8) Error![]const u32 {
    assert(text.len >= 2);
    assert(text[text.len - 1] == 'n');
    var body = text[0 .. text.len - 1];
    var radix: u8 = 10;
    if (body.len > 2 and body[0] == '0' and std.ascii.isAlphabetic(body[1])) {
        radix = switch (std.ascii.toLower(body[1])) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => return c.fail(c.tok.start, "invalid number literal"),
        };
        body = body[2..];
    } else if (body.len > 1 and body[0] == '0') return c.fail(c.tok.start, "invalid BigInt literal");
    var units: std.ArrayList(u16) = .empty;
    for (body) |ch| if (ch != '_') try units.append(c.alloc(), ch);
    if (units.items.len == 0) return c.fail(c.tok.start, "invalid number literal");
    const n = bigint.limbsFor(units.items.len, radix);
    const out = try c.alloc().alloc(u32, n);
    @memset(out, 0);
    const len = bigint.fromDigits(out, units.items, radix) orelse return c.fail(c.tok.start, "invalid number literal");
    if (bigint.bitLen(out[0..len]) > bigint.max_bits) return c.fail(c.tok.start, "invalid BigInt literal");
    return out[0..len];
}

/// A BigInt literal property name: its decimal digits.
fn bigintKey(c: *Compiler, text: []const u8) Error![]const u8 {
    const m = try bigintValue(c, text);
    const work = try c.alloc().dupe(u32, m);
    const buf = try c.alloc().alloc(u8, @intCast(bigint.maxDigits(bigint.bitLen(m), 10) + 1));
    return bigint.toDigits(buf, work, 10);
}

fn numberKey(c: *Compiler, text: []const u8) Error![]const u8 {
    const x = try numberValue(c, text);
    var buf: [40]u8 = undefined;
    return c.alloc().dupe(u8, number.toString(x, &buf));
}

/// A string literal's value, quotes included in `text`.
/// Decodes the `\\u` escapes of an identifier token to UTF-8. Each escape must name a code point
/// that may appear in an identifier, so a lone surrogate or `\\u0020` fails (ECMA-262 12.7).
fn decodeIdent(c: *Compiler, t: Token) Error![]const u8 {
    const raw = c.lex.src[t.start..t.end];
    assert(t.kind == .escaped_ident);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            try out.append(c.alloc(), raw[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= raw.len or raw[i + 1] != 'u') return c.fail(t.start, "invalid escape sequence");
        var units: std.ArrayList(u16) = .empty;
        i = try escape(c, raw, i + 1, &units, t.start);
        const cp: u21 = if (units.items.len == 2) 0x10000 + ((@as(u21, units.items[0]) - 0xD800) << 10) +
            (units.items[1] - 0xDC00) else units.items[0];
        const first = out.items.len == 0;
        const valid = if (cp >= 0x80)
            lexer.identCodePoint(cp, first)
        else if (first)
            cp != '\\' and lexer.isIdentStart(@intCast(cp))
        else
            cp != '\\' and lexer.isIdentPart(@intCast(cp));
        if (!valid) return c.fail(t.start, "invalid identifier escape");
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return c.fail(t.start, "invalid identifier escape");
        try out.appendSlice(c.alloc(), buf[0..n]);
    }
    assert(i == raw.len);
    return out.items;
}

/// The value of a run of hex digits, or null when it is empty, holds any other byte, or passes
/// 0x10FFFF. ECMA-262 12.9.4 allows no sign and no numeric separator in an escape, which
/// `std.fmt.parseInt` would accept.
fn hexDigits(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    var v: u32 = 0;
    for (text) |ch| {
        const d: u32 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        v = v * 16 + d;
        if (v > 0x10FFFF) return null;
    }
    assert(v <= 0x10FFFF);
    return v;
}

fn decodeString(c: *Compiler, text: []const u8) Error![]const u16 {
    assert(text.len >= 2);
    return decodeEscapes(c, text[1 .. text.len - 1], c.tok.start, c.sloppy());
}

/// Decodes escapes in string or template characters to UTF-16 code units.
fn decodeEscapes(c: *Compiler, text: []const u8, at: u32, legacy: bool) Error![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    var i: u32 = 0;
    while (i < text.len) {
        if (text[i] != '\\') {
            const start = i;
            while (i < text.len and text[i] != '\\') i += 1;
            var chunk = text[start..i];
            // Template literals normalize CR and CRLF to LF.
            if (std.mem.indexOfScalar(u8, chunk, '\r') != null) {
                chunk = try std.mem.replaceOwned(u8, c.alloc(), chunk, "\r\n", "\n");
                chunk = try std.mem.replaceOwned(u8, c.alloc(), chunk, "\r", "\n");
            }
            try out.appendSlice(c.alloc(), try c.utf16(chunk));
            continue;
        }
        i += 1;
        if (i >= text.len) return c.fail(at, "unexpected end of string");
        if (legacy and text[i] >= '0' and text[i] <= '7') {
            const end = @min(text.len, i + @as(u32, if (text[i] <= '3') 3 else 2));
            var unit: u16 = 0;
            while (i < end and text[i] >= '0' and text[i] <= '7') : (i += 1)
                unit = unit * 8 + (text[i] - '0');
            try out.append(c.alloc(), unit);
        } else if (legacy and (text[i] == '8' or text[i] == '9')) {
            try out.append(c.alloc(), text[i]);
            i += 1;
        } else i = try escape(c, text, i, &out, at);
    }
    assert(i == text.len);
    return out.items;
}

fn escape(c: *Compiler, text: []const u8, start: u32, out: *std.ArrayList(u16), at: u32) Error!u32 {
    var i = start;
    const ch = text[i];
    i += 1;
    const simple: ?u16 = switch (ch) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'b' => 0x08,
        'f' => 0x0C,
        'v' => 0x0B,
        '0' => if (i < text.len and lexer.isDigit(text[i])) null else 0,
        '\n' => return i,
        '\r' => return if (i < text.len and text[i] == '\n') i + 1 else i,
        0xE2 => if (lexer.Lexer.lineTerminatorLen(text[start..]) != 0) return start + 3 else null,
        else => null,
    };
    if (simple) |u| {
        try out.append(c.alloc(), u);
        return i;
    }
    if (ch == 'x') {
        if (i + 2 > text.len) return c.fail(at, "invalid escape sequence");
        const v = hexDigits(text[i .. i + 2]) orelse return c.fail(at, "invalid escape sequence");
        try out.append(c.alloc(), @intCast(v));
        return i + 2;
    }
    if (ch == 'u') {
        var cp: u21 = 0;
        if (i < text.len and text[i] == '{') {
            const close = std.mem.indexOfScalarPos(u8, text, i, '}') orelse return c.fail(at, "invalid escape sequence");
            const v = hexDigits(text[i + 1 .. close]) orelse
                return c.fail(at, "invalid escape sequence");
            if (v > 0x10FFFF) return c.fail(at, "invalid escape sequence");
            cp = @intCast(v);
            i = @intCast(close + 1);
        } else {
            if (i + 4 > text.len) return c.fail(at, "invalid escape sequence");
            const v = hexDigits(text[i .. i + 4]) orelse
                return c.fail(at, "invalid escape sequence");
            cp = @intCast(v);
            i += 4;
        }
        if (cp >= 0x10000) {
            try out.appendSlice(c.alloc(), &.{ @intCast(0xD800 + ((cp - 0x10000) >> 10)), @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)) });
        } else try out.append(c.alloc(), @intCast(cp));
        return i;
    }
    if (lexer.isDigit(ch)) return c.fail(at, "octal escape sequences are not allowed in strict mode");
    if (std.mem.startsWith(u8, text[start..], "\u{2028}") or
        std.mem.startsWith(u8, text[start..], "\u{2029}")) return start + 3;
    // Any other character escapes to itself, a multi-byte one included.
    const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
    const end = @min(start + n, @as(u32, @intCast(text.len)));
    try out.appendSlice(c.alloc(), try c.utf16(text[start..end]));
    return end;
}
