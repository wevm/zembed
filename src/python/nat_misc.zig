//! Natives of exceptions, functions, methods, generators, descriptors, modules, cells, code
//! and frame objects, and the singletons `None`, `NotImplemented` and `Ellipsis`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const nat_core = @import("nat_core.zig");
const object = @import("object.zig");
const call_mod = @import("call.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Cls = vm_mod.Cls;
const EX = object.EX;
const Fn = vm_mod.Fn;
const F = vm_mod.F;
const C = vm_mod.C;
const G = call_mod.G;

fn m(comptime cls: Cls, comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = cls }, .name = name, .func = f };
}

fn prop(comptime cls: Cls, comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = cls }, .name = name, .func = f, .kind = .property };
}

fn setter(comptime cls: Cls, comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = cls }, .name = name, .func = f, .kind = .setter };
}

/// A setter that stores its value in a field of the receiver's cell.
fn fieldSetter(comptime kind: heap_mod.Kind, comptime field: u32) natives.Fn {
    return struct {
        fn set(vm: *Vm, a: Args) Err!Value {
            const o = a.at(0);
            if (!isKind(vm, o, kind)) return vm.typeError("descriptor applied to the wrong type", .{});
            vm.heap.field(o.asRef(), field).* = a.at(1);
            return .none;
        }
    }.set;
}

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    .{ .owner = .{ .class = .BaseException }, .name = "__new__", .func = excNew, .kind = .static },
    m(.BaseException, "__init__", excInit),
    m(.BaseException, "__str__", excStr),
    m(.BaseException, "with_traceback", excWithTraceback),
    prop(.BaseException, "args", excArgs),
    prop(.BaseException, "__traceback__", excTraceback),
    prop(.BaseException, "__cause__", excCause),
    prop(.BaseException, "__context__", excContext),
    prop(.BaseException, "__suppress_context__", excSuppress),
    setter(.BaseException, "args", excSetArgs),
    setter(.BaseException, "__traceback__", fieldSetter(.exception, EX.traceback)),
    setter(.BaseException, "__cause__", excSetCause),
    setter(.BaseException, "__context__", fieldSetter(.exception, EX.context)),
    setter(.BaseException, "__suppress_context__", fieldSetter(.exception, EX.suppress)),
    m(.KeyError, "__str__", keyErrorStr),
    prop(.StopIteration, "value", stopValue),
    prop(.SystemExit, "code", exitCode),
    m(.function, "__get__", functionGet),
    m(.function, "__repr__", functionRepr),
    prop(.function, "__name__", functionName),
    prop(.function, "__qualname__", functionQualname),
    prop(.function, "__defaults__", functionDefaults),
    prop(.function, "__kwdefaults__", functionKwdefaults),
    prop(.function, "__code__", functionCode),
    prop(.function, "__globals__", functionGlobals),
    prop(.function, "__closure__", functionClosure),
    prop(.function, "__module__", functionModule),
    prop(.function, "__doc__", functionDoc),
    prop(.function, "__dict__", functionDict),
    prop(.function, "__annotations__", functionAnnotations),
    setter(.function, "__name__", fieldSetter(.function, Fn.name)),
    setter(.function, "__qualname__", fieldSetter(.function, Fn.qualname)),
    setter(.function, "__defaults__", fieldSetter(.function, Fn.defaults)),
    setter(.function, "__kwdefaults__", fieldSetter(.function, Fn.kwdefaults)),
    setter(.function, "__code__", fieldSetter(.function, Fn.code_)),
    setter(.function, "__module__", fieldSetter(.function, Fn.module)),
    setter(.function, "__doc__", fieldSetter(.function, Fn.doc)),
    setter(.function, "__dict__", fieldSetter(.function, Fn.dict)),
    setter(.function, "__annotations__", fieldSetter(.function, Fn.annotations)),
    m(.method, "__repr__", methodRepr),
    m(.method, "__eq__", methodEq),
    m(.method, "__hash__", methodHash),
    prop(.method, "__func__", methodFunc),
    prop(.method, "__self__", methodSelf),
    prop(.method, "__name__", methodName),
    prop(.method, "__qualname__", methodQualname),
    prop(.method, "__doc__", methodDoc),
    m(.builtin_function, "__repr__", builtinRepr),
    prop(.builtin_function, "__name__", builtinName),
    prop(.builtin_function, "__qualname__", builtinName),
    prop(.builtin_function, "__self__", builtinSelf),
    m(.method_descriptor, "__repr__", descriptorRepr),
    prop(.method_descriptor, "__name__", builtinName),
    prop(.method_descriptor, "__qualname__", descriptorQualname),
    prop(.method_descriptor, "__objclass__", descriptorObjclass),
    m(.generator, "send", genSend),
    m(.generator, "throw", genThrow),
    m(.generator, "__next__", genNext),
    m(.generator, "__iter__", genIter),
    m(.generator, "__repr__", genRepr),
    prop(.generator, "__name__", genName),
    prop(.generator, "__qualname__", genQualname),
    prop(.generator, "gi_running", genRunning),
    prop(.generator, "gi_frame", genFrame),
    prop(.generator, "gi_code", genCode),
    m(.coroutine, "send", genSend),
    m(.coroutine, "throw", genThrow),
    m(.coroutine, "__repr__", genRepr),
    prop(.coroutine, "__name__", genName),
    prop(.coroutine, "__qualname__", genQualname),
    prop(.coroutine, "cr_running", genRunning),
    prop(.coroutine, "cr_frame", genFrame),
    prop(.coroutine, "cr_code", genCode),
    m(.async_generator, "__repr__", genRepr),
    prop(.async_generator, "__name__", genName),
    prop(.async_generator, "__qualname__", genQualname),
    .{ .owner = .{ .class = .property }, .name = "__new__", .func = propertyNew, .kind = .static },
    m(.property, "__init__", propertyInit),
    m(.property, "__get__", propertyGet),
    m(.property, "__set__", propertySet),
    m(.property, "__delete__", propertyDelete),
    m(.property, "getter", propertyGetter),
    m(.property, "setter", propertySetter),
    m(.property, "deleter", propertyDeleter),
    prop(.property, "fget", propertyFget),
    prop(.property, "fset", propertyFset),
    prop(.property, "fdel", propertyFdel),
    prop(.property, "__doc__", propertyDoc),
    prop(.property, "__isabstractmethod__", propertyAbstract),
    .{ .owner = .{ .class = .staticmethod }, .name = "__new__", .func = staticNew, .kind = .static },
    m(.staticmethod, "__init__", noop),
    m(.staticmethod, "__get__", staticGet),
    prop(.staticmethod, "__func__", wrappedFunc),
    prop(.staticmethod, "__wrapped__", wrappedFunc),
    prop(.staticmethod, "__isabstractmethod__", wrappedAbstract),
    .{ .owner = .{ .class = .classmethod }, .name = "__new__", .func = classmethodNew, .kind = .static },
    m(.classmethod, "__init__", noop),
    m(.classmethod, "__get__", classmethodGet),
    prop(.classmethod, "__func__", wrappedFunc),
    prop(.classmethod, "__wrapped__", wrappedFunc),
    prop(.classmethod, "__isabstractmethod__", wrappedAbstract),
    .{ .owner = .{ .class = .module }, .name = "__new__", .func = moduleNew, .kind = .static },
    m(.module, "__init__", moduleInit),
    m(.module, "__repr__", moduleRepr),
    prop(.cell, "cell_contents", cellContents),
    prop(.code, "co_name", codeName),
    prop(.code, "co_qualname", codeQualname),
    prop(.code, "co_filename", codeFilename),
    prop(.code, "co_firstlineno", codeFirstline),
    prop(.code, "co_argcount", codeArgcount),
    prop(.code, "co_varnames", codeVarnames),
    prop(.code, "co_flags", codeFlags),
    prop(.traceback, "tb_lineno", tbLineno),
    prop(.traceback, "tb_next", tbNext),
    prop(.traceback, "tb_frame", tbFrame),
    prop(.frame, "f_lineno", frameLineno),
    prop(.frame, "f_code", frameCode),
    prop(.frame, "f_globals", frameGlobals),
    prop(.frame, "f_back", frameBack),
    .{ .owner = .{ .class = .none_type }, .name = "__new__", .func = noneNew, .kind = .static },
    m(.none_type, "__repr__", noneRepr),
    m(.none_type, "__bool__", falseValue),
    .{ .owner = .{ .class = .not_implemented_type }, .name = "__new__", .func = notImplementedNew, .kind = .static },
    m(.not_implemented_type, "__repr__", notImplementedRepr),
    .{ .owner = .{ .class = .ellipsis }, .name = "__new__", .func = ellipsisNew, .kind = .static },
    m(.ellipsis, "__repr__", ellipsisRepr),
    native("exc_get", excGet),
    native("exc_handled", excHandled),
    native("gen_state", genState),
    native("gen_close", genClose),
    native("set_property", setProperty),
    native("make_cell", makeCell),
    native("code_of", codeOf),
    native("traceback_entries", tracebackEntries),
    native("compile", compileNative),
    native("import_step", @import("imports.zig").importStep),
    native("forget_module", forgetModule),
    native("class_body", classBody),
    native("candidates", candidates),
    native("dict_get_hashed", dictGetHashed),
    native("dict_delete_hashed", dictDeleteHashed),
    native("set_discard_hashed", setDiscardHashed),
    native("class_dict", classDict),
    native("set_abstract", setAbstract),
};

