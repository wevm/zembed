//! Builds the machine's starting state: every builtin class with its name, bases and method
//! resolution order, the interned names, the natives of `natives.all` installed on their
//! owners, the `builtins`, `sys` and `_native` modules, and the prelude, which defines the
//! rest of the builtins in Python.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const natives = @import("natives.zig");
const call_mod = @import("call.zig");
const imports = @import("imports.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Kind = heap_mod.Kind;
const Err = vm_mod.Err;
const Cls = vm_mod.Cls;
const K = vm_mod.K;
const F = vm_mod.F;

/// The prelude's source, compiled at init.
pub const prelude_source = @embedFile("prelude.py");

const Spec = struct {
    name: []const u8,
    bases: []const Cls = &.{.object},
    kind: Kind = .instance,
    /// Subclasses are refused, as CPython refuses them for `bool` and `function`.
    final: bool = true,
    /// The class is a name in the builtins module.
    public: bool = false,
};

fn spec(c: Cls) Spec {
    return switch (c) {
        .object => .{ .name = "object", .bases = &.{}, .final = false, .public = true },
        .type => .{ .name = "type", .kind = .class, .final = false, .public = true },
        .int => .{ .name = "int", .kind = .boxed, .final = false, .public = true },
        .bool => .{ .name = "bool", .bases = &.{.int}, .kind = .boxed, .public = true },
        .float => .{ .name = "float", .kind = .boxed, .final = false, .public = true },
        .complex => .{ .name = "complex", .kind = .complex, .final = false, .public = true },
        .str => .{ .name = "str", .kind = .boxed, .final = false, .public = true },
        .bytes => .{ .name = "bytes", .kind = .boxed, .final = false, .public = true },
        .bytearray => .{ .name = "bytearray", .kind = .bytearray, .final = false, .public = true },
        .list => .{ .name = "list", .kind = .list, .final = false, .public = true },
        .tuple => .{ .name = "tuple", .kind = .tuple, .final = false, .public = true },
        .dict => .{ .name = "dict", .kind = .dict, .final = false, .public = true },
        .set => .{ .name = "set", .kind = .set, .final = false, .public = true },
        .frozenset => .{ .name = "frozenset", .kind = .frozenset, .final = false, .public = true },
        .none_type => .{ .name = "NoneType" },
        .not_implemented_type => .{ .name = "NotImplementedType" },
        .ellipsis => .{ .name = "ellipsis" },
        .function => .{ .name = "function", .kind = .function },
        .builtin_function => .{ .name = "builtin_function_or_method", .kind = .native },
        .method => .{ .name = "method", .kind = .method },
        .module => .{ .name = "module", .kind = .module, .final = false },
        .code => .{ .name = "code", .kind = .code },
        .cell => .{ .name = "cell", .kind = .cell },
        .frame => .{ .name = "frame", .kind = .frame },
        .generator => .{ .name = "generator", .kind = .generator },
        .coroutine => .{ .name = "coroutine", .kind = .generator },
        .async_generator => .{ .name = "async_generator", .kind = .generator },
        .async_gen_wrapped => .{ .name = "async_generator_wrapped_value", .bases = &.{.tuple}, .kind = .tuple },
        .range => .{ .name = "range", .kind = .range, .public = true },
        .slice => .{ .name = "slice", .kind = .slice, .public = true },
        .property => .{ .name = "property", .kind = .property, .final = false, .public = true },
        .staticmethod => .{ .name = "staticmethod", .kind = .staticmethod, .final = false, .public = true },
        .classmethod => .{ .name = "classmethod", .kind = .classmethod, .final = false, .public = true },
        .super => .{ .name = "super", .kind = .super, .final = false, .public = true },
        .iterator => .{ .name = "iterator", .kind = .iterator },
        .dict_keys => .{ .name = "dict_keys", .kind = .view },
        .dict_values => .{ .name = "dict_values", .kind = .view },
        .dict_items => .{ .name = "dict_items", .kind = .view },
        .traceback => .{ .name = "traceback", .kind = .tuple },
        .memoryview => .{ .name = "memoryview", .kind = .memoryview, .public = true },
        .list_iterator => .{ .name = "list_iterator", .kind = .iterator },
        .tuple_iterator => .{ .name = "tuple_iterator", .kind = .iterator },
        .str_iterator => .{ .name = "str_ascii_iterator", .kind = .iterator },
        .bytes_iterator => .{ .name = "bytes_iterator", .kind = .iterator },
        .range_iterator => .{ .name = "range_iterator", .kind = .iterator },
        .dict_keyiterator => .{ .name = "dict_keyiterator", .kind = .iterator },
        .dict_valueiterator => .{ .name = "dict_valueiterator", .kind = .iterator },
        .dict_itemiterator => .{ .name = "dict_itemiterator", .kind = .iterator },
        .set_iterator => .{ .name = "set_iterator", .kind = .iterator },
        .list_reverseiterator => .{ .name = "list_reverseiterator", .kind = .iterator },
        .enumerate => .{ .name = "enumerate", .kind = .iterator, .final = false, .public = true },
        .method_descriptor => .{ .name = "method_descriptor", .kind = .native },
        .member_descriptor => .{ .name = "member_descriptor" },
        .getset_descriptor => .{ .name = "getset_descriptor", .kind = .property },
        else => exceptionSpec(c),
    };
}

fn exceptionSpec(c: Cls) Spec {
    const base: []const Cls = switch (c) {
        .BaseException => &.{.object},
        .BaseExceptionGroup, .GeneratorExit, .KeyboardInterrupt, .SystemExit, .Exception => &.{.BaseException},
        .FloatingPointError, .OverflowError, .ZeroDivisionError => &.{.ArithmeticError},
        .ExceptionGroup => &.{ .BaseExceptionGroup, .Exception },
        .ModuleNotFoundError, .ImportCycleError => &.{.ImportError},
        .IndexError, .KeyError => &.{.LookupError},
        .UnboundLocalError => &.{.NameError},
        .FileExistsError, .FileNotFoundError, .IsADirectoryError, .NotADirectoryError, .PermissionError, .TimeoutError => &.{.OSError},
        .BlockingIOError, .ChildProcessError, .InterruptedError, .ProcessLookupError, .ConnectionError => &.{.OSError},
        .BrokenPipeError, .ConnectionAbortedError, .ConnectionRefusedError, .ConnectionResetError => &.{.ConnectionError},
        ._IncompleteInputError => &.{.SyntaxError},
        .NotImplementedError, .RecursionError, .PythonFinalizationError => &.{.RuntimeError},
        .IndentationError => &.{.SyntaxError},
        .TabError => &.{.IndentationError},
        .UnicodeError => &.{.ValueError},
        .UnicodeDecodeError, .UnicodeEncodeError, .UnicodeTranslateError => &.{.UnicodeError},
        .BytesWarning, .DeprecationWarning, .EncodingWarning, .FutureWarning, .ImportWarning, .PendingDeprecationWarning, .ResourceWarning, .RuntimeWarning, .SyntaxWarning, .UnicodeWarning, .UserWarning => &.{.Warning},
        else => &.{.Exception},
    };
    return .{ .name = @tagName(c), .bases = base, .kind = .exception, .final = false, .public = true };
}

comptime {
    // Every base precedes its subclasses, so each class's MRO builds from finished ones.
    for (std.enums.values(Cls)) |c| {
        for (spec(c).bases) |b| assert(@backingInt(b) < @backingInt(c));
    }
}

/// Build the classes, names, natives and modules. The prelude runs separately (`loadPrelude`).
pub fn init(vm: *Vm) Err!void {
    // Class cells first: strings and dicts need their classes to exist.
    for (0..vm_mod.class_count) |i| {
        vm.roots.classes[i] = try vm.heap.allocValues(.class, 0, K.count, .none);
    }
    const type_cls = vm.class(.type);
    for (vm.roots.classes) |c| vm.heap.header(c).cls = type_cls;
    // Hashing and lookups read layouts, so they precede the first string.
    for (std.enums.values(Cls)) |c| vm.heap.field(vm.class(c), K.layout).* = Value.small(layoutOf(spec(c))).?;
    vm.roots.interned = (try coll.newDict(vm, 64)).asRef();
    vm.roots.empty_str = try vm.heap.newStr(vm.class(.str), "", 0);
    for (0..128) |i| {
        const b = [1]u8{@intCast(i)};
        vm.roots.chars[i] = try vm.heap.newStr(vm.class(.str), &b, 1);
    }
    vm.roots.empty_tuple = (try object.newTuple(vm, &.{})).asRef();
    for (std.enums.values(vm_mod.Name), 0..) |n, i| {
        vm.roots.names[i] = (try text.intern(vm, @tagName(n))).asRef();
    }
    const builtins_name = try text.intern(vm, "builtins");
    for (std.enums.values(Cls)) |c| try fillClass(vm, c, builtins_name);
    vm.roots.builtins = (try coll.newDict(vm, 256)).asRef();
    vm.roots.sys = (try coll.newDict(vm, 64)).asRef();
    vm.roots.prelude = (try coll.newDict(vm, 512)).asRef();
    vm.roots.modules = (try coll.newDict(vm, 32)).asRef();
    const native_dict = (try coll.newDict(vm, 128)).asRef();
    try installNatives(vm, native_dict);
    for (std.enums.values(Cls)) |c| if (spec(c).public) {
        try coll.dictSet(vm, vm.roots.builtins, vm.heap.field(vm.class(c), K.name).*, .ref(vm.class(c)));
    };
    const b = try newModule(vm, "builtins", vm.roots.builtins);
    const sys = try newModule(vm, "sys", vm.roots.sys);
    const native = try newModule(vm, "_native", native_dict);
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "None"), .none);
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "Ellipsis"), .ellipsis);
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "NotImplemented"), .not_implemented);
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "True"), .true);
    try coll.dictSet(vm, vm.roots.builtins, try text.intern(vm, "False"), .false);
    try coll.dictSet(vm, vm.roots.builtins, vm.name(.__debug__), .true);
    try coll.dictSet(vm, vm.roots.sys, try text.intern(vm, "modules"), .ref(vm.roots.modules));
    try coll.dictSet(vm, native_dict, builtins_name, b);
    try coll.dictSet(vm, native_dict, try text.intern(vm, "sys"), sys);
    // Only library modules import `_native` (`imports.zig`), so `sys.modules` leaves it out.
    vm.roots.native = native;
    _ = try coll.dictDelete(vm, vm.roots.modules, try text.intern(vm, "_native"));
    try coll.dictSet(vm, vm.roots.prelude, vm.name(.__name__), builtins_name);
    try coll.dictSet(vm, vm.roots.prelude, vm.name(.__builtins__), b);
    try coll.dictSet(vm, vm.roots.prelude, try text.intern(vm, "_native"), native);
    const msg = try text.newStr(vm, "");
    _ = msg;
    vm.roots.memory_error = try object.newException(vm, vm.class(.MemoryError), &.{});
    const rec = try text.newStr(vm, "maximum recursion depth exceeded");
    vm.roots.recursion_error = try object.newException(vm, vm.class(.RecursionError), &.{rec});
}

