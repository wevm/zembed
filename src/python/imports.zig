//! Compiling source into code objects, and the import system. A module the machine has not
//! loaded runs through the prelude's `_import`, which calls `import_step` until every module
//! an import names is in `sys.modules`, running each new module's code with `exec`. Sources
//! come from the library modules built into the machine, then from the host's files along
//! `sys.path` or a package's `__path__`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const code = @import("code.zig");
const heap_mod = @import("heap.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const seq = @import("seq.zig");
const compiler = @import("compiler.zig");
const ast = @import("ast.zig");
const natives = @import("natives.zig");
const parser = @import("parser.zig");
const nat_ucd = @import("nat_ucd.zig");
const unlzma = @import("unlzma.zig");
const capi = @import("capi/capi.zig");

const Allocator = std.mem.Allocator;

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const C = vm_mod.C;
const F = vm_mod.F;

/// Library modules written in Python and built into the machine, from `lib/<name>.py`.
const library_names = [_][]const u8{ "select", "_abc", "_posixsubprocess", "_socket", "_ast", "_asyncio", "_bisect", "_blake2", "_codecs", "_codecs_cn", "_codecs_hk", "_codecs_iso2022", "_codecs_jp", "_codecs_kr", "_codecs_tw", "_collections", "_contextvars", "_csv", "csv", "_datetime", "_functools", "_hashlib", "mmap", "linecache", "_py_warnings", "warnings", "_heapq", "_imp", "_interpqueues", "_interpreters", "_io", "_json", "_md5", "_multibytecodec", "_opcode", "_operator", "_pickle", "_queue", "_random", "_remote_debugging", "_sha1", "_sha2", "_sha3", "_signal", "_sre", "_string", "_struct", "_sysconfigdata__linux_x86_64-linux-gnu", "_thread", "_tokenize", "token", "tokenize", "_types", "_typing", "_uuid", "_warnings", "_weakref", "array", "atexit", "binascii", "collections", "collections.abc", "errno", "faulthandler", "gc", "heapq", "io", "itertools", "hashlib", "marshal", "math", "os", "posix", "posixpath", "platform", "pyexpat", "random", "resource", "string", "string.templatelib", "termios", "struct", "time", "types", "unicodedata", "zlib", "_lzma", "_bz2", "json", "json.decoder", "json.encoder", "json.scanner", "re", "re._casefix", "re._compiler", "re._constants", "re._parser", "ctypes", "cmath", "asyncio", "traceback", "weakref", "pydoc", "_suggestions" };

const library = blk: {
    var out: [library_names.len]struct { name: []const u8, source: []const u8 } = undefined;
    for (library_names, 0..) |n, i| out[i] = .{ .name = n, .source = @embedFile("lib/" ++ n ++ ".py") };
    break :blk out;
};

/// Compile `source` into a code object on the heap. A syntax error raises SyntaxError.
pub fn compileSource(vm: *Vm, source: []const u8, filename: []const u8, eval: bool) Err!u32 {
    return compileMode(vm, source, filename, if (eval) .eval else .exec, false);
}

/// Charges for the compiler's work on `len` bytes of source. A short source costs nothing more
/// than its instruction.
pub fn chargeSource(vm: *Vm, len: usize) Err!void {
    if (len < 1024) return;
    try vm.charge(len * 8);
}

/// The modes of `compile`.
pub const Mode = enum { exec, eval, single };

/// Compile `source` in `mode` into a code object on the heap. `top_await` lets the module
/// await at its top level.
pub fn compileMode(vm: *Vm, source: []const u8, filename: []const u8, mode: Mode, top_await: bool) Err!u32 {
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    var failure: compiler.Failure = .{ .top_await = top_await };
    const unit = (switch (mode) {
        .eval => compiler.compileEval(arena.allocator(), source, &failure),
        .exec => compiler.compileModule(arena.allocator(), source, &failure),
        .single => compiler.compileInteractive(arena.allocator(), source, &failure),
    }) catch |err| switch (err) {
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
        error.SyntaxError, error.IndentationError => return syntaxError(vm, source, filename, failure),
    };
    const fname = try text.newStr(vm, filename);
    return materialize(vm, unit, fname, 0);
}

/// Raises the SyntaxError or IndentationError that `failure` describes.
pub fn syntaxError(vm: *Vm, source: []const u8, filename: []const u8, failure: compiler.Failure) Err {
    // Source nested past the parser's or the compiler's bound raises as CPython's limits do.
    if (std.mem.eql(u8, failure.message, ast.too_complex)) return vm.raiseMsg(.MemoryError, ast.too_complex);
    if (std.mem.eql(u8, failure.message, ast.too_deep)) return vm.raiseMsg(.RecursionError, ast.too_deep);
    const line_text = lineOf(source, failure.line);
    const msg = try text.newStr(vm, failure.message);
    const fname = try text.newStr(vm, filename);
    // A source refused as not UTF-8 shows its line with U+FFFD, as CPython does, since a str
    // holds only text the machine can walk.
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(vm.gpa);
    replaceInvalid(vm.gpa, line_text, &shown) catch return vm.raiseMsg(.MemoryError, "");
    const lt = try text.newStr(vm, shown.items);
    const line: Value = Value.small(failure.line).?;
    const offset: Value = Value.small(if (failure.indentation)
        indentOffset(line_text, failure.message)
    else
        errorOffset(line_text, failure.col)).?;
    // An indentation error ends at -1 on its line, as CPython's tokenizer reports it, so a
    // traceback draws no caret under it.
    const end_line: Value = if (failure.indentation) line else .none;
    const end_offset: Value = if (failure.indentation) Value.small(-1).? else .none;
    const details = try object.newTuple(vm, &.{ fname, line, offset, lt, end_line, end_offset });
    const cls: vm_mod.Cls = if (failure.indentation) .IndentationError else .SyntaxError;
    const e = try object.newException(vm, vm.class(cls), &.{ msg, details });
    try object.setExcAttr(vm, e, try text.intern(vm, "msg"), msg);
    try object.setExcAttr(vm, e, try text.intern(vm, "filename"), fname);
    try object.setExcAttr(vm, e, try text.intern(vm, "lineno"), line);
    try object.setExcAttr(vm, e, try text.intern(vm, "offset"), offset);
    try object.setExcAttr(vm, e, try text.intern(vm, "text"), lt);
    try object.setExcAttr(vm, e, try text.intern(vm, "end_lineno"), end_line);
    try object.setExcAttr(vm, e, try text.intern(vm, "end_offset"), end_offset);
    return vm.throw(e);
}

/// The offset CPython's tokenizer gives an indentation error: past the line for an unindent
/// that matches no outer level, and the indent's width for an unexpected indent.
fn indentOffset(line_text: []const u8, message: []const u8) u32 {
    const body = std.mem.trimStart(u8, line_text, " \t\x0c");
    assert(body.len <= line_text.len);
    if (std.mem.startsWith(u8, message, "unindent")) return errorOffset(line_text, @intCast(line_text.len + 1));
    const width: u32 = @intCast(line_text.len - body.len);
    assert(width <= line_text.len);
    return @max(width, 1);
}

/// The 1-based character offset of byte column `col` (1-based) in `line_text`. A failure
/// that names only its line points at the line's first character that is not a space.
fn errorOffset(line_text: []const u8, col: u32) u32 {
    const end: usize = if (col == 0)
        line_text.len - std.mem.trimStart(u8, line_text, " \t\x0c").len
    else
        @min(col - 1, line_text.len);
    var chars: u32 = 0;
    // Each UTF-8 character has one byte that is not a continuation byte.
    for (line_text[0..end]) |b| chars += @intFromBool(b & 0xC0 != 0x80);
    assert(chars <= end);
    return chars + 1;
}

/// Appends `bytes` to `out` with each sequence that is not UTF-8 replaced by U+FFFD.
fn replaceInvalid(gpa: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    try out.ensureTotalCapacity(gpa, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        const valid = len > 0 and i + len <= bytes.len and
            if (std.unicode.utf8Decode(bytes[i .. i + len])) |_| true else |_| false;
        if (valid) {
            try out.appendSlice(gpa, bytes[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(gpa, "\u{FFFD}");
            i += 1;
        }
    }
    assert(i == bytes.len);
    assert(out.items.len >= bytes.len);
}

fn lineOf(source: []const u8, line: u32) []const u8 {
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 1;
    while (it.next()) |l| : (n += 1) if (n == line) return l;
    return "";
}

const max_nesting = 200;

pub fn materialize(vm: *Vm, unit: *const compiler.Unit, filename: Value, depth: u32) Err!u32 {
    if (depth > max_nesting) return vm.raiseMsg(.RecursionError, "too many nested scopes");
    const c = try vm.heap.allocValues(.code, vm.class(.code), C.count, .none);
    const bc = try vm.heap.newRaw(.raw, 0, @intCast(unit.bytecode.len));
    @memcpy(vm.heap.data(bc), unit.bytecode);
    const lines = try vm.heap.newRaw(.raw, 0, @intCast(unit.lines.len * 8));
    for (unit.lines, 0..) |l, i| {
        std.mem.writeInt(u32, vm.heap.data(lines)[i * 8 ..][0..4], l.pc, .little);
        std.mem.writeInt(u32, vm.heap.data(lines)[i * 8 + 4 ..][0..4], l.line, .little);
    }
    const consts = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(unit.consts.len), .none);
    for (unit.consts, 0..) |k, i| {
        const v = try constValue(vm, k, filename, depth);
        vm.heap.values(consts)[i] = v;
    }
    const cell_params = try vm.heap.newRaw(.raw, 0, @intCast(unit.cell_params.len * 4));
    for (unit.cell_params, 0..) |p, i| std.mem.writeInt(i32, vm.heap.data(cell_params)[i * 4 ..][0..4], p, .little);
    const v_names = try nameTuple(vm, unit.names);
    const v_varnames = try nameTuple(vm, unit.varnames);
    const v_cellvars = try nameTuple(vm, unit.cellvars);
    const v_freevars = try nameTuple(vm, unit.freevars);
    const layout = try vm.heap.newRaw(.raw, 0, @sizeOf(code.Layout));
    const locals_base: u32 = vm_mod.F.head + 2 * unit.blocksize;
    const cells_base: u32 = locals_base + @as(u32, @intCast(unit.varnames.len));
    const ncells: u32 = @intCast(unit.cellvars.len);
    const stack_base = cells_base + ncells + @as(u32, @intCast(unit.freevars.len));
    _ = code.bindSlots(vm.heap.data(bc), locals_base, cells_base);
    const lay: code.Layout = .{
        .locals_base = locals_base,
        .cells_base = cells_base,
        .stack_base = stack_base,
        .frame_size = stack_base + unit.stacksize + 2,
        .argcount = unit.argcount,
        .kwonly = unit.kwonly,
        .flags = unit.flags,
        .ncells = ncells,
    };
    @memcpy(vm.heap.data(layout), std.mem.asBytes(&lay));
    const v_name = try nat_ucd.identifier(vm, unit.name);
    const v_qualname = try text.newStr(vm, unit.qualname);
    const f = vm.heap.values(c);
    f[C.bytecode] = .ref(bc);
    f[C.consts] = .ref(consts);
    f[C.names] = v_names;
    f[C.varnames] = v_varnames;
    f[C.cellvars] = v_cellvars;
    f[C.freevars] = v_freevars;
    f[C.name] = v_name;
    f[C.qualname] = v_qualname;
    f[C.filename] = filename;
    f[C.first_line] = Value.small(unit.first_line).?;
    f[C.lines] = .ref(lines);
    f[C.flags] = Value.small(unit.flags).?;
    f[C.argcount] = Value.small(unit.argcount).?;
    f[C.posonly] = Value.small(unit.posonly).?;
    f[C.kwonly] = Value.small(unit.kwonly).?;
    f[C.nlocals] = Value.small(unit.varnames.len).?;
    f[C.stacksize] = Value.small(unit.stacksize + 2).?;
    f[C.blocksize] = Value.small(unit.blocksize).?;
    f[C.cell_params] = .ref(cell_params);
    f[C.layout] = .ref(layout);
    return c;
}

fn nameTuple(vm: *Vm, names: []const []const u8) Err!Value {
    if (names.len == 0) return object.newTuple(vm, &.{});
    const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(names.len), .none);
    for (names, 0..) |n, i| {
        const s = try nat_ucd.identifier(vm, n);
        vm.heap.values(t)[i] = s;
    }
    return .ref(t);
}

fn constValue(vm: *Vm, k: compiler.Const, filename: Value, depth: u32) Err!Value {
    return switch (k) {
        .none => .none,
        .true => .true,
        .false => .false,
        .ellipsis => .ellipsis,
        .int => |digits| try num.parseInt(vm, digits, 0) orelse vm.raiseMsg(.SyntaxError, "invalid integer literal"),
        .float => |x| .float(x),
        .imag => |x| try ops.newComplex(vm, 0, x),
        .str => |s| if (isIdentifier(s)) try text.intern(vm, s) else try text.newStr(vm, s),
        .name => |s| try nat_ucd.identifier(vm, s),
        .bytes => |b| try seq.newBytes(vm, b),
        .code => |u| .ref(try materialize(vm, u, filename, depth + 1)),
        .tuple => |items| blk: {
            // Every empty tuple constant is the shared empty tuple, as in CPython.
            if (items.len == 0) break :blk try object.newTuple(vm, &.{});
            const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), @intCast(items.len), .none);
            for (items, 0..) |item, i| {
                const v = try constValue(vm, item, filename, depth + 1);
                vm.heap.values(t)[i] = v;
            }
            break :blk .ref(t);
        },
    };
}

fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

// Imports.

fn modules(vm: *Vm) u32 {
    return vm.roots.modules;
}

fn isModule(vm: *const Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .module;
}

/// The absolute module name for `name` at `level` relative to the importing globals.
fn absolute(vm: *Vm, globals: u32, name: []const u8, level: i64, out: []u8) Err![]const u8 {
    if (level <= 0) {
        if (name.len == 0) return vm.raiseMsg(.ValueError, "Empty module name");
        return name;
    }
    var package: []const u8 = "";
    const pkg = try coll.dictGet(vm, globals, vm.name(.__package__));
    if (pkg != null and text.isStr(vm, pkg.?)) {
        package = text.slice(vm, pkg.?);
    } else if (try coll.dictGet(vm, globals, vm.name(.__name__))) |n| if (text.isStr(vm, n)) {
        package = text.slice(vm, n);
        if (try coll.dictGet(vm, globals, vm.name(.__path__)) == null) {
            package = if (std.mem.lastIndexOfScalar(u8, package, '.')) |i| package[0..i] else "";
        }
    };
    if (package.len == 0) return vm.raiseMsg(.ImportError, "attempted relative import with no known parent package");
    var base = package;
    var up = level - 1;
    while (up > 0) : (up -= 1) {
        const i = std.mem.lastIndexOfScalar(u8, base, '.') orelse return vm.raiseMsg(.ImportError, "attempted relative import beyond top-level package");
        base = base[0..i];
    }
    if (name.len == 0) {
        if (base.len > out.len) return vm.raiseMsg(.ImportError, "module name too long");
        @memcpy(out[0..base.len], base);
        return out[0..base.len];
    }
    const total = base.len + 1 + name.len;
    if (total > out.len) return vm.raiseMsg(.ImportError, "module name too long");
    @memcpy(out[0..base.len], base);
    out[base.len] = '.';
    @memcpy(out[base.len + 1 .. total], name);
    return out[0..total];
}