fn noop(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .none;
}

fn falseValue(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .false;
}

fn isKind(vm: *const Vm, v: Value, k: heap_mod.Kind) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == k;
}

// Exceptions.

fn excSelf(vm: *Vm, a: Args) Err!u32 {
    const e = a.at(0);
    if (!isKind(vm, e, .exception)) return vm.typeError("descriptor requires a 'BaseException' object but received '{s}'", .{object.typeName(vm, e)});
    return e.asRef();
}

/// Keyword arguments some exception classes accept, kept in the instance dict.
fn excKeywords(vm: *Vm, e: Value, a: Args) Err!void {
    const cls = object.classOf(vm, e);
    for (a.names, a.kw) |n, v| {
        const k = text.slice(vm, n);
        const ok = (std.mem.eql(u8, k, "name") and (object.isSubclass(vm, cls, vm.class(.NameError)) or object.isSubclass(vm, cls, vm.class(.AttributeError)) or object.isSubclass(vm, cls, vm.class(.ImportError)))) or
            (std.mem.eql(u8, k, "obj") and object.isSubclass(vm, cls, vm.class(.AttributeError))) or
            (std.mem.eql(u8, k, "path") and object.isSubclass(vm, cls, vm.class(.ImportError))) or
            (std.mem.eql(u8, k, "name_from") and object.isSubclass(vm, cls, vm.class(.ImportError)));
        if (!ok) return vm.typeError("{s}() takes no keyword arguments", .{object.className(vm, cls)});
        try object.setExcAttr(vm, e, n, v);
    }
}