fn fillClass(vm: *Vm, c: Cls, module: Value) Err!void {
    const s = spec(c);
    const cls = vm.class(c);
    const name = try text.intern(vm, s.name);
    var bases: [2]Value = undefined;
    for (s.bases, 0..) |base, i| bases[i] = .ref(vm.class(base));
    const bases_tuple = try object.newTuple(vm, bases[0..s.bases.len]);
    const d = try coll.newDict(vm, 8);
    const layout = layoutOf(s);
    const mro = if (s.bases.len == 0) try object.newTuple(vm, &.{.ref(cls)}) else try object.computeMro(vm, cls, bases[0..s.bases.len]);
    const v = vm.heap.values(cls);
    v[K.name] = name;
    v[K.qualname] = name;
    v[K.bases] = bases_tuple;
    v[K.dict] = d;
    vm.heap.header(d.asRef()).flags |= heap_mod.class_dict;
    v[K.layout] = Value.small(layout).?;
    v[K.module] = module;
    v[K.mro] = mro;
    // `__module__` stays out of the dict, as in CPython, so instances do not see it.
    try coll.dictSet(vm, d.asRef(), vm.name(.__doc__), .none);
}

fn layoutOf(s: Spec) i64 {
    var layout: i64 = @as(i64, @backingInt(s.kind)) | vm_mod.builtin_class;
    if (s.final) layout |= vm_mod.final_class;
    // Exceptions and modules keep instance dicts, and sets accept weak references, so a
    // subclass's `__slots__` may not name them again.
    switch (s.kind) {
        .exception, .module => layout |= vm_mod.instance_dict,
        .set, .frozenset => layout |= vm_mod.weakrefable,
        else => {},
    }
    return layout;
}

