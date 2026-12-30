//! The natives behind `lib/_ast.py`: `ast_parse` returns the wire program (`astwire.zig`) of
//! a source's tree, and `ast_compile` compiles the program `_ast` serializes from a tree of
//! node objects. Both run on a scratch arena, and a collection retries them from the start.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const coll = @import("coll.zig");
const imports = @import("imports.zig");
const compiler = @import("compiler.zig");
const wire = @import("astwire.zig");
const astencode = @import("astencode.zig");
const astdecode = @import("astdecode.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "ast_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("ast_wire", astWire),
    native("ast_parse", astParse),
    native("ast_compile", astCompile),
};

/// `ast_wire()`: the name and field count of each node class, in the order a program
/// numbers them.
fn astWire(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "ast_wire", 0, 0);
    const names = @typeInfo(wire.Cls).@"enum".field_names;
    var pairs: [names.len * 2]Value = undefined;
    inline for (names, 0..) |n, i| {
        pairs[2 * i] = try text.intern(vm, n);
        pairs[2 * i + 1] = Value.small(wire.fieldCount(@field(wire.Cls, n))).?;
    }
    assert(pairs.len == 2 * names.len);
    return object.newTuple(vm, &pairs);
}

/// The text of a source argument: a str, or bytes and bytearray as UTF-8.
fn sourceText(vm: *Vm, src: Value) ?[]const u8 {
    if (text.isStr(vm, src)) return text.slice(vm, src);
    if (!src.isRef()) return null;
    const kind = vm.heap.kind(src.asRef());
    if (kind == .bytes or kind == .bytearray) return seq.bytesOf(vm, src);
    return null;
}

/// `ast_parse(source, filename, mode)`: the program of the tree `ast.parse` returns.
fn astParse(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "ast_parse", 3, 3);
    const source = sourceText(vm, a.at(0)) orelse
        return vm.typeError("compile() arg 1 must be a string, bytes or AST object", .{});
    if (!text.isStr(vm, a.at(1))) return vm.typeError("ast_parse() filename must be str", .{});
    if (!text.isStr(vm, a.at(2))) return vm.typeError("ast_parse() mode must be str", .{});
    const filename = text.slice(vm, a.at(1));
    const mode = std.meta.stringToEnum(compiler.AstMode, text.slice(vm, a.at(2))) orelse
        return vm.raiseMsg(.ValueError, "compile() mode must be 'exec', 'eval', 'single' " ++
            "or 'func_type'");
    if (std.mem.indexOfScalar(u8, source, 0) != null) {
        return vm.raiseMsg(.SyntaxError, "source code string cannot contain null bytes");
    }
    try imports.chargeSource(vm, source.len);
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    var failure: compiler.Failure = .{};
    const gpa = arena.allocator();
    const root = compiler.parseForAst(gpa, source, mode, &failure) catch |err| switch (err) {
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
        error.SyntaxError, error.IndentationError => {
            return imports.syntaxError(vm, source, filename, failure);
        },
    };
    const items = astencode.encode(gpa, root) catch return vm.raiseMsg(.MemoryError, "");
    return program(vm, items);
}

/// Builds the Python list of a program from `items`, which hold it backwards.
fn program(vm: *Vm, items: []const wire.Item) Err!Value {
    var count: usize = 0;
    for (items) |item| count += switch (item) {
        .node => |n| if (n.cls.located()) @as(usize, 5) else 1,
        .list => 2,
        .value => |v| if (v == .int or v == .digits or v == .ident) @as(usize, 2) else 1,
    };
    const out = vm.gpa.alloc(Value, count) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.free(out);
    var i: usize = 0;
    var k = items.len;
    // Each pass writes one item, so the loop ends after `items.len` passes.
    while (k > 0) {
        k -= 1;
        switch (items[k]) {
            .node => |n| {
                out[i] = Value.small(@backingInt(n.cls)).?;
                i += 1;
                if (n.cls.located()) {
                    const loc = n.loc.?;
                    for ([_]u32{ loc.line, loc.col, loc.end_line, loc.end_col }) |x| {
                        out[i] = Value.small(x).?;
                        i += 1;
                    }
                }
            },
            .list => |len| {
                out[i] = Value.small(wire.op_list).?;
                out[i + 1] = Value.small(len).?;
                i += 2;
            },
            .value => |v| i = try putValue(vm, out, i, v),
        }
    }
    assert(i == count);
    return coll.newList(vm, out);
}

/// Writes the program entries of `v` at `i` and returns the index after them.
fn putValue(vm: *Vm, out: []Value, i: usize, v: wire.Value) Err!usize {
    assert(i < out.len);
    out[i] = switch (v) {
        .none => .none,
        .true => .true,
        .false => .false,
        .ellipsis => .ellipsis,
        .int => |n| {
            out[i] = Value.small(wire.op_int).?;
            out[i + 1] = try num.fromI64(vm, n);
            return i + 2;
        },
        .digits => |d| {
            out[i] = Value.small(wire.op_int).?;
            out[i + 1] = (try num.parseInt(vm, d, 0)) orelse
                return vm.raiseMsg(.SyntaxError, "invalid integer literal");
            return i + 2;
        },
        .float => |f| .float(f),
        .imag => |f| try ops.newComplex(vm, 0, f),
        .complex => |c| try ops.newComplex(vm, c.real, c.imag),
        .str => |s| try text.newStr(vm, s),
        .ident => |s| {
            out[i] = Value.small(wire.op_ident).?;
            out[i + 1] = try text.newStr(vm, s);
            return i + 2;
        },
        .bytes => |b| try seq.newBytes(vm, b),
    };
    return i + 1;
}

/// `ast_compile(program, filename, mode)`: compiles the program `_ast` serialized.
fn astCompile(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "ast_compile", 3, 3);
    const prog = a.at(0);
    if (!prog.isRef() or vm.heap.kind(prog.asRef()) != .list) {
        return vm.typeError("ast_compile() needs a list", .{});
    }
    if (!text.isStr(vm, a.at(1))) return vm.typeError("ast_compile() filename must be str", .{});
    const filename = text.slice(vm, a.at(1));
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const items = coll.listItems(vm, prog.asRef());
    const root = astdecode.decode(vm, gpa, items) catch |err| switch (err) {
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
        error.Malformed => return vm.raiseMsg(.SystemError, "malformed AST program"),
    };
    var failure: compiler.Failure = .{};
    const unit = compiler.compileRoot(gpa, root, &failure) catch |err| switch (err) {
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
        error.SyntaxError, error.IndentationError => {
            return imports.syntaxError(vm, "", filename, failure);
        },
    };
    const fname = try text.newStr(vm, filename);
    return .ref(try imports.materialize(vm, unit, fname, 0));
}