fn excNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls) or !object.isSubclass(vm, cls.asRef(), vm.class(.BaseException))) {
        return vm.typeError("BaseException.__new__(X): X is not a subtype of BaseException", .{});
    }
    const e = try object.newException(vm, cls.asRef(), a.pos[1..]);
    try excKeywords(vm, e, a);
    return e;
}

fn excInit(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const t = try object.newTuple(vm, if (a.self != .empty) a.pos else a.pos[1..]);
    vm.heap.field(e, EX.args).* = t;
    try excKeywords(vm, .ref(e), a);
    return .none;
}

fn excStr(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const args = object.tupleItems(vm, vm.heap.field(e, EX.args).asRef());
    if (args.len == 0) return text.newStr(vm, "");
    if (args.len == 1) {
        if (try ops.nativeStr(vm, args[0])) |s| return s;
        return vm.preludeTail("str", &.{args[0]});
    }
    if (try ops.nativeRepr(vm, vm.heap.field(e, EX.args).*)) |s| return s;
    return vm.preludeTail("repr", &.{vm.heap.field(e, EX.args).*});
}

fn keyErrorStr(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const args = object.tupleItems(vm, vm.heap.field(e, EX.args).asRef());
    if (args.len == 1) {
        if (try ops.nativeRepr(vm, args[0])) |s| return s;
        return vm.preludeTail("repr", &.{args[0]});
    }
    return excStr(vm, a);
}

fn excWithTraceback(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    vm.heap.field(e, EX.traceback).* = a.at(1);
    return .ref(e);
}

fn excArgs(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try excSelf(vm, a), EX.args).*;
}

fn excTraceback(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try excSelf(vm, a), EX.traceback).*;
}

fn excCause(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try excSelf(vm, a), EX.cause).*;
}

fn excContext(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try excSelf(vm, a), EX.context).*;
}

fn excSuppress(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try excSelf(vm, a), EX.suppress).*;
}

fn stopValue(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    if (try object.getExcAttr(vm, .ref(e), vm.name(.value))) |v| return v;
    const args = object.tupleItems(vm, vm.heap.field(e, EX.args).asRef());
    return if (args.len > 0) args[0] else .none;
}