fn loaded(vm: *Vm, name: []const u8) Err!?Value {
    var buf: [256]u8 = undefined;
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    const key = try text.newStr(vm, buf[0..name.len]);
    const found = try coll.dictGet(vm, modules(vm), key) orelse return null;
    // A None entry blocks the import, which test helpers use to hide accelerator modules.
    if (found == .none) return halted(vm, name);
    return found;
}

fn halted(vm: *Vm, name: []const u8) Err {
    assert(name.len <= 256);
    var buf: [320]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "import of {s} halted; None in sys.modules", .{name}) catch
        unreachable;
    const s = try text.newStr(vm, msg);
    const e = try object.newException(vm, vm.class(.ModuleNotFoundError), &.{s});
    try object.setExcAttr(vm, e, vm.name(.name), try text.newStr(vm, name));
    return vm.throw(e);
}

/// The import's result when every module it needs is loaded, or the first missing name.
const Resolution = union(enum) { value: Value, missing: []const u8 };

/// Whether `globals` belong to a module of this library, by their `__name__`. A guest can
/// forge the name, and then reaches what `gc._native` already gives it.
fn ofLibrary(vm: *Vm, globals: u32) Err!bool {
    const v = try coll.dictGet(vm, globals, vm.name(.__name__)) orelse return false;
    if (!text.isStr(vm, v)) return false;
    const name = text.slice(vm, v);
    for (library_names) |n| if (std.mem.eql(u8, n, name)) return true;
    // The C API's helpers, and the part of `urllib.request` that this library adds.
    return std.mem.eql(u8, name, "_capi") or std.mem.eql(u8, name, "urllib.request");
}