fn newModule(vm: *Vm, name: []const u8, d: u32) Err!Value {
    const m = try vm.heap.allocValues(.module, vm.class(.module), 1, .none);
    vm.heap.field(m, 0).* = .ref(d);
    const n = try text.intern(vm, name);
    try coll.dictSet(vm, d, vm.name(.__name__), n);
    try coll.dictSet(vm, d, vm.name(.__doc__), .none);
    try coll.dictSet(vm, d, vm.name(.__package__), try text.intern(vm, ""));
    try coll.dictSet(vm, d, vm.name(.__spec__), .none);
    try coll.dictSet(vm, d, vm.name(.__loader__), .none);
    try coll.dictSet(vm, vm.roots.modules, n, .ref(m));
    return .ref(m);
}

fn nativeCell(vm: *Vm, index: usize, name: Value) Err!Value {
    const e = natives.all[index];
    // A method of the `_native` module binds as a class's method does, so a library class can
    // take it as an attribute.
    const cls: Cls = if (e.kind == .method) .method_descriptor else .builtin_function;
    const n = try vm.heap.allocValues(.native, vm.class(cls), 3, .none);
    vm.heap.field(n, 0).* = Value.small(index).?;
    vm.heap.field(n, 1).* = .empty;
    vm.heap.field(n, 2).* = name;
    return .ref(n);
}