fn excSetArgs(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const v = a.at(1);
    if (isKind(vm, v, .tuple)) {
        vm.heap.field(e, EX.args).* = v;
        return .none;
    }
    return vm.preludeTail("_exc_set_args", &.{ .ref(e), v });
}

fn excSetCause(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const v = a.at(1);
    if (v != .none and !object.isException(vm, v)) return vm.typeError("exception cause must be None or derive from BaseException", .{});
    vm.heap.field(e, EX.cause).* = v;
    vm.heap.field(e, EX.suppress).* = .true;
    return .none;
}

fn exitCode(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    if (try object.getExcAttr(vm, .ref(e), try text.intern(vm, "code"))) |v| return v;
    return object.exitCode(vm, .ref(e));
}

fn excGet(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return vm.roots.handled;
}

fn excHandled(vm: *Vm, a: Args) Err!Value {
    vm.roots.handled = a.at(0);
    return .none;
}

// Functions and methods.

fn functionGet(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0);
    const obj = if (a.count() > 1) a.at(1) else Value.none;
    if (obj == .none) return f;
    return object.bindMethod(vm, f, obj);
}

fn qualRepr(vm: *Vm, what: []const u8, name: Value, ident: u32) Err!Value {
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("<{s} {s} at 0x7f{x:0>10}>", .{ what, text.slice(vm, name), @as(u64, ident) * 16 });
    return b.toStr();
}

fn functionRepr(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    return qualRepr(vm, "function", vm.heap.field(f, Fn.qualname).*, vm.heap.identity(f));
}

fn fnField(vm: *Vm, a: Args, field: u32) Err!Value {
    const f = a.at(0);
    if (!isKind(vm, f, .function)) return vm.typeError("descriptor requires a 'function' object", .{});
    return vm.heap.field(f.asRef(), field).*;
}

fn functionName(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.name);
}

fn functionQualname(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.qualname);
}

fn functionDefaults(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.defaults);
}

fn functionKwdefaults(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.kwdefaults);
}

fn functionCode(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.code_);
}

fn functionGlobals(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.globals);
}

fn functionClosure(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.closure);
}

fn functionModule(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.module);
}

fn functionDoc(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.doc);
}

fn functionDict(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    if (vm.heap.field(f, Fn.dict).* == .none) {
        const d = try coll.newDict(vm, 0);
        vm.heap.field(f, Fn.dict).* = d;
    }
    return vm.heap.field(f, Fn.dict).*;
}

fn functionAnnotations(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    const ann = vm.heap.field(f, Fn.annotations).*;
    if (ann == .none) {
        const d = try coll.newDict(vm, 0);
        vm.heap.field(f, Fn.annotations).* = d;
        return d;
    }
    if (isKind(vm, ann, .tuple)) {
        // Annotations compile to a flat tuple of names and values.
        const items = object.tupleItems(vm, ann.asRef());
        const d = try coll.newDict(vm, @intCast(items.len / 2));
        var i: usize = 0;
        while (i + 1 < items.len) : (i += 2) try coll.dictSet(vm, d.asRef(), object.tupleItems(vm, ann.asRef())[i], object.tupleItems(vm, ann.asRef())[i + 1]);
        vm.heap.field(f, Fn.annotations).* = d;
        return d;
    }
    return ann;
}

fn methodRepr(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("_method_repr", &.{a.at(0)});
}

fn methodEq(vm: *Vm, a: Args) Err!Value {
    const x = a.at(0);
    const y = a.at(1);
    if (!isKind(vm, y, .method)) return .not_implemented;
    return .boolean(vm.heap.field(x.asRef(), 0).* == vm.heap.field(y.asRef(), 0).* and vm.heap.field(x.asRef(), 1).* == vm.heap.field(y.asRef(), 1).*);
}

fn methodHash(vm: *Vm, a: Args) Err!Value {
    const h = try ops.hashOf(vm, a.at(0)) orelse return vm.typeError("unhashable method", .{});
    return num.fromI64(vm, h);
}

fn methodFunc(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn methodSelf(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 1).*;
}

fn methodName(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("getattr", &.{ vm.heap.field(a.at(0).asRef(), 0).*, vm.name(.__name__) });
}

fn methodQualname(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("getattr", &.{ vm.heap.field(a.at(0).asRef(), 0).*, vm.name(.__qualname__) });
}

fn methodDoc(vm: *Vm, a: Args) Err!Value {
    const f = vm.heap.field(a.at(0).asRef(), 0).*;
    if (isKind(vm, f, .function)) return vm.heap.field(f.asRef(), Fn.doc).*;
    return .none;
}