fn resolve(vm: *Vm, globals: u32, name_v: Value, fromlist: Value, level_v: Value, buf: []u8) Err!Resolution {
    if (!text.isStr(vm, name_v)) return vm.typeError("module name must be str, not {s}", .{object.typeName(vm, name_v)});
    const level: i64 = if (level_v.isSmall()) level_v.asSmall() else 0;
    if (level < 0) return vm.raiseMsg(.ValueError, "level must be >= 0");
    const name = text.slice(vm, name_v);
    const abs = try absolute(vm, globals, name, level, buf);
    // Only a library module imports `_native`. For a guest the name is free, so its own
    // `_native.py` loads as any other module.
    if (std.mem.eql(u8, abs, "_native") and try ofLibrary(vm, globals)) {
        return .{ .value = vm.roots.native };
    }
    // Each prefix of the dotted name must be loaded, parents first.
    var end: usize = 0;
    while (end < abs.len) {
        end = if (std.mem.indexOfScalarPos(u8, abs, end + 1, '.')) |i| i else abs.len;
        if (try loaded(vm, abs[0..end]) == null) return .{ .missing = abs[0..end] };
    }
    const module = (try loaded(vm, abs)).?;
    const from_items = try fromItems(vm, fromlist);
    if (from_items.len > 0) {
        if (isModule(vm, module) and try coll.dictGet(vm, object.moduleDict(vm, module.asRef()), vm.name(.__path__)) != null) {
            for (from_items) |item| {
                if (!text.isStr(vm, item)) continue;
                const sub = text.slice(vm, item);
                if (std.mem.eql(u8, sub, "*")) continue;
                if (try coll.dictGet(vm, object.moduleDict(vm, module.asRef()), item) != null) continue;
                const full_len = abs.len + 1 + sub.len;
                if (full_len > buf.len) continue;
                // `abs` may be the name itself rather than a prefix of `buf`.
                if (abs.ptr != buf.ptr) @memcpy(buf[0..abs.len], abs);
                buf[abs.len] = '.';
                @memcpy(buf[abs.len + 1 .. full_len], sub);
                if (try loaded(vm, buf[0..full_len]) != null) continue;
                // Once importlib runs imports, it finds submodules along any `__path__`, such
                // as a namespace package's, and ignores a name that is no submodule.
                if (try loaded(vm, "importlib._bootstrap") != null) return .{ .missing = buf[0..full_len] };
                if (try find(vm, buf[0..full_len])) |f| {
                    if (f.owned) vm.gpa.free(f.source);
                    return .{ .missing = buf[0..full_len] };
                }
            }
        }
        // Another object in `sys.modules` takes importlib's own fromlist handling, which
        // reads its `__path__` as an attribute. Only an installed bootstrap runs it.
        if (!isModule(vm, module) and try loaded(vm, "_frozen_importlib") != null) return .{ .missing = abs };
        return .{ .value = module };
    }
    if (level > 0 and name.len == 0) return .{ .value = module };
    // `import a.b` binds `a`, the first component after the relative base.
    const first_end = if (level > 0) abs.len - name.len + (std.mem.indexOfScalar(u8, name, '.') orelse name.len) else std.mem.indexOfScalar(u8, abs, '.') orelse abs.len;
    return .{ .value = (try loaded(vm, abs[0..first_end])).? };
}

fn fromItems(vm: *Vm, fromlist: Value) Err![]const Value {
    if (fromlist == .none or !fromlist.isRef()) return &.{};
    return switch (vm.heap.kind(fromlist.asRef())) {
        .tuple => object.tupleItems(vm, fromlist.asRef()),
        .list => coll.listItems(vm, fromlist.asRef()),
        else => &.{},
    };
}

/// `import_name`: the module, or a call to the prelude's `_import` that loads what is missing.
pub fn importName(vm: *Vm, frame: u32, name: Value, fromlist: Value, level: Value) Err!Outcome {
    const globals = vm.heap.field(frame, F.globals).asRef();
    // An `__import__` that replaced the builtin one receives every import statement, as in
    // CPython's IMPORT_NAME, with the frame's locals or None in a function.
    const hook = try vm.builtinsGet(globals, vm.name(.__import__)) orelse
        return vm.raiseMsg(.ImportError, "__import__ not found");
    if (hook.isRef() and vm.heap.kind(hook.asRef()) != .native) {
        const locals = vm.heap.field(frame, F.locals).*;
        const args = [_]Value{ name, .ref(globals), locals, fromlist, level };
        return @import("call.zig").prepare(vm, hook, .empty, &args, .none);
    }
    return importModule(vm, globals, name, fromlist, level);
}

/// `import_name` of a `lazy` import, or of one the lazy imports mode may make lazy: the
/// prelude decides when the statement is explicit, the mode is "all", or the globals name
/// `__lazy_modules__`, and the import is eager otherwise (PEP 810).
pub fn lazyImportName(vm: *Vm, frame: u32, name: Value, fromlist: Value, level: Value, explicit: bool) Err!Outcome {
    const globals = vm.heap.field(frame, F.globals).asRef();
    assert(globals != 0);
    const state = try vm.preludeValue("_lazy_state");
    assert(state.isRef());
    const all = coll.listItems(vm, state.asRef())[0] == .true;
    const compat = try coll.dictGet(vm, globals, try text.intern(vm, "__lazy_modules__")) != null;
    const locals = vm.heap.field(frame, F.locals).*;
    // Code that `exec` runs with its own locals, as in a function or class, imports eagerly.
    const own_locals = locals.isRef() and locals.asRef() != globals;
    if (!explicit and (own_locals or (!all and !compat))) return importName(vm, frame, name, fromlist, level);
    vm.lazy_imports = true;
    const args = [_]Value{ name, .ref(globals), locals, fromlist, level, .boolean(explicit) };
    return vm.preludeCall("_lazy_import_name", &args);
}

pub fn importModule(vm: *Vm, globals: u32, name: Value, fromlist: Value, level: Value) Err!Outcome {
    try vm.charge(10);
    var buf: [512]u8 = undefined;
    switch (try resolve(vm, globals, name, fromlist, level, &buf)) {
        .value => |v| return .{ .value = v },
        .missing => return vm.preludeCall("_import", &.{ name, .ref(globals), fromlist, level }),
    }
}