fn installNatives(vm: *Vm, native_dict: u32) Err!void {
    for (natives.all, 0..) |e, i| {
        const name = try text.intern(vm, e.name);
        const cell = try nativeCell(vm, i, name);
        const d: u32 = switch (e.owner) {
            .builtins => vm.roots.builtins,
            .sys => vm.roots.sys,
            .native => native_dict,
            .class => |c| vm.heap.field(vm.class(c), K.dict).asRef(),
        };
        const value: Value = switch (e.kind) {
            .method, .function => cell,
            .static, .classmethod => blk: {
                const k: Kind = if (e.kind == .static) .staticmethod else .classmethod;
                const cls: Cls = if (e.kind == .static) .staticmethod else .classmethod;
                const w = try vm.heap.allocValues(k, vm.class(cls), 2, .none);
                vm.heap.field(w, 0).* = cell;
                break :blk .ref(w);
            },
            .property => blk: {
                // A native attribute of a class is a getset descriptor that names its class
                // in the doc slot, which its `__doc__` hides.
                const p = try vm.heap.allocValues(.property, vm.class(.getset_descriptor), 5, .none);
                vm.heap.field(p, 0).* = cell;
                vm.heap.field(p, 4).* = name;
                if (e.owner == .class) vm.heap.field(p, 3).* = .ref(vm.class(e.owner.class));
                break :blk .ref(p);
            },
            .setter => {
                // The getter entry precedes its setter, so the property exists.
                const p = (try coll.dictGet(vm, d, name)).?;
                assert(vm.heap.kind(p.asRef()) == .property);
                vm.heap.field(p.asRef(), 1).* = cell;
                continue;
            },
            .deleter => {
                // The getter entry precedes its deleter, so the property exists.
                const p = (try coll.dictGet(vm, d, name)).?;
                assert(vm.heap.kind(p.asRef()) == .property);
                vm.heap.field(p.asRef(), 2).* = cell;
                continue;
            },
        };
        try coll.dictSet(vm, d, name, value);
    }
}

/// Run the prelude to completion. It defines the Python half of the builtins.
pub fn loadPrelude(vm: *Vm) Err!void {
    const unit = try imports.compileSource(vm, prelude_source, "<prelude>", false);
    const frame = try call_mod.moduleFrame(vm, unit, vm.roots.prelude);
    vm.roots.frame = 0;
    vm.enter(frame, .top, 0);
    vm.heap.field(frame, F.back).* = .none;
}

/// The `__main__` module, registered in `sys.modules`.
pub fn mainModule(vm: *Vm, filename: []const u8) Err!Value {
    const d = (try coll.newDict(vm, 16)).asRef();
    const m = try newModule(vm, "__main__", d);
    try coll.dictSet(vm, d, vm.name(.__package__), .none);
    try coll.dictSet(vm, d, vm.name(.__builtins__), (try coll.dictGet(vm, vm.roots.modules, try text.intern(vm, "builtins"))).?);
    if (filename.len > 0 and filename[0] != '<') try coll.dictSet(vm, d, vm.name(.__file__), try text.newStr(vm, filename));
    return m;
}