fn builtinRepr(vm: *Vm, a: Args) Err!Value {
    const n = a.at(0).asRef();
    const idx: u32 = @intCast(vm.heap.field(n, 0).asSmall());
    const bound = vm.heap.field(n, 1).*;
    var b = text.Buf.init(vm);
    defer b.deinit();
    const e = natives.all[idx];
    if (bound != .empty and bound != .none and !object.isClass(vm, bound) and !isKind(vm, bound, .module)) {
        try b.print("<built-in method {s} of {s} object at 0x7f{x:0>10}>", .{ e.name, object.typeName(vm, bound), if (bound.isRef()) @as(u64, vm.heap.identity(bound.asRef())) * 16 else 0 });
    } else try b.print("<built-in function {s}>", .{e.name});
    return b.toStr();
}

fn descriptorRepr(vm: *Vm, a: Args) Err!Value {
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("<method '{s}' of '{s}' objects>", .{ e.name, object.className(vm, vm.class(e.owner.class)) });
    return b.toStr();
}

fn descriptorQualname(vm: *Vm, a: Args) Err!Value {
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.print("{s}.{s}", .{ object.className(vm, vm.class(e.owner.class)), e.name });
    return b.toStr();
}

fn descriptorObjclass(vm: *Vm, a: Args) Err!Value {
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    assert(e.owner == .class);
    return .ref(vm.class(e.owner.class));
}

fn builtinName(vm: *Vm, a: Args) Err!Value {
    const idx: u32 = @intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall());
    return text.intern(vm, natives.all[idx].name);
}

fn builtinSelf(vm: *Vm, a: Args) Err!Value {
    const b = vm.heap.field(a.at(0).asRef(), 1).*;
    return if (b == .empty) .none else b;
}

// Generators.

fn genSelf(vm: *Vm, a: Args) Err!u32 {
    const g = a.at(0);
    if (!isKind(vm, g, .generator)) return vm.typeError("descriptor requires a generator", .{});
    return g.asRef();
}

fn genSend(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    try natives.methodArity(vm, a, "send", 1, 1);
    const frame = try call_mod.resumeGen(vm, g, a.at(1)) orelse return vm.raiseWith(.StopIteration, &.{});
    vm.tail_frame = frame;
    return error.TailCall;
}

fn genNext(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    const frame = try call_mod.resumeGen(vm, g, .none) orelse return vm.raiseWith(.StopIteration, &.{});
    vm.tail_frame = frame;
    return error.TailCall;
}

fn genIter(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    return a.at(0);
}

/// `throw(exc)`: raise `exc` inside the generator at its yield, as if the yield raised it.
fn genThrow(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    if (a.count() < 2) return vm.typeError("throw expected at least 1 argument, got 0", .{});
    var exc = a.at(1);
    if (a.count() > 2 and a.at(2) != .none and object.isClass(vm, exc)) {
        return vm.preludeTail("_gen_throw_value", &.{ .ref(g), exc, a.at(2) });
    }
    const made = try object.makeException(vm, exc);
    if (made == .empty) return vm.preludeTail("_gen_throw_value", &.{ .ref(g), exc, .none });
    exc = made;
    const state = vm.heap.field(g, G.state).asSmall();
    if (state == call_mod.running) return vm.raiseMsg(.ValueError, "generator already executing");
    if (state == call_mod.closed) return vm.throw(exc);
    const frame = vm.heap.field(g, G.frame).asRef();
    vm.heap.field(g, G.state).* = Value.small(call_mod.running).?;
    vm.setFrameInt(frame, F.mode, @backingInt(vm_mod.Mode.gen_call));
    vm.throw_into = exc;
    vm.tail_frame = frame;
    return error.TailCall;
}

fn genRepr(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    const what: []const u8 = if (object.classOf(vm, .ref(g)) == vm.class(.coroutine)) "coroutine object" else if (object.classOf(vm, .ref(g)) == vm.class(.async_generator)) "async_generator object" else "generator object";
    return qualRepr(vm, what, vm.heap.field(g, G.qualname).*, vm.heap.identity(g));
}

fn genName(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try genSelf(vm, a), G.name).*;
}

fn genQualname(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(try genSelf(vm, a), G.qualname).*;
}

fn genRunning(vm: *Vm, a: Args) Err!Value {
    return .boolean(vm.heap.field(try genSelf(vm, a), G.state).asSmall() == call_mod.running);
}