/// `import_step(name, globals, fromlist, level)`: the module when the import is complete,
/// or a tuple of the next new module and its code for the prelude to run.
pub fn importStep(vm: *Vm, a: natives.Args) Err!Value {
    var buf: [512]u8 = undefined;
    const g = a.at(1);
    const globals = if (g.isRef() and vm.heap.kind(g.asRef()) == .dict) g.asRef() else vm.heap.field(vm.roots.frame, F.globals).asRef();
    const missing = switch (try resolve(vm, globals, a.at(0), a.at(2), a.at(3), &buf)) {
        .value => |v| return v,
        .missing => |m| m,
    };
    // A C extension the build links loads by its init, then the import resolves again.
    if (capi.enabled) if (try capi.importExtension(vm, missing)) |_| {
        var again: [512]u8 = undefined;
        switch (try resolve(vm, globals, a.at(0), a.at(2), a.at(3), &again)) {
            .value => |v| return v,
            .missing => {},
        }
    };
    var found = try find(vm, missing) orelse return notFound(vm, missing);
    if (found.stored) |p| {
        found = .{ .source = try unpack(vm, p), .path = "", .package = p.package, .owned = true };
    }
    defer if (found.owned) vm.gpa.free(found.source);
    const name = try text.newStr(vm, missing);
    const d = (try coll.newDict(vm, 16)).asRef();
    const m = try vm.heap.allocValues(.module, vm.class(.module), 1, .none);
    vm.heap.field(m, 0).* = .ref(d);
    try coll.dictSet(vm, d, vm.name(.__name__), name);
    try coll.dictSet(vm, d, vm.name(.__doc__), .none);
    try coll.dictSet(vm, d, vm.name(.__spec__), .none);
    try coll.dictSet(vm, d, vm.name(.__loader__), .none);
    const parent_end = std.mem.lastIndexOfScalar(u8, missing, '.');
    const package = if (found.package) missing else if (parent_end) |i| missing[0..i] else "";
    try coll.dictSet(vm, d, vm.name(.__package__), try text.newStr(vm, package));
    if (found.path.len > 0) try coll.dictSet(vm, d, vm.name(.__file__), try text.newStr(vm, found.path));
    if (found.portions != .none) {
        try coll.dictSet(vm, d, vm.name(.__path__), found.portions);
    } else if (found.package and found.path.len == 0) {
        // A library package finds its submodules among the library modules, along no directory.
        try coll.dictSet(vm, d, vm.name(.__path__), try coll.newList(vm, &.{}));
    } else if (found.package) {
        const dir = std.fs.path.dirnamePosix(found.path) orelse "";
        const p = try coll.newList(vm, &.{try text.newStr(vm, dir)});
        try coll.dictSet(vm, d, vm.name(.__path__), p);
    }
    try coll.dictSet(vm, d, vm.name(.__builtins__), (try coll.dictGet(vm, modules(vm), try text.intern(vm, "builtins"))).?);
    const code_obj = try compileSource(vm, found.source, if (found.path.len > 0) found.path else missing, false);
    try coll.dictSet(vm, modules(vm), name, .ref(m));
    if (parent_end) |i| {
        if (try loaded(vm, missing[0..i])) |parent| if (isModule(vm, parent)) {
            try coll.dictSet(vm, object.moduleDict(vm, parent.asRef()), try text.intern(vm, missing[i + 1 ..]), .ref(m));
        };
    }
    return object.newTuple(vm, &.{ .ref(m), .ref(code_obj) });
}

/// `is_library(name)`: whether `name` is a library module built into the machine that no
/// module on the path replaces, which `_imp.is_builtin` reports.
pub fn isLibrary(vm: *Vm, a: natives.Args) Err!Value {
    assert(a.count() == 1);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("name must be str", .{});
    const name = text.slice(vm, a.at(0));
    // A C extension the build links loads when importlib's BuiltinImporter asks for it, so
    // `_imp.create_builtin` finds it in `sys.modules`, as CPython loads a built-in extension.
    if (capi.enabled and capi.isExtension(vm, name)) {
        _ = try capi.importExtension(vm, name);
        try listBuiltin(vm, a.at(0));
        return .true;
    }
    for (stand_ins) |n| if (std.mem.eql(u8, n, name)) return .false;
    inline for (library) |lib| if (std.mem.eql(u8, lib.name, name)) return .true;
    return .false;
}

/// Add the extension `name` to `sys.builtin_module_names` in order, which importlib's
/// BuiltinImporter checks, as CPython lists an extension its build links.
fn listBuiltin(vm: *Vm, name: Value) Err!void {
    const max_names = 1024;
    const sys_module = try loaded(vm, "sys") orelse return;
    const d = object.moduleDict(vm, sys_module.asRef());
    const key = try text.intern(vm, "builtin_module_names");
    const old = try coll.dictGet(vm, d, key) orelse return;
    if (!old.isRef() or vm.heap.kind(old.asRef()) != .tuple) return;
    const items = object.tupleItems(vm, old.asRef());
    if (items.len >= max_names) return;
    const wanted = text.slice(vm, name);
    var buf: [max_names]Value = undefined;
    var n: usize = 0;
    var placed = false;
    for (items) |item| {
        const here = if (text.isStr(vm, item)) text.slice(vm, item) else "";
        if (std.mem.eql(u8, here, wanted)) return;
        if (!placed and std.mem.lessThan(u8, wanted, here)) {
            buf[n] = name;
            n += 1;
            placed = true;
        }
        buf[n] = item;
        n += 1;
    }
    if (!placed) {
        buf[n] = name;
        n += 1;
    }
    assert(n == items.len + 1);
    // Nothing changes before the store, so a rerun after a collection builds it again.
    const fresh = try object.newTuple(vm, buf[0..n]);
    try coll.dictSet(vm, d, key, fresh);
}

/// `library_names()`: the names `is_library` accepts, sorted, for `sys.builtin_module_names`.
pub fn libraryNames(vm: *Vm, a: natives.Args) Err!Value {
    assert(a.count() == 0);
    var names: [library.len][]const u8 = undefined;
    var n: usize = 0;
    inline for (library) |lib| {
        const stand_in = for (stand_ins) |s| {
            if (std.mem.eql(u8, s, lib.name)) break true;
        } else false;
        if (!stand_in) {
            names[n] = lib.name;
            n += 1;
        }
    }
    std.mem.sort([]const u8, names[0..n], {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    assert(n <= library.len);
    return nameTuple(vm, names[0..n]);
}

/// `library_code(name)`: the code of a library module built into the machine, or None.
pub fn libraryCode(vm: *Vm, a: natives.Args) Err!Value {
    assert(a.count() == 1);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("name must be str", .{});
    const name = text.slice(vm, a.at(0));
    inline for (library) |lib| if (std.mem.eql(u8, lib.name, name)) {
        return .ref(try compileSource(vm, lib.source, lib.name, false));
    };
    return .none;
}

fn notFound(vm: *Vm, name: []const u8) Err {
    var buf: [600]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "No module named '{s}'", .{name}) catch "No module named";
    const s = try text.newStr(vm, msg);
    const e = try object.newException(vm, vm.class(.ModuleNotFoundError), &.{s});
    try object.setExcAttr(vm, e, vm.name(.name), try text.newStr(vm, name));
    return vm.throw(e);
}

/// A module's source and where it came from. A namespace package has no source, and
/// `portions` holds the list of its directories for `__path__`. A packed standard module
/// has no source until `unpack` decodes `stored`.
const Found = struct {
    source: []const u8,
    path: []const u8,
    package: bool,
    owned: bool,
    portions: Value = .none,
    stored: ?Packed = null,
};

/// Find a module's source: a library module, then a file along the search path, then a
/// packed standard module. A namespace package comes last, as CPython finds its standard
/// library on `sys.path` after the directories that hold only portions.
fn find(vm: *Vm, name: []const u8) Err!?Found {
    // A stand-in for a pure-Python standard module gives way to the real module on the path.
    const stand_in = for (stand_ins) |s| {
        if (std.mem.eql(u8, s, name)) break true;
    } else false;
    if (stand_in) if (try findOnPath(vm, name)) |found| return found;
    inline for (library) |lib| {
        if (std.mem.eql(u8, lib.name, name)) return .{ .source = lib.source, .path = "", .package = comptime isPackage(lib.name), .owned = false };
    }
    const found = try findOnPath(vm, name);
    if (found != null and found.?.portions == .none) return found;
    const p = packedModule(name) orelse return found;
    assert(p.data.len > 0);
    assert(p.data.len <= stdlib_blob.len);
    return .{ .source = "", .path = "", .package = p.package, .owned = false, .stored = p };
}

/// The pure-Python standard modules of CPython 3.15 that the library lacks, which
/// `tools/gen_stdlib.py` packs and documents. A module decodes only when a guest imports it.
const stdlib_blob = @embedFile("stdlib.bin");

/// A packed module: whether it is a package, its source's length and its LZMA1 stream.
/// `extra` follows the decoded source, for what the machine changes in the module.
const Packed = struct { package: bool, size: u32, data: []const u8, extra: []const u8 = "" };

/// The packed module `name`, or null. The records precede the streams, so the scan reads
/// every record to find where the streams start.
fn packedModule(name: []const u8) ?Packed {
    const blob = stdlib_blob;
    const count = std.mem.readInt(u32, blob[0..4], .little);
    var at: usize = 4;
    var offset: usize = 0;
    var match: ?Record = null;
    for (0..count) |_| {
        const len = blob[at];
        const key = blob[at + 1 ..][0..len];
        const record: Record = .{
            .package = blob[at + 1 + len] == 1,
            .size = std.mem.readInt(u32, blob[at + 2 + len ..][0..4], .little),
            .offset = offset,
            .len = std.mem.readInt(u32, blob[at + 6 + len ..][0..4], .little),
        };
        at += 10 + len;
        if (match == null and std.mem.eql(u8, key, name)) match = record;
        offset += record.len;
    }
    assert(at + offset == blob.len);
    const r = match orelse return null;
    assert(r.offset + r.len <= offset);
    return .{ .package = r.package, .size = r.size, .data = blob[at + r.offset ..][0..r.len], .extra = if (std.mem.eql(u8, name, "urllib.request")) @embedFile("urllib_https.py") else "" };
}

/// A record of `stdlib.bin`: the module's flags, its source's length, and where its stream
/// starts after the records and how long it is.
const Record = struct { package: bool, size: u32, offset: usize, len: u32 };

/// The source of packed module `p`, which the caller frees with `vm.gpa`.
fn unpack(vm: *Vm, p: Packed) Err![]const u8 {
    assert(p.data.len > 0);
    try vm.charge(p.size / 64 + 1);
    const out = vm.gpa.alloc(u8, p.size + p.extra.len) catch return vm.raiseMsg(.MemoryError, "");
    errdefer vm.gpa.free(out);
    var source: std.ArrayList(u8) = .initBuffer(out[0..p.size]);
    var d = unlzma.Decoder.init(vm.gpa, &source, .{
        .props = .{ .lc = 3, .lp = 0, .pb = 0 },
        .dict_size = std.math.maxInt(u32),
        .cap = p.size,
    }) catch return vm.raiseMsg(.MemoryError, "");
    defer d.deinit();
    _ = d.lzma1(p.data, p.size) catch return vm.raiseMsg(.ImportError, "corrupt packed module");
    assert(source.items.len == p.size);
    assert(source.items.ptr == out.ptr);
    @memcpy(out[p.size..], p.extra);
    return out;
}

/// `stdlib_kind(name)`: whether the standard module `name` is a package, or None when the
/// machine holds no such module, for the finder the prelude adds to `importlib` after the
/// path. It finds the packed modules and the library's stand-ins, which `importlib`'s
/// built-in finder skips.
pub fn stdlibKind(vm: *Vm, a: natives.Args) Err!Value {
    assert(a.count() == 1);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("name must be str", .{});
    const name = text.slice(vm, a.at(0));
    inline for (stand_ins) |n| {
        if (std.mem.eql(u8, n, name)) return .boolean(comptime isPackage(n));
    }
    const p = packedModule(name) orelse return .none;
    return .boolean(p.package);
}

/// `stdlib_code(name)`: the code of the standard module `name` that `stdlib_kind` finds.
pub fn stdlibCode(vm: *Vm, a: natives.Args) Err!Value {
    assert(a.count() == 1);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("name must be str", .{});
    var buf: [256]u8 = undefined;
    const held = text.slice(vm, a.at(0));
    if (held.len > buf.len) return .none;
    // The compile allocates on the heap, so the name compiles under a copy.
    @memcpy(buf[0..held.len], held);
    const name = buf[0..held.len];
    const stand_in = for (stand_ins) |n| {
        if (std.mem.eql(u8, n, name)) break true;
    } else false;
    if (stand_in) inline for (library) |lib| if (std.mem.eql(u8, lib.name, name)) {
        return .ref(try compileSource(vm, lib.source, name, false));
    };
    const p = packedModule(name) orelse return .none;
    const source = try unpack(vm, p);
    defer vm.gpa.free(source);
    return .ref(try compileSource(vm, source, name, false));
}

/// Whether the machine can import the top-level module `name`: `sys.modules` holds it, or
/// `find` finds it among the library modules or along `sys.path`.
pub fn importable(vm: *Vm, name: []const u8) Err!bool {
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '.') == null);
    if (try loaded(vm, name) != null) return true;
    if (capi.enabled and capi.isExtension(vm, name)) return true;
    const found = try find(vm, name) orelse return false;
    if (found.owned) vm.gpa.free(found.source);
    return true;
}