fn genFrame(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    if (vm.heap.field(g, G.state).asSmall() == call_mod.closed) return .none;
    return vm.heap.field(g, G.frame).*;
}

fn genCode(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    return vm.heap.field(vm.heap.field(g, G.frame).asRef(), F.code_).*;
}

fn genState(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), G.state).*;
}

fn genClose(vm: *Vm, a: Args) Err!Value {
    vm.heap.field(a.at(0).asRef(), G.state).* = Value.small(call_mod.closed).?;
    return .none;
}

// Descriptors. A property holds fget, fset, fdel and doc. A static or class method holds its
// function and a dict.

fn propertyNew(vm: *Vm, a: Args) Err!Value {
    const p = try vm.heap.allocValues(.property, a.at(0).asRef(), 5, .none);
    return .ref(p);
}

fn propertyInit(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "property", &.{ "fget", "fset", "fdel", "doc" });
    const p = a.at(0).asRef();
    const f = vm.heap.values(p);
    f[0] = natives.opt(vm, a, 1, "fget", .none);
    f[1] = natives.opt(vm, a, 2, "fset", .none);
    f[2] = natives.opt(vm, a, 3, "fdel", .none);
    f[3] = natives.opt(vm, a, 4, "doc", .none);
    if (f[3] == .none and isKind(vm, f[0], .function)) f[3] = vm.heap.field(f[0].asRef(), Fn.doc).*;
    return .none;
}

fn propertyGet(vm: *Vm, a: Args) Err!Value {
    const p = a.at(0).asRef();
    const obj = if (a.count() > 1) a.at(1) else Value.none;
    if (obj == .none) return a.at(0);
    const fget = vm.heap.field(p, 0).*;
    if (fget == .none) return vm.raiseMsg(.AttributeError, "property has no getter");
    return vm.tailCall(fget, &.{obj}, .none);
}

fn propertySet(vm: *Vm, a: Args) Err!Value {
    const fset = vm.heap.field(a.at(0).asRef(), 1).*;
    if (fset == .none) return vm.raiseMsg(.AttributeError, "property has no setter");
    return vm.tailCall(fset, &.{ a.at(1), a.at(2) }, .none);
}

fn propertyDelete(vm: *Vm, a: Args) Err!Value {
    const fdel = vm.heap.field(a.at(0).asRef(), 2).*;
    if (fdel == .none) return vm.raiseMsg(.AttributeError, "property has no deleter");
    return vm.tailCall(fdel, &.{a.at(1)}, .none);
}

fn propertyCopy(vm: *Vm, a: Args, slot: u32) Err!Value {
    const old = a.at(0).asRef();
    const p = try vm.heap.allocValues(.property, object.classOf(vm, a.at(0)), 5, .none);
    @memcpy(vm.heap.values(p), vm.heap.values(old));
    vm.heap.field(p, slot).* = a.at(1);
    if (slot == 0 and isKind(vm, a.at(1), .function)) {
        const d = vm.heap.field(a.at(1).asRef(), Fn.doc).*;
        if (d != .none) vm.heap.field(p, 3).* = d;
    }
    return .ref(p);
}

fn propertyGetter(vm: *Vm, a: Args) Err!Value {
    return propertyCopy(vm, a, 0);
}

fn propertySetter(vm: *Vm, a: Args) Err!Value {
    return propertyCopy(vm, a, 1);
}

fn propertyDeleter(vm: *Vm, a: Args) Err!Value {
    return propertyCopy(vm, a, 2);
}

fn propertyFget(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn propertyFset(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 1).*;
}

fn propertyFdel(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 2).*;
}

fn propertyDoc(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 3).*;
}

fn propertyAbstract(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("_property_abstract", &.{a.at(0)});
}

fn setProperty(vm: *Vm, a: Args) Err!Value {
    // `set_property(p, fget, fset, fdel, doc)` for properties built in Python.
    const p = a.at(0).asRef();
    for (0..4) |i| vm.heap.field(p, @intCast(i)).* = a.at(i + 1);
    return .none;
}

fn staticNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("staticmethod expected 1 argument, got {d}", .{a.count() - 1});
    const s = try vm.heap.allocValues(.staticmethod, a.at(0).asRef(), 2, .none);
    vm.heap.field(s, 0).* = a.at(1);
    return .ref(s);
}

fn staticGet(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn classmethodNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("classmethod expected 1 argument, got {d}", .{a.count() - 1});
    const s = try vm.heap.allocValues(.classmethod, a.at(0).asRef(), 2, .none);
    vm.heap.field(s, 0).* = a.at(1);
    return .ref(s);
}