/// A statement list the scan of `imported` has yet to finish, and whether a `try` around it
/// catches a failed import.
const Unscanned = struct { stmts: []const *ast.Stmt, next: usize = 0, guarded: bool };

/// The top-level modules that the absolute import statements of `source` name at any depth,
/// in source order without repeats, in `arena`. An import inside a `try` whose handlers catch
/// ImportError stays out. A source that does not parse names none: its run reports the error.
pub fn imported(arena: Allocator, source: []const u8) error{OutOfMemory}![]const []const u8 {
    var p = parser.Parser.init(arena, source);
    p.begin() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    const tree = p.module() catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    var names: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList(Unscanned) = .empty;
    try stack.append(arena, .{ .stmts = tree.body, .guarded = false });
    // Each turn pops a finished list or consumes one statement, so the loop ends.
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.next == top.stmts.len) {
            _ = stack.pop();
            continue;
        }
        const s = top.stmts[top.next];
        top.next += 1;
        const guarded = top.guarded;
        switch (s.kind) {
            .import => |aliases| if (!guarded) for (aliases) |alias| {
                try addModule(arena, &names, alias.name);
            },
            .import_from => |from| if (!guarded and from.level == 0) if (from.module) |module| {
                try addModule(arena, &names, module);
            },
            else => try nested(arena, &stack, s, guarded),
        }
    }
    assert(stack.items.len == 0);
    assert(names.items.len <= source.len);
    return names.items;
}

/// Pushes the statement lists inside `s`, the last first, so the first list scans next.
fn nested(
    arena: Allocator,
    stack: *std.ArrayList(Unscanned),
    s: *const ast.Stmt,
    guarded: bool,
) error{OutOfMemory}!void {
    const before = stack.items.len;
    switch (s.kind) {
        .function => |f| try stack.append(arena, .{ .stmts = f.body, .guarded = guarded }),
        .class => |c| try stack.append(arena, .{ .stmts = c.body, .guarded = guarded }),
        .with => |w| try stack.append(arena, .{ .stmts = w.body, .guarded = guarded }),
        inline .@"if", .@"while", .@"for" => |b| {
            try stack.append(arena, .{ .stmts = b.else_body, .guarded = guarded });
            try stack.append(arena, .{ .stmts = b.body, .guarded = guarded });
        },
        .@"try" => |t| {
            try stack.append(arena, .{ .stmts = t.final, .guarded = guarded });
            try stack.append(arena, .{ .stmts = t.else_body, .guarded = guarded });
            var i = t.handlers.len;
            while (i > 0) : (i -= 1) {
                try stack.append(arena, .{ .stmts = t.handlers[i - 1].body, .guarded = guarded });
            }
            const catches = guarded or for (t.handlers) |h| {
                if (catchesImport(h)) break true;
            } else false;
            try stack.append(arena, .{ .stmts = t.body, .guarded = catches });
        },
        .match => |m| {
            var i = m.cases.len;
            while (i > 0) : (i -= 1) {
                try stack.append(arena, .{ .stmts = m.cases[i - 1].body, .guarded = guarded });
            }
        },
        else => {},
    }
    assert(stack.items.len >= before);
}

/// Whether the handler catches a failed import: a bare `except`, or one that names
/// ImportError, ModuleNotFoundError, Exception or BaseException, alone or in a tuple.
fn catchesImport(h: ast.Handler) bool {
    const caught = h.type orelse return true;
    const items: []const *ast.Expr = switch (caught.kind) {
        .tuple => |items| items,
        else => (&caught)[0..1],
    };
    const names = [_][]const u8{
        "ImportError", "ModuleNotFoundError", "Exception", "BaseException",
    };
    for (items) |item| {
        const name = switch (item.kind) {
            .name => |n| n,
            else => continue,
        };
        for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    }
    assert(items.len > 0 or caught.kind == .tuple);
    return false;
}

/// Appends the top-level module of the dotted `module` unless `names` holds it already.
fn addModule(
    arena: Allocator,
    names: *std.ArrayList([]const u8),
    module: []const u8,
) error{OutOfMemory}!void {
    assert(module.len > 0);
    const top = module[0 .. std.mem.indexOfScalar(u8, module, '.') orelse module.len];
    assert(top.len > 0);
    for (names.items) |name| if (std.mem.eql(u8, name, top)) return;
    try names.append(arena, top);
}

/// Whether the library module `name` is a package: another library module extends its name.
fn isPackage(comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    comptime assert(name.len > 0);
    for (library_names) |n| {
        if (n.len > name.len and n[name.len] == '.' and std.mem.startsWith(u8, n, name)) return true;
    }
    return false;
}

/// Library modules that stand in for CPython's pure-Python modules of the same name.
const stand_ins = [_][]const u8{ "collections", "collections.abc", "csv", "linecache", "token", "tokenize", "_py_warnings", "warnings", "hashlib", "heapq", "io", "os", "platform", "posixpath", "random", "string", "struct", "types", "json", "json.decoder", "json.encoder", "json.scanner", "re", "re._casefix", "re._compiler", "re._constants", "re._parser", "ctypes", "asyncio", "traceback", "weakref", "pydoc" };

fn findOnPath(vm: *Vm, name: []const u8) Err!?Found {
    const files = vm.files orelse return null;
    const parent_end = std.mem.lastIndexOfScalar(u8, name, '.');
    const leaf = if (parent_end) |i| name[i + 1 ..] else name;
    const dirs: []const Value = blk: {
        if (parent_end) |i| {
            const parent = try loaded(vm, name[0..i]) orelse return null;
            if (!isModule(vm, parent)) return null;
            const p = try coll.dictGet(vm, object.moduleDict(vm, parent.asRef()), vm.name(.__path__)) orelse return null;
            break :blk try fromItems(vm, p);
        }
        const p = try coll.dictGet(vm, vm.roots.sys, try text.intern(vm, "path")) orelse return null;
        break :blk try fromItems(vm, p);
    };
    var path_buf: [1024]u8 = undefined;
    for (dirs) |dir_v| {
        if (!text.isStr(vm, dir_v)) continue;
        const dir = text.slice(vm, dir_v);
        const candidates = [_]struct { fmt: []const u8, package: bool }{
            .{ .fmt = "{s}/{s}/__init__.py", .package = true },
            .{ .fmt = "{s}/{s}.py", .package = false },
        };
        for (candidates) |cand| {
            const rel = (if (cand.package)
                std.fmt.bufPrint(&path_buf, "{s}/{s}/__init__.py", .{ dir, leaf })
            else
                std.fmt.bufPrint(&path_buf, "{s}/{s}.py", .{ dir, leaf })) catch continue;
            const path = try absolutePath(vm, rel);
            var out: std.ArrayList(u8) = .empty;
            files.read(files.context, path, &out, vm.gpa) catch |err| {
                out.deinit(vm.gpa);
                switch (err) {
                    error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
                    else => continue,
                }
            };
            const source = out.toOwnedSlice(vm.gpa) catch return vm.raiseMsg(.MemoryError, "");
            // The path lives in the scratch buffer, so the module records it as a string now.
            return .{ .source = source, .path = path, .package = cand.package, .owned = true };
        }
    }
    return namespacePackage(vm, files, dirs, leaf);
}

/// A namespace package: the directories named `leaf` along `dirs` when no module or regular
/// package of that name was found, as PEP 420 describes.
fn namespacePackage(vm: *Vm, files: vm_mod.Files, dirs: []const Value, leaf: []const u8) Err!?Found {
    var portions: [16]Value = undefined;
    var n: u32 = 0;
    var path_buf: [1024]u8 = undefined;
    for (dirs) |dir_v| {
        if (n == portions.len) break;
        if (!text.isStr(vm, dir_v)) continue;
        const rel = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ text.slice(vm, dir_v), leaf }) catch continue;
        const path = try absolutePath(vm, rel);
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| vm.gpa.free(name);
            names.deinit(vm.gpa);
        }
        files.list(files.context, path, &names, vm.gpa) catch |err| switch (err) {
            error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
            else => continue,
        };
        portions[n] = try text.newStr(vm, path);
        n += 1;
    }
    assert(n <= portions.len);
    if (n == 0) return null;
    return .{ .source = "", .path = "", .package = true, .owned = false, .portions = try coll.newList(vm, portions[0..n]) };
}

/// A path made absolute against the machine's working directory, in a buffer the machine owns.
fn absolutePath(vm: *Vm, path: []const u8) Err![]const u8 {
    const buf = &vm.path_buf;
    if (path.len > 0 and path[0] == '/') {
        if (path.len > buf.len) return vm.raiseMsg(.OSError, "path too long");
        @memcpy(buf[0..path.len], path);
        return buf[0..path.len];
    }
    var stripped = path;
    while (std.mem.startsWith(u8, stripped, "./")) stripped = stripped[2..];
    const cwd = vm.cwd;
    const sep: usize = if (cwd.len > 0 and cwd[cwd.len - 1] == '/') 0 else 1;
    const total = cwd.len + sep + stripped.len;
    if (total > buf.len) return vm.raiseMsg(.OSError, "path too long");
    @memcpy(buf[0..cwd.len], cwd);
    if (sep == 1) buf[cwd.len] = '/';
    @memcpy(buf[cwd.len + sep .. total], stripped);
    return buf[0..total];
}

/// `import_from`: the module's own entry or the submodule `sys.modules` holds under the full
/// name, and otherwise the prelude's lookup, which names the likely cause when it fails.
pub fn importFrom(vm: *Vm, module: Value, name: Value) Err!Outcome {
    if (!isModule(vm, module)) {
        if (try vm.isLazyImport(module)) return vm.preludeCall("_lazy_from", &.{ module, name });
        return vm.preludeCall("_import_from", &.{ module, name });
    }
    const d = object.moduleDict(vm, module.asRef());
    if (try coll.dictGet(vm, d, name)) |v| {
        if (try vm.isLazyImport(v)) return vm.preludeCall("_lazy_reify_attr", &.{ .ref(d), name, v });
        return .{ .value = v };
    }
    const mname = try coll.dictGet(vm, d, vm.name(.__name__)) orelse Value.none;
    if (text.isStr(vm, mname)) {
        var buf: [512]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}.{s}", .{ text.slice(vm, mname), text.slice(vm, name) }) catch "";
        if (full.len > 0) if (try loaded(vm, full)) |v| return .{ .value = v };
    }
    return vm.preludeCall("_import_from", &.{ module, name });
}

/// `from m import *`: the names `__all__` lists, or every public name.
pub fn importStar(vm: *Vm, ns: u32, module: Value) Err!Outcome {
    if (!isModule(vm, module)) return vm.preludeCall("_import_star", &.{ .ref(ns), module });
    const d = object.moduleDict(vm, module.asRef());
    // An `__all__` or a module `__getattr__` that may supply one decides the names.
    if (try coll.dictGet(vm, d, vm.name(.__all__)) != null or try coll.dictGet(vm, d, vm.name(.__getattr__)) != null) {
        return vm.preludeCall("_import_star", &.{ .ref(ns), module });
    }
    var it = coll.DictIter.init(vm, d);
    while (it.next(vm)) |entry| {
        // A key that is no string raises the prelude's TypeError, as CPython's import_all_from.
        if (!text.isStr(vm, entry.key)) return vm.preludeCall("_import_star", &.{ .ref(ns), module });
        const k = text.slice(vm, entry.key);
        if (k.len > 0 and k[0] == '_') continue;
        try coll.dictSet(vm, ns, entry.key, entry.value);
    }
    return .none;
}