fn classmethodGet(vm: *Vm, a: Args) Err!Value {
    const f = vm.heap.field(a.at(0).asRef(), 0).*;
    var owner = if (a.count() > 2) a.at(2) else Value.none;
    if (owner == .none) owner = .ref(object.classOf(vm, a.at(1)));
    return object.bindMethod(vm, f, owner);
}

fn wrappedFunc(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn wrappedAbstract(vm: *Vm, a: Args) Err!Value {
    return vm.preludeTail("_is_abstract", &.{vm.heap.field(a.at(0).asRef(), 0).*});
}

fn setAbstract(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0).asRef();
    const f = vm.heap.field(cls, vm_mod.K.layout);
    const flag = vm_mod.abstract_class;
    f.* = Value.small(if (a.at(1) == .true) f.asSmall() | flag else f.asSmall() & ~flag).?;
    return .none;
}

// Modules, cells, code and frames.

fn moduleNew(vm: *Vm, a: Args) Err!Value {
    const mod = try vm.heap.allocValues(.module, a.at(0).asRef(), 1, .none);
    const d = try coll.newDict(vm, 0);
    vm.heap.field(mod, 0).* = d;
    return .ref(mod);
}

fn moduleInit(vm: *Vm, a: Args) Err!Value {
    const mod = a.at(0).asRef();
    const d = object.moduleDict(vm, mod);
    try coll.dictSet(vm, d, vm.name(.__name__), natives.opt(vm, a, 1, "name", .none));
    try coll.dictSet(vm, d, vm.name(.__doc__), natives.opt(vm, a, 2, "doc", .none));
    try coll.dictSet(vm, d, vm.name(.__package__), .none);
    try coll.dictSet(vm, d, vm.name(.__loader__), .none);
    try coll.dictSet(vm, d, vm.name(.__spec__), .none);
    return .none;
}

fn moduleRepr(vm: *Vm, a: Args) Err!Value {
    const d = object.moduleDict(vm, a.at(0).asRef());
    const name = try coll.dictGet(vm, d, vm.name(.__name__)) orelse Value.none;
    var b = text.Buf.init(vm);
    defer b.deinit();
    try b.add("<module ");
    if (text.isStr(vm, name)) try text.writeRepr(&b, text.slice(vm, name), false) else try b.add("'?'");
    if (try coll.dictGet(vm, d, vm.name(.__file__))) |f| if (text.isStr(vm, f)) {
        try b.add(" from ");
        try text.writeRepr(&b, text.slice(vm, f), false);
    } else try b.add(" (built-in)") else try b.add(" (built-in)");
    try b.byte('>');
    return b.toStr();
}

fn cellContents(vm: *Vm, a: Args) Err!Value {
    const v = vm.heap.field(a.at(0).asRef(), 0).*;
    if (v == .empty) return vm.raiseMsg(.ValueError, "Cell is empty");
    return v;
}

fn makeCell(vm: *Vm, a: Args) Err!Value {
    const c = try vm.heap.allocValues(.cell, vm.class(.cell), 1, .empty);
    if (a.count() > 0) vm.heap.field(c, 0).* = a.at(0);
    return .ref(c);
}

fn codeField(vm: *Vm, a: Args, field: u32) Value {
    return vm.heap.field(a.at(0).asRef(), field).*;
}

fn codeName(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.name);
}

fn codeQualname(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.qualname);
}

fn codeFilename(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.filename);
}

fn codeFirstline(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.first_line);
}

fn codeArgcount(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.argcount);
}

fn codeVarnames(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.varnames);
}

fn codeFlags(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.flags);
}

fn codeOf(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), F.code_).*;
}

fn tbLineno(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.line).*;
}

fn tbNext(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.next).*;
}

fn tbFrame(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.frame).*;
}

fn tracebackEntries(vm: *Vm, a: Args) Err!Value {
    // `traceback_entries(tb)`: a list of (filename, line, name) tuples, outermost first.
    const out = try coll.newList(vm, &.{});
    var tb = a.at(0);
    var steps: u32 = 0;
    while (tb != .none and steps < 10000) : (steps += 1) {
        const f = vm.heap.field(tb.asRef(), object.TB.frame).asRef();
        const c = vm.heap.field(f, F.code_).asRef();
        const t = try object.newTuple(vm, &.{ vm.heap.field(c, C.filename).*, vm.heap.field(tb.asRef(), object.TB.line).*, vm.heap.field(c, C.name).* });
        try coll.listAppend(vm, out.asRef(), t);
        tb = vm.heap.field(tb.asRef(), object.TB.next).*;
    }
    return out;
}

fn frameLineno(vm: *Vm, a: Args) Err!Value {
    return Value.small(vm.lineOf(a.at(0).asRef())).?;
}

fn frameCode(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), F.code_).*;
}

fn frameGlobals(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), F.globals).*;
}

fn frameBack(vm: *Vm, a: Args) Err!Value {
    const back = vm.heap.field(a.at(0).asRef(), F.back).*;
    if (back != .none) vm.heap.header(back.asRef()).flags |= heap_mod.escaped;
    return back;
}

fn compileNative(vm: *Vm, a: Args) Err!Value {
    // `compile(source, filename, mode)` with mode "exec", "eval" or "single".
    const mode = text.slice(vm, a.at(2));
    const is_eval = std.mem.eql(u8, mode, "eval");
    const src = a.at(0);
    const source: []const u8 = if (text.isStr(vm, src)) text.slice(vm, src) else @import("seq.zig").bytesOf(vm, src);
    return .ref(try @import("imports.zig").compileSource(vm, source, text.slice(vm, a.at(1)), is_eval));
}

// Singletons.

fn noneNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() > 1) return vm.typeError("NoneType takes no arguments", .{});
    return .none;
}

fn noneRepr(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return text.intern(vm, "None");
}

fn notImplementedNew(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .not_implemented;
}

fn notImplementedRepr(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return text.intern(vm, "NotImplemented");
}

fn ellipsisNew(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return .ellipsis;
}

fn ellipsisRepr(vm: *Vm, a: Args) Err!Value {
    _ = a;
    return text.intern(vm, "Ellipsis");
}

fn forgetModule(vm: *Vm, a: Args) Err!Value {
    _ = try coll.dictDelete(vm, vm.roots.modules, a.at(0));
    return .none;
}

/// `class_body(func, ns)`: run a class body function with `ns` as its names.
fn classBody(vm: *Vm, a: Args) Err!Value {
    const outcome = try call_mod.callFunction(vm, a.at(0).asRef(), .empty, .{});
    const frame = switch (outcome) {
        .frame => |f| f,
        else => return vm.typeError("a class body must be a plain function", .{}),
    };
    vm.heap.field(frame, F.locals).* = a.at(1);
    vm.tail_frame = frame;
    return error.TailCall;
}

fn classDict(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), vm_mod.K.dict).*;
}

/// `candidates(container, hash)`: the keys of a dict or set whose stored hash matches, for
/// lookups whose keys compare in Python.
fn candidates(vm: *Vm, a: Args) Err!Value {
    const c = a.at(0).asRef();
    const want = coll.fold(num.toI64(vm, a.at(1)) orelse return vm.raiseMsg(.OverflowError, "hash out of range"));
    const out = try coll.newList(vm, &.{});
    switch (vm.heap.kind(c)) {
        .dict => {
            var it = coll.DictIter.init(vm, c);
            while (it.next(vm)) |e| if (e.hash == want) try coll.listAppend(vm, out.asRef(), e.key);
        },
        .set, .frozenset => {
            var it: coll.SetIter = .{ .s = c };
            while (it.next(vm)) |e| if (e.hash == want) try coll.listAppend(vm, out.asRef(), e.key);
        },
        else => return vm.typeError("candidates() needs a dict or a set", .{}),
    }
    return out;
}

fn hashArg(vm: *Vm, v: Value) Err!i64 {
    return num.toI64(vm, v) orelse vm.raiseMsg(.OverflowError, "hash out of range");
}

/// `dict_get_hashed(d, key, hash, default)`, for a key whose hash came from Python.
fn dictGetHashed(vm: *Vm, a: Args) Err!Value {
    return try coll.dictGetHashed(vm, a.at(0).asRef(), a.at(1), try hashArg(vm, a.at(2))) orelse a.at(3);
}

fn dictDeleteHashed(vm: *Vm, a: Args) Err!Value {
    return .boolean(try coll.dictDeleteHashed(vm, a.at(0).asRef(), a.at(1), try hashArg(vm, a.at(2))));
}

fn setDiscardHashed(vm: *Vm, a: Args) Err!Value {
    return .boolean(try coll.setDiscardHashed(vm, a.at(0).asRef(), a.at(1), try hashArg(vm, a.at(2))));
}
