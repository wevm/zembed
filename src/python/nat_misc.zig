//! Natives of exceptions, functions, methods, generators, descriptors, modules, cells, code
//! and frame objects, and the singletons `None`, `NotImplemented` and `Ellipsis`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const nat_core = @import("nat_core.zig");
const object = @import("object.zig");
const seq = @import("seq.zig");
const call_mod = @import("call.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const code_mod = @import("code.zig");
const frame_jump = @import("jump.zig");
const nested = @import("nested.zig");
const capi = @import("capi/capi.zig");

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

/// A setter of a function's field that takes a value of one kind, and None for a field that
/// may be empty. A call reads these fields by their layout, so no other value may land there.
fn functionSetter(
    comptime name: []const u8,
    comptime field: u32,
    comptime want: enum { str, tuple, dict },
) natives.Fn {
    return struct {
        fn set(vm: *Vm, a: Args) Err!Value {
            const f = a.at(0);
            const v = a.at(1);
            assert(isKind(vm, f, .function));
            const fits = switch (want) {
                .str => text.isStr(vm, v),
                .tuple => v == .none or isKind(vm, v, .tuple),
                .dict => v == .none or isKind(vm, v, .dict),
            };
            const kind = switch (want) {
                .str => "string",
                .tuple, .dict => @tagName(want),
            };
            if (!fits) return vm.typeError(name ++ " must be set to a " ++ kind ++ " object", .{});
            vm.heap.field(f.asRef(), field).* = v;
            return .none;
        }
    }.set;
}

/// A deleter that stores None in `field`, as CPython's `func_set_defaults` does for a delete.
fn fieldClearer(comptime kind: heap_mod.Kind, comptime field: u32) natives.Fn {
    return struct {
        fn clear(vm: *Vm, a: Args) Err!Value {
            const o = a.at(0);
            if (!isKind(vm, o, kind)) return vm.typeError("descriptor applied to the wrong type", .{});
            vm.heap.field(o.asRef(), field).* = .none;
            return .none;
        }
    }.clear;
}

fn deleter(comptime cls: Cls, comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .{ .class = cls }, .name = name, .func = f, .kind = .deleter };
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
    setter(.BaseException, "__traceback__", excSetTraceback),
    setter(.BaseException, "__cause__", excSetCause),
    setter(.BaseException, "__context__", excSetContext),
    setter(.BaseException, "__suppress_context__", excSetSuppress),
    prop(.BaseException, "__dict__", excDict),
    setter(.BaseException, "__dict__", excSetDict),
    native("exc_attrs", excAttrsNative),
    native("doc_data", docData),
    native("native_owner", nativeOwner),
    m(.KeyError, "__str__", keyErrorStr),
    prop(.StopIteration, "value", stopValue),
    setter(.StopIteration, "value", excAttrSetter("value")),
    prop(.SystemExit, "code", exitCode),
    setter(.SystemExit, "code", excAttrSetter("code")),
    m(.function, "__get__", functionGet),
    m(.function, "__repr__", functionRepr),
    prop(.function, "__name__", functionName),
    prop(.function, "__qualname__", functionQualname),
    prop(.function, "__defaults__", functionDefaults),
    prop(.function, "__kwdefaults__", functionKwdefaults),
    prop(.function, "__code__", functionCode),
    prop(.function, "__globals__", functionGlobals),
    prop(.function, "__builtins__", functionBuiltins),
    prop(.function, "__closure__", functionClosure),
    prop(.function, "__module__", functionModule),
    prop(.function, "__doc__", functionDoc),
    prop(.function, "__dict__", functionDict),
    prop(.function, "__annotations__", functionAnnotations),
    prop(.function, "__annotate__", functionAnnotate),
    native("fn_cache_annotations", fnCacheAnnotations),
    setter(.function, "__name__", functionSetter("__name__", Fn.name, .str)),
    setter(.function, "__qualname__", functionSetter("__qualname__", Fn.qualname, .str)),
    setter(.function, "__defaults__", functionSetter("__defaults__", Fn.defaults, .tuple)),
    setter(.function, "__kwdefaults__", functionSetter("__kwdefaults__", Fn.kwdefaults, .dict)),
    setter(.function, "__code__", functionSetCode),
    setter(.function, "__module__", fieldSetter(.function, Fn.module)),
    deleter(.function, "__module__", functionClearModule),
    deleter(.function, "__defaults__", fieldClearer(.function, Fn.defaults)),
    deleter(.function, "__kwdefaults__", fieldClearer(.function, Fn.kwdefaults)),
    setter(.function, "__doc__", fieldSetter(.function, Fn.doc)),
    setter(.function, "__dict__", functionSetDict),
    setter(.function, "__annotations__", functionSetAnnotations),
    setter(.function, "__annotate__", functionSetAnnotate),
    .{ .owner = .{ .class = .method }, .name = "__new__", .func = methodNew, .kind = .static },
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
    m(.method_descriptor, "__get__", descriptorGet),
    m(.generator, "send", genSend),
    m(.generator, "throw", genThrowWarn),
    m(.generator, "_throw", genThrow),
    m(.generator, "__next__", genNext),
    m(.generator, "__iter__", genIter),
    m(.generator, "__repr__", genRepr),
    prop(.generator, "__name__", genName),
    prop(.generator, "__qualname__", genQualname),
    prop(.generator, "gi_running", genRunning),
    prop(.generator, "gi_frame", genFrame),
    prop(.generator, "gi_code", genCode),
    prop(.generator, "gi_suspended", genSuspended),
    prop(.generator, "gi_yieldfrom", genYieldfrom),
    m(.coroutine, "send", genSend),
    m(.coroutine, "throw", genThrowWarn),
    m(.coroutine, "_throw", genThrow),
    m(.coroutine, "__repr__", genRepr),
    prop(.coroutine, "__name__", genName),
    prop(.coroutine, "__qualname__", genQualname),
    prop(.coroutine, "cr_running", genRunning),
    prop(.coroutine, "cr_frame", genFrame),
    prop(.coroutine, "cr_code", genCode),
    prop(.coroutine, "cr_await", genYieldfrom),
    m(.async_generator, "__repr__", genRepr),
    m(.async_generator, "_send", genSend),
    m(.async_generator, "_throw", genThrow),
    prop(.async_generator, "ag_frame", genFrame),
    prop(.async_generator, "ag_code", genCode),
    prop(.async_generator, "ag_suspended", genSuspended),
    prop(.async_generator, "ag_await", genYieldfrom),
    prop(.async_generator, "__name__", genName),
    prop(.async_generator, "__qualname__", genQualname),
    .{ .owner = .{ .class = .property }, .name = "__new__", .func = propertyNew, .kind = .static },
    .{ .owner = .{ .class = .function }, .name = "__new__", .func = functionNew, .kind = .static },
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
    // CPython's property stores `__doc__` in a writable member, which namedtuple fields and
    // `dis` set.
    setter(.property, "__doc__", fieldSetter(.property, 3)),
    prop(.property, "__isabstractmethod__", propertyAbstract),
    prop(.property, "__name__", propertyName),
    // A getset descriptor shares a property's cells and methods but is no property, as in
    // CPython, where `isinstance(int.real, property)` is false.
    m(.getset_descriptor, "__get__", propertyGet),
    m(.getset_descriptor, "__set__", propertySet),
    m(.getset_descriptor, "__delete__", propertyDelete),
    prop(.getset_descriptor, "__name__", propertyName),
    prop(.getset_descriptor, "__qualname__", getsetQualname),
    prop(.getset_descriptor, "__objclass__", getsetObjclass),
    m(.getset_descriptor, "__repr__", getsetRepr),
    setter(.property, "__name__", propertySetName),
    m(.property, "__set_name__", propertySetNameHook),
    .{ .owner = .{ .class = .staticmethod }, .name = "__new__", .func = staticNew, .kind = .static },
    m(.staticmethod, "__init__", noop),
    m(.staticmethod, "__get__", staticGet),
    prop(.staticmethod, "__func__", wrappedFunc),
    prop(.staticmethod, "__wrapped__", wrappedFunc),
    prop(.staticmethod, "__isabstractmethod__", wrappedAbstract),
    prop(.staticmethod, "__dict__", wrappedDict),
    .{ .owner = .{ .class = .classmethod }, .name = "__new__", .func = classmethodNew, .kind = .static },
    m(.classmethod, "__init__", noop),
    m(.classmethod, "__get__", classmethodGet),
    prop(.classmethod, "__func__", wrappedFunc),
    prop(.classmethod, "__wrapped__", wrappedFunc),
    prop(.classmethod, "__isabstractmethod__", wrappedAbstract),
    prop(.classmethod, "__dict__", wrappedDict),
    .{ .owner = .{ .class = .module }, .name = "__new__", .func = moduleNew, .kind = .static },
    m(.module, "__init__", moduleInit),
    m(.module, "__repr__", moduleRepr),
    .{ .owner = .{ .class = .cell }, .name = "__new__", .func = cellNew, .kind = .static, .min = 1 },
    prop(.cell, "cell_contents", cellContents),
    setter(.cell, "cell_contents", fieldSetter(.cell, 0)),
    deleter(.cell, "cell_contents", cellClear),
    prop(.code, "co_name", codeName),
    prop(.code, "co_qualname", codeQualname),
    prop(.code, "co_filename", codeFilename),
    prop(.code, "co_firstlineno", codeFirstline),
    prop(.code, "co_argcount", codeArgcount),
    prop(.code, "co_varnames", codeVarnames),
    prop(.code, "co_flags", codeFlags),
    prop(.code, "co_consts", codeConsts),
    prop(.code, "co_names", codeNames),
    prop(.code, "co_freevars", codeFreevars),
    prop(.code, "co_cellvars", codeCellvars),
    prop(.code, "co_nlocals", codeNlocals),
    prop(.code, "co_posonlyargcount", codePosonly),
    prop(.code, "co_kwonlyargcount", codeKwonly),
    prop(.code, "co_stacksize", codeStacksize),
    prop(.code, "co_code", codeBytes),
    native("code_lines", codeLines),
    native("getset_new", getsetNew),
    native("instance_dict", instanceDict),
    native("instance_dict_set", instanceDictSet),
    native("instance_dict_del", instanceDictDel),
    native("instance_weakref", instanceWeakref),
    native("code_replace", codeReplace),
    native("code_parts", codeParts),
    native("code_make", codeMake),
    native("thread_frame", threadFrame),
    native("thread_switch", threadSwitch),
    native("thread_preempt", threadPreempt),
    native("fuel_alarm", fuelAlarm),
    native("unbound", unboundFn),
    native("trace_set", traceSet),
    native("recursion_limit", recursionLimit),
    native("trace_pause", tracePause),
    native("trace_opcodes", traceOpcodes),
    native("frame_jump", frameJump),
    native("run_python", nested.runPython),
    native("spawn_env", nested.spawnEnv),
    native("trace_rethrow", traceRethrow),
    prop(.traceback, "tb_lineno", tbLineno),
    prop(.traceback, "tb_next", tbNext),
    setter(.traceback, "tb_next", tbSetNext),
    prop(.traceback, "tb_frame", tbFrame),
    prop(.traceback, "tb_lasti", noInstruction),
    prop(.frame, "f_lasti", frameLasti),
    prop(.frame, "f_lineno", frameLineno),
    prop(.frame, "f_code", frameCode),
    prop(.frame, "f_locals", frameLocals),
    prop(.frame, "f_globals", frameGlobals),
    prop(.frame, "f_back", frameBack),
    prop(.frame, "f_generator", frameGenerator),
    .{ .owner = .{ .class = .none_type }, .name = "__new__", .func = noneNew, .kind = .static },
    m(.none_type, "__repr__", noneRepr),
    m(.none_type, "__bool__", falseValue),
    .{ .owner = .{ .class = .not_implemented_type }, .name = "__new__", .func = notImplementedNew, .kind = .static },
    m(.not_implemented_type, "__repr__", notImplementedRepr),
    .{ .owner = .{ .class = .ellipsis }, .name = "__new__", .func = ellipsisNew, .kind = .static },
    m(.ellipsis, "__repr__", ellipsisRepr),
    native("exc_get", excGet),
    native("gen_state", genState),
    native("sum_items", sumItems),
    native("gen_close", genClose),
    native("traceback_entries", tracebackEntries),
    native("import_step", @import("imports.zig").importStep),
    native("forget_module", forgetModule),
    native("is_library", @import("imports.zig").isLibrary),
    native("library_code", @import("imports.zig").libraryCode),
    native("library_names", @import("imports.zig").libraryNames),
    native("stdlib_kind", @import("imports.zig").stdlibKind),
    native("stdlib_code", @import("imports.zig").stdlibCode),
    native("class_body", classBody),
    native("candidates", candidates),
    native("dict_get_hashed", dictGetHashed),
    native("dict_delete_hashed", dictDeleteHashed),
    native("set_discard_hashed", setDiscardHashed),
    native("class_dict", classDict),
    native("set_abstract", setAbstract),
    native("freeze_class", freezeClass),
    native("class_layout", classLayout),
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

/// `__dict__` of an exception: its instance dict, made on first read.
fn excDict(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    if (vm.heap.field(e, EX.dict).* == .none) {
        const d = try coll.newDict(vm, 0);
        vm.heap.field(e, EX.dict).* = d;
    }
    const d = vm.heap.field(e, EX.dict).*;
    assert(isKind(vm, d, .dict));
    return d;
}

fn excSetDict(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    assert(a.count() == 2);
    if (!isKind(vm, a.at(1), .dict)) {
        const t = object.typeName(vm, a.at(1));
        return vm.typeError("__dict__ must be a dictionary, not a '{s}'", .{t});
    }
    vm.heap.field(e, EX.dict).* = a.at(1);
    return .none;
}

/// The docstrings and text signatures of the builtins, which `tools/gen_docs.py` writes.
const doc_blob = @embedFile("docs.bin");

/// `doc_data()`: the bytes of `docs.bin`, which the prelude's `_builtin_doc` inflates.
fn docData(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "doc_data", 0, 0);
    assert(a.count() == 0);
    return seq.newBytes(vm, doc_blob);
}

/// `native_owner(f)`: the class that defines the native function `f`, the string
/// `'builtins'` for a builtin function, or None for anything else.
fn nativeOwner(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "native_owner", 1, 1);
    const f = a.at(0);
    if (!isKind(vm, f, .native)) return .none;
    if (capi.enabled) if (try capi.native(vm, f, .owner)) |v| return v;
    const e = natives.all[@intCast(vm.heap.field(f.asRef(), 0).asSmall())];
    assert(e.name.len > 0);
    return switch (e.owner) {
        .class => |c| .ref(vm.class(c)),
        .builtins => text.intern(vm, "builtins"),
        .sys, .native => .none,
    };
}

/// `exc_attrs(e)`: the dict of the exception's slot attributes, which `__dict__` leaves out.
fn excAttrsNative(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const d = try object.excAttrs(vm, e);
    assert(vm.heap.kind(d) == .dict);
    return .ref(d);
}

/// A setter that stores its value among the exception's slot attributes under `name`.
fn excAttrSetter(comptime name: []const u8) natives.Fn {
    return struct {
        fn set(vm: *Vm, a: Args) Err!Value {
            const e = try excSelf(vm, a);
            assert(a.count() == 2);
            try object.setExcAttr(vm, .ref(e), try text.intern(vm, name), a.at(1));
            return .none;
        }
    }.set;
}

/// Keyword arguments some exception classes accept, kept among its slot attributes.
fn excKeywords(vm: *Vm, e: Value, a: Args) Err!void {
    const cls = object.classOf(vm, e);
    for (a.names, a.kw) |n, v| {
        const k = text.slice(vm, n);
        const ok = (std.mem.eql(u8, k, "name") and (object.isSubclass(vm, cls, vm.class(.NameError)) or object.isSubclass(vm, cls, vm.class(.AttributeError)) or object.isSubclass(vm, cls, vm.class(.ImportError)))) or
            (std.mem.eql(u8, k, "obj") and object.isSubclass(vm, cls, vm.class(.AttributeError))) or
            (std.mem.eql(u8, k, "path") and object.isSubclass(vm, cls, vm.class(.ImportError))) or
            (std.mem.eql(u8, k, "name_from") and object.isSubclass(vm, cls, vm.class(.ImportError)));
        if (!ok) {
            const bases = [_]Cls{ .ImportError, .AttributeError, .NameError };
            for (bases) |b| if (object.isSubclass(vm, cls, vm.class(b))) {
                const name = object.className(vm, vm.class(b));
                const msg = "{s}() got an unexpected keyword argument '{s}'";
                return vm.typeError(msg, .{ name, k });
            };
            return vm.typeError("{s}() takes no keyword arguments", .{object.className(vm, cls)});
        }
        try object.setExcAttr(vm, e, n, v);
    }
}

fn excNew(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    if (!object.isClass(vm, cls) or !object.isSubclass(vm, cls.asRef(), vm.class(.BaseException))) {
        return vm.typeError("BaseException.__new__(X): X is not a subtype of BaseException", .{});
    }
    // Keywords are `__init__`'s to check, so a subclass whose `__init__` takes them works.
    return object.newException(vm, cls.asRef(), a.pos[1..]);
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
    try natives.methodArity(vm, a, "with_traceback", 1, 1);
    _ = try excSetTraceback(vm, a);
    return a.at(0);
}

fn excSetTraceback(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const v = a.at(1);
    if (v != .none and object.classOf(vm, v) != vm.class(.traceback)) {
        return vm.typeError("__traceback__ must be a traceback or None", .{});
    }
    vm.heap.field(e, EX.traceback).* = v;
    return .none;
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

fn excSetContext(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    const v = a.at(1);
    if (v != .none and !object.isException(vm, v)) {
        return vm.typeError("exception context must be None or derive from BaseException", .{});
    }
    vm.heap.field(e, EX.context).* = v;
    return .none;
}

fn excSetSuppress(vm: *Vm, a: Args) Err!Value {
    const e = try excSelf(vm, a);
    if (!a.at(1).isBool()) return vm.typeError("attribute value type must be bool", .{});
    vm.heap.field(e, EX.suppress).* = a.at(1);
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

/// `function(code, globals, name=None, argdefs=None, closure=None, kwdefaults=None)`.
fn functionNew(vm: *Vm, a: Args) Err!Value {
    try natives.keywords(vm, a, "function", &.{ "code", "globals", "name", "argdefs", "closure", "kwdefaults" });
    const c = natives.opt(vm, a, 1, "code", .none);
    const g = natives.opt(vm, a, 2, "globals", .none);
    const name = natives.opt(vm, a, 3, "name", .none);
    const argdefs = natives.opt(vm, a, 4, "argdefs", .none);
    const closure = natives.opt(vm, a, 5, "closure", .none);
    const kwdefaults = natives.opt(vm, a, 6, "kwdefaults", .none);
    if (!isKind(vm, c, .code)) return vm.typeError("function() argument 'code' must be code, not {s}", .{object.typeName(vm, c)});
    if (!isKind(vm, g, .dict)) return vm.typeError("function() argument 'globals' must be dict, not {s}", .{object.typeName(vm, g)});
    if (name != .none and !text.isStr(vm, name)) return vm.typeError("arg 3 (name) must be None or string", .{});
    if (argdefs != .none and !isKind(vm, argdefs, .tuple)) return vm.typeError("arg 4 (defaults) must be None or tuple", .{});
    if (kwdefaults != .none and !isKind(vm, kwdefaults, .dict)) return vm.typeError("arg 6 (kwdefaults) must be None or dict", .{});
    const nfree = object.tupleLen(vm, vm.heap.field(c.asRef(), vm_mod.C.freevars).asRef());
    const ncells: u32 = if (isKind(vm, closure, .tuple)) @intCast(object.tupleLen(vm, closure.asRef())) else 0;
    if (closure != .none and !isKind(vm, closure, .tuple)) return vm.typeError("arg 5 (closure) must be None or tuple", .{});
    for (0..ncells) |i| {
        const cell = object.tupleItems(vm, closure.asRef())[i];
        if (isKind(vm, cell, .cell)) continue;
        const got = object.typeName(vm, cell);
        return vm.typeError("arg 5 (closure) expected cell, found {s}", .{got});
    }
    if (ncells != nfree) return vm.raiseFmt(.ValueError, "{s} requires closure of length {d}, not {d}", .{ text.slice(vm, vm.heap.field(c.asRef(), vm_mod.C.name).*), nfree, ncells });
    const f = try vm.heap.allocValues(.function, vm.class(.function), Fn.count, .none);
    const v = vm.heap.values(f);
    v[Fn.code_] = c;
    v[Fn.globals] = g;
    v[Fn.defaults] = argdefs;
    v[Fn.kwdefaults] = kwdefaults;
    v[Fn.closure] = if (ncells == 0) .none else closure;
    v[Fn.name] = if (name != .none) name else vm.heap.field(c.asRef(), vm_mod.C.name).*;
    v[Fn.qualname] = if (name != .none) name else vm.heap.field(c.asRef(), vm_mod.C.qualname).*;
    v[Fn.module] = try coll.dictGet(vm, g.asRef(), vm.name(.__name__)) orelse .none;
    assert(vm.heap.kind(f) == .function);
    return .ref(f);
}

/// The builtins dict a function's globals name, as CPython keeps it.
fn functionBuiltins(vm: *Vm, a: Args) Err!Value {
    assert(isKind(vm, a.at(0), .function));
    const g = vm.heap.field(a.at(0).asRef(), Fn.globals).*;
    assert(isKind(vm, g, .dict));
    const b = try coll.dictGet(vm, g.asRef(), vm.name(.__builtins__)) orelse
        try coll.dictGet(vm, vm.roots.modules, try text.intern(vm, "builtins")) orelse return .none;
    if (isKind(vm, b, .module)) return .ref(object.moduleDict(vm, b.asRef()));
    return b;
}

fn functionGlobals(vm: *Vm, a: Args) Err!Value {
    const d = vm.heap.field(a.at(0).asRef(), Fn.globals).asRef();
    return @import("nat_core.zig").globalsOf(vm, d);
}

fn functionClosure(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.closure);
}

fn functionModule(vm: *Vm, a: Args) Err!Value {
    return fnField(vm, a, Fn.module);
}

/// `del f.__module__` leaves None, as CPython's member descriptor reads a cleared slot.
fn functionClearModule(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    const f = a.at(0);
    if (!isKind(vm, f, .function)) return vm.typeError("descriptor applied to the wrong type", .{});
    vm.heap.field(f.asRef(), Fn.module).* = .none;
    return .none;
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

/// `fn_cache_annotations(f, d)`: keep the dict `__annotate__` built, and keep `__annotate__`.
fn fnCacheAnnotations(vm: *Vm, a: Args) Err!Value {
    assert(isKind(vm, a.at(0), .function));
    assert(isKind(vm, a.at(1), .dict));
    vm.heap.field(a.at(0).asRef(), Fn.annotations).* = a.at(1);
    return .none;
}

fn functionAnnotate(vm: *Vm, a: Args) Err!Value {
    assert(isKind(vm, a.at(0), .function));
    const v = vm.heap.field(a.at(0).asRef(), Fn.annotate).*;
    assert(v == .none or v.isRef());
    return v;
}

/// Setting `__annotate__` drops the annotations it built, as CPython does.
/// The new code must have as many free variables as the closure has cells.
fn functionSetCode(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    const c = a.at(1);
    assert(vm.heap.kind(f) == .function);
    if (!isKind(vm, c, .code)) return vm.typeError("__code__ must be set to a code object", .{});
    const nfree = object.tupleLen(vm, vm.heap.field(c.asRef(), vm_mod.C.freevars).asRef());
    const closure = vm.heap.field(f, Fn.closure).*;
    const cells = if (closure == .none) 0 else object.tupleLen(vm, closure.asRef());
    if (nfree != cells) {
        const name = text.slice(vm, vm.heap.field(f, Fn.name).*);
        const fmt = "{s}() requires a code object with {d} free vars, not {d}";
        return vm.raiseFmt(.ValueError, fmt, .{ name, cells, nfree });
    }
    vm.heap.field(f, Fn.code_).* = c;
    return .none;
}

fn functionSetDict(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    assert(vm.heap.kind(f) == .function);
    if (!isKind(vm, a.at(1), .dict)) {
        const got = object.typeName(vm, a.at(1));
        return vm.typeError("__dict__ must be set to a dictionary, not a '{s}'", .{got});
    }
    vm.heap.field(f, Fn.dict).* = a.at(1);
    return .none;
}

fn functionSetAnnotate(vm: *Vm, a: Args) Err!Value {
    if (!isKind(vm, a.at(0), .function)) return vm.typeError("descriptor applied to the wrong type", .{});
    const v = a.at(1);
    if (v != .none and !try object.isCallable(vm, v)) return vm.typeError("__annotate__ must be callable or None", .{});
    const f = a.at(0).asRef();
    vm.heap.field(f, Fn.annotate).* = v;
    if (v != .none) vm.heap.field(f, Fn.annotations).* = .none;
    return .none;
}

/// Setting `__annotations__` drops `__annotate__`, as CPython does.
fn functionSetAnnotations(vm: *Vm, a: Args) Err!Value {
    if (!isKind(vm, a.at(0), .function)) return vm.typeError("descriptor applied to the wrong type", .{});
    const v = a.at(1);
    if (v != .none and !isKind(vm, v, .dict)) return vm.typeError("__annotations__ must be set to a dict object", .{});
    const f = a.at(0).asRef();
    vm.heap.field(f, Fn.annotations).* = v;
    vm.heap.field(f, Fn.annotate).* = .none;
    return .none;
}

fn functionAnnotations(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    const ann = vm.heap.field(f, Fn.annotations).*;
    if (ann == .none and vm.heap.field(f, Fn.annotate).* != .none) {
        return vm.preludeTail("_fn_annotations", &.{a.at(0)});
    }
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
    if (capi.enabled) if (try capi.native(vm, a.at(0), .repr)) |v| return v;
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
    if (capi.enabled) if (try capi.native(vm, a.at(0), .descr_repr)) |v| return v;
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    var b = text.Buf.init(vm);
    defer b.deinit();
    const owner = if (e.owner == .class)
        object.className(vm, vm.class(e.owner.class))
    else
        "object";
    try b.print("<method '{s}' of '{s}' objects>", .{ e.name, owner });
    return b.toStr();
}

fn descriptorQualname(vm: *Vm, a: Args) Err!Value {
    if (capi.enabled) if (try capi.native(vm, a.at(0), .qualname)) |v| return v;
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    var b = text.Buf.init(vm);
    defer b.deinit();
    const owner = if (e.owner == .class)
        object.className(vm, vm.class(e.owner.class))
    else
        "object";
    try b.print("{s}.{s}", .{ owner, e.name });
    return b.toStr();
}

fn descriptorObjclass(vm: *Vm, a: Args) Err!Value {
    if (capi.enabled) if (try capi.native(vm, a.at(0), .objclass)) |v| return v;
    const e = natives.all[@intCast(vm.heap.field(a.at(0).asRef(), 0).asSmall())];
    // A method of the `_native` module belongs to no builtin class and reports `object`.
    if (e.owner != .class) return .ref(vm.class(.object));
    return .ref(vm.class(e.owner.class));
}

/// `descr.__get__(obj, owner=None)`: the method bound to `obj`, or the descriptor itself for
/// a class, as CPython's `method_get` behind `wrap_descr_get`.
fn descriptorGet(vm: *Vm, a: Args) Err!Value {
    if (a.count() < 2 or a.count() > 3) {
        return vm.typeError("expected 1 or 2 arguments, got {d}", .{a.count() -| 1});
    }
    const d = a.at(0);
    const obj = a.at(1);
    const owner = if (a.count() > 2) a.at(2) else Value.none;
    if (obj == .none) {
        if (owner == .none) return vm.typeError("__get__(None, None) is invalid", .{});
        return d;
    }
    const cls = (try descriptorObjclass(vm, a)).asRef();
    if (!object.isInstance(vm, obj, cls)) {
        const idx: u32 = @intCast(vm.heap.field(d.asRef(), 0).asSmall());
        if (capi.enabled and capi.isC(idx)) {
            return vm.typeError("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{
                capi.name(vm, idx), object.className(vm, cls), object.typeName(vm, obj),
            });
        }
        return vm.typeError("descriptor '{s}' for '{s}' objects doesn't apply to a '{s}' object", .{
            natives.all[idx].name, object.className(vm, cls), object.typeName(vm, obj),
        });
    }
    return object.bindNative(vm, d, obj);
}

fn builtinName(vm: *Vm, a: Args) Err!Value {
    if (capi.enabled) if (try capi.native(vm, a.at(0), .name)) |v| return v;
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

/// `throw`: as `genThrow`, after a DeprecationWarning for the `(type, exc, tb)` signature,
/// which CPython issues for any second argument. The prelude warns and calls `_throw`.
fn genThrowWarn(vm: *Vm, a: Args) Err!Value {
    if (a.count() <= 2 or a.count() > 4) return genThrow(vm, a);
    _ = try genSelf(vm, a);
    assert(a.count() >= 3);
    var buf: [3]Value = undefined;
    for (buf[0 .. a.count() - 1], 1..) |*v, i| v.* = a.at(i);
    const rest = try object.newTuple(vm, buf[0 .. a.count() - 1]);
    return vm.preludeTail("_gen_throw_warn", &.{ a.at(0), rest });
}

/// `throw(exc)`: raise `exc` inside the generator at its yield, as if the yield raised it.
/// The exception descends a chain of suspended generators in `yield from` or `await`, and a
/// delegate past them takes it through the prelude's `_gen_throw_yf`, as CPython's
/// `_gen_throw` offers it to the delegate's `close` or `throw` with the arguments as given.
fn genThrow(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    if (a.count() < 2) return vm.typeError("throw expected at least 1 argument, got 0", .{});
    if (a.count() > 4) return vm.typeError("throw expected at most 3 arguments, got {d}", .{a.count() - 1});
    const yf = throwTarget(vm, g, a.at(1));
    if (yf != .none) {
        var buf: [3]Value = undefined;
        for (buf[0 .. a.count() - 1], 1..) |*v, i| v.* = a.at(i);
        const rest = try object.newTuple(vm, buf[0 .. a.count() - 1]);
        const f = try vm.preludeValue("_gen_throw_yf");
        const via = try call_mod.prepare(vm, f, .empty, &.{ yf, rest }, .none);
        assert(via == .value);
        // The arguments as given decide the walk in `Vm.delegateThrow`, and only a marker
        // stands in for None, since `throw_into` set to None delivers nothing.
        return enterThrown(vm, g, if (a.at(1) == .none) .false else a.at(1), via.value);
    }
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
    return enterThrown(vm, g, exc, .none);
}

/// Resume generator `g`, created or suspended, with `exc` thrown at its yield, which
/// `Vm.enter` delivers down its delegation chain. When `via` is a `_gen_throw_yf` generator, it runs in place of
/// the raise, and `exc` holds the first argument of `throw` only to steer the walk.
fn enterThrown(vm: *Vm, g: u32, exc: Value, via: Value) Err!Value {
    assert(vm.heap.field(g, G.state).asSmall() != call_mod.running);
    assert(vm.heap.field(g, G.state).asSmall() != call_mod.closed);
    assert(exc != .none);
    const frame = vm.heap.field(g, G.frame).asRef();
    vm.heap.field(g, G.state).* = Value.small(call_mod.running).?;
    vm.setFrameInt(frame, F.mode, @backingInt(vm_mod.Mode.gen_call));
    call_mod.enterExcState(vm, g, frame);
    vm.throw_into = exc;
    vm.throw_via = via;
    vm.tail_frame = frame;
    return error.TailCall;
}

/// The delegate that takes a `throw` of `typ` into `g` through Python code: the delegate of
/// the innermost frame `Vm.delegateThrow` reaches, unless that frame delegates to nothing.
/// The walk takes the same steps as `Vm.delegateThrow`, so both stop at the same frame.
fn throwTarget(vm: *Vm, g: u32, typ: Value) Value {
    if (vm.heap.field(g, G.state).asSmall() != call_mod.suspended) return .none;
    const closing = vm.throwCloses(typ);
    var frame = vm.heap.field(g, G.frame).asRef();
    var depth: u32 = vm.depth + 1;
    while (depth + 1 < vm_mod.max_depth) : (depth += 1) {
        const it = vm.delegateOf(frame);
        if (it == .none or !vm.throwDescends(it, closing)) return it;
        frame = vm.heap.field(it.asRef(), G.frame).asRef();
    }
    return .none;
}

/// `MethodType(function, instance)`: a method that calls `function` with `instance` first.
fn methodNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 3) return vm.typeError("method expected 2 arguments, got {d}", .{a.count() -| 1});
    if (!(try object.isCallable(vm, a.at(1)))) return vm.typeError("first argument must be callable", .{});
    if (a.at(2) == .none) return vm.typeError("instance must not be None", .{});
    return object.bindMethod(vm, a.at(1), a.at(2));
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

fn genSuspended(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    assert(vm.heap.kind(g) == .generator);
    return .boolean(vm.heap.field(g, G.state).asSmall() == call_mod.suspended);
}

/// `gi_yieldfrom`: the iterator that a suspended `yield from` or `await` delegates to, or
/// None. The delegation loop suspends with the iterator on top of the stack and a `jump`
/// back to its `send` at the frame's next instruction.
fn genYieldfrom(vm: *Vm, a: Args) Err!Value {
    const g = try genSelf(vm, a);
    if (vm.heap.field(g, G.state).asSmall() != call_mod.suspended) return .none;
    return vm.delegateOf(vm.heap.field(g, G.frame).asRef());
}

fn genState(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), G.state).*;
}

/// `sum` over an exact list or tuple of ints, bools and floats from an int or float start,
/// in the steps CPython's `builtin_sum_impl` takes: a machine-integer total, then once a
/// float appears, Neumaier's compensated float total. Returns None for any other input or
/// an integer overflow, and the caller then sums generically from the start.
fn sumItems(vm: *Vm, a: Args) Err!Value {
    const o = a.at(0);
    if (!o.isRef()) return .none;
    const cls = vm.heap.header(o.asRef()).cls;
    const items = if (cls == vm.class(.list)) coll.listItems(vm, o.asRef()) else if (cls == vm.class(.tuple)) object.tupleItems(vm, o.asRef()) else return .none;
    try vm.charge(items.len / 16 + 1);
    const start = a.at(1);
    var i: usize = 0;
    var f: f64 = 0;
    if (start.isSmall()) {
        var total: i64 = start.asSmall();
        while (i < items.len) : (i += 1) {
            const n = sumInt(items[i]) orelse break;
            const r = @addWithOverflow(total, n);
            if (r[1] != 0) return .none;
            total = r[0];
        }
        if (i == items.len) return num.fromI64(vm, total);
        if (!items[i].isFloat()) return .none;
        f = @as(f64, @floatFromInt(total)) + items[i].asFloat();
        i += 1;
    } else if (start.isFloat()) {
        f = start.asFloat();
    } else return .none;
    var c: f64 = 0;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        const x: f64 = if (item.isFloat()) item.asFloat() else @floatFromInt(sumInt(item) orelse return .none);
        const t = f + x;
        if (@abs(f) >= @abs(x)) c += (f - t) + x else c += (x - t) + f;
        f = t;
    }
    assert(i == items.len);
    // Adding the compensation must not turn an infinite or overflowed total into a NaN.
    if (c != 0 and std.math.isFinite(c)) f += c;
    return Value.float(f);
}

/// An int or bool item as a machine integer, or null.
fn sumInt(v: Value) ?i64 {
    if (v.isSmall()) return v.asSmall();
    if (v == .true) return 1;
    if (v == .false) return 0;
    return null;
}

fn genClose(vm: *Vm, a: Args) Err!Value {
    const state = vm.heap.field(a.at(0).asRef(), G.state).asSmall();
    if (state == call_mod.running) return vm.raiseMsg(.ValueError, "generator already executing");
    vm.heap.field(a.at(0).asRef(), G.state).* = Value.small(call_mod.closed).?;
    return .none;
}

// Descriptors. A property holds fget, fset, fdel and doc. A static or class method holds its
// function and a dict.

fn propertyNew(vm: *Vm, a: Args) Err!Value {
    return newProperty(vm, a.at(0).asRef());
}

/// A property of class `cls` with no functions. An instance of a subclass also holds a
/// dict, as in CPython.
fn newProperty(vm: *Vm, cls: u32) Err!Value {
    const sub = cls != vm.class(.property);
    const p = try vm.heap.allocValues(.property, cls, if (sub) 6 else 5, .none);
    if (sub) vm.heap.header(p).flags |= heap_mod.has_dict;
    assert(vm.heap.values(p).len >= 5);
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
    if (a.count() != 3) {
        // CPython's message starts with a space, where the name of a slot is missing.
        return vm.typeError(" expected 2 arguments, got {d}", .{a.count() - 1});
    }
    const fset = vm.heap.field(a.at(0).asRef(), 1).*;
    if (fset == .none) return vm.raiseMsg(.AttributeError, "property has no setter");
    return vm.tailCall(fset, &.{ a.at(1), a.at(2) }, .none);
}

fn propertyDelete(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("expected 1 argument, got {d}", .{a.count() - 1});
    const fdel = vm.heap.field(a.at(0).asRef(), 2).*;
    if (fdel == .none) return vm.raiseMsg(.AttributeError, "property has no deleter");
    return vm.tailCall(fdel, &.{a.at(1)}, .none);
}

fn propertyCopy(vm: *Vm, a: Args, slot: u32) Err!Value {
    assert(slot < 3);
    if (a.count() != 2) {
        const names = [_][]const u8{ "getter", "setter", "deleter" };
        const format = "property.{s}() takes exactly one argument ({d} given)";
        return vm.typeError(format, .{ names[slot], a.count() - 1 });
    }
    const old = a.at(0).asRef();
    const p = (try newProperty(vm, object.classOf(vm, a.at(0)))).asRef();
    @memcpy(vm.heap.values(p)[0..5], vm.heap.values(old)[0..5]);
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

/// `getset_new(name, owner, fget, fset, fdel)`: a getset descriptor of `owner`'s attribute.
fn getsetNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 5) return vm.typeError("getset_new expects 5 arguments", .{});
    if (!text.isStr(vm, a.at(0))) return vm.typeError("getset_new needs a name", .{});
    if (!object.isClass(vm, a.at(1))) return vm.typeError("getset_new needs a class", .{});
    const p = try vm.heap.allocValues(.property, vm.class(.getset_descriptor), 5, .none);
    vm.heap.field(p, 0).* = a.at(2);
    vm.heap.field(p, 1).* = a.at(3);
    vm.heap.field(p, 2).* = a.at(4);
    vm.heap.field(p, 3).* = a.at(1);
    vm.heap.field(p, 4).* = a.at(0);
    return .ref(p);
}

/// A class keeps its names in a dict of its own, which only `type.__dict__` shows.
fn classDictRefused(vm: *Vm) Err {
    return vm.raiseMsg(.AttributeError, "attribute '__dict__' of 'type' objects is not writable");
}

/// The getter of the `__dict__` descriptor: the instance dict, created on first read.
fn instanceDict(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("descriptor '__dict__' expects one object", .{});
    if (object.isClass(vm, a.at(0))) return classDictRefused(vm);
    const d = try object.ensureDict(vm, a.at(0)) orelse {
        const shown = object.typeName(vm, a.at(0));
        return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '__dict__'", .{shown});
    };
    assert(d != 0);
    return .ref(d);
}

/// The setter of the `__dict__` descriptor, which takes only a dict.
fn instanceDictSet(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("descriptor '__dict__' expects an object and a value", .{});
    if (object.isClass(vm, a.at(0))) return classDictRefused(vm);
    if (try object.setInstanceDict(vm, a.at(0), a.at(1))) return .none;
    const shown = object.typeName(vm, a.at(0));
    return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '__dict__'", .{shown});
}

/// The deleter of the `__dict__` descriptor: the next read finds an empty dict.
fn instanceDictDel(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("descriptor '__dict__' expects one object", .{});
    if (object.isClass(vm, a.at(0))) return classDictRefused(vm);
    const fresh = try coll.newDict(vm, 0);
    if (try object.setInstanceDict(vm, a.at(0), fresh)) return .none;
    const shown = object.typeName(vm, a.at(0));
    return vm.raiseFmt(.AttributeError, "'{s}' object has no attribute '__dict__'", .{shown});
}

/// The getter of the `__weakref__` descriptor. No weak reference list is kept per object.
fn instanceWeakref(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("descriptor '__weakref__' expects one object", .{});
    assert(a.count() == 1);
    return .none;
}

/// `__qualname__`: the owner's qualified name and the attribute's name.
fn getsetQualname(vm: *Vm, a: Args) Err!Value {
    if (!isKind(vm, a.at(0), .property)) return vm.typeError("descriptor needs a getset_descriptor", .{});
    return vm.preludeTail("_getset_qualname", &.{a.at(0)});
}

/// `__objclass__`: the class whose attribute the descriptor is, kept in the doc slot.
fn getsetObjclass(vm: *Vm, a: Args) Err!Value {
    if (!isKind(vm, a.at(0), .property)) return vm.typeError("descriptor needs a getset_descriptor", .{});
    return vm.heap.field(a.at(0).asRef(), 3).*;
}

fn getsetRepr(vm: *Vm, a: Args) Err!Value {
    if (!isKind(vm, a.at(0), .property)) return vm.typeError("descriptor needs a getset_descriptor", .{});
    const p = a.at(0).asRef();
    const name = vm.heap.field(p, 4).*;
    const owner = vm.heap.field(p, 3).*;
    if (!(name.isRef() and vm.heap.kind(name.asRef()) == .str) or !object.isClass(vm, owner)) return text.newStr(vm, "<getset_descriptor object>");
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "<attribute '{s}' of '{s}' objects>", .{ text.slice(vm, name), object.className(vm, owner.asRef()) }) catch return text.newStr(vm, "<getset_descriptor object>");
    return text.newStr(vm, msg);
}

/// `__name__`: the name `__set_name__` stored in the fifth slot, else the getter's name.
fn propertyName(vm: *Vm, a: Args) Err!Value {
    const p = a.at(0).asRef();
    assert(vm.heap.kind(p) == .property);
    const name = vm.heap.field(p, 4).*;
    if (name != .none) return name;
    const fget = vm.heap.field(p, 0).*;
    if (fget == .none) {
        return vm.raiseMsg(.AttributeError, "'property' object has no attribute '__name__'");
    }
    return vm.preludeTail("_property_fget_name", &.{fget});
}

fn propertySetName(vm: *Vm, a: Args) Err!Value {
    const p = a.at(0).asRef();
    assert(vm.heap.kind(p) == .property);
    assert(a.count() == 2);
    vm.heap.field(p, 4).* = a.at(1);
    return .none;
}

fn propertySetNameHook(vm: *Vm, a: Args) Err!Value {
    const p = a.at(0).asRef();
    assert(vm.heap.kind(p) == .property);
    if (a.count() != 3) {
        const msg = "__set_name__() takes 2 positional arguments but {d} were given";
        return vm.typeError(msg, .{a.count() - 1});
    }
    vm.heap.field(p, 4).* = a.at(2);
    return .none;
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

fn staticNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("staticmethod expected 1 argument, got {d}", .{a.count() - 1});
    const s = try vm.heap.allocValues(.staticmethod, a.at(0).asRef(), 2, .none);
    vm.heap.header(s).flags |= heap_mod.has_dict;
    vm.heap.field(s, 0).* = a.at(1);
    return .ref(s);
}

fn staticGet(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), 0).*;
}

fn classmethodNew(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("classmethod expected 1 argument, got {d}", .{a.count() - 1});
    const s = try vm.heap.allocValues(.classmethod, a.at(0).asRef(), 2, .none);
    vm.heap.header(s).flags |= heap_mod.has_dict;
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

/// `__dict__` of a static or class method: its second slot, made on first read.
fn wrappedDict(vm: *Vm, a: Args) Err!Value {
    const w = a.at(0).asRef();
    assert(vm.heap.kind(w) == .staticmethod or vm.heap.kind(w) == .classmethod);
    if (vm.heap.field(w, 1).* == .none) {
        const d = try coll.newDict(vm, 0);
        vm.heap.field(w, 1).* = d;
    }
    assert(isKind(vm, vm.heap.field(w, 1).*, .dict));
    return vm.heap.field(w, 1).*;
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

/// `freeze_class(cls)`: make assignment to the attributes of `cls` fail, as on a C module's
/// type. Returns `cls`, so a decorator can apply it.
fn freezeClass(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !object.isClass(vm, a.at(0))) return vm.typeError("freeze_class() takes a class", .{});
    const f = vm.heap.field(a.at(0).asRef(), vm_mod.K.layout);
    assert(f.isSmall());
    f.* = Value.small(f.asSmall() | vm_mod.immutable_class).?;
    assert(object.isImmutableClass(vm, a.at(0).asRef()));
    return a.at(0);
}

/// `class_layout(cls)`: the class's layout word, its instance kind and the flag bits above it.
fn classLayout(vm: *Vm, a: Args) Err!Value {
    const cls = a.at(0);
    assert(a.count() == 1);
    if (!object.isClass(vm, cls)) return vm.typeError("class_layout() requires a class", .{});
    const layout = vm.heap.field(cls.asRef(), vm_mod.K.layout).*;
    assert(layout.isSmall());
    return layout;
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
    // A module that importlib loaded describes itself by its spec, as CPython's.
    if (try coll.dictGet(vm, d, vm.name(.__spec__))) |spec| if (spec != .none) {
        return vm.tailCall(try vm.preludeValue("_module_repr_spec"), &.{ a.at(0), spec }, .none);
    };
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

/// `cell([contents])`: a new cell, empty without an argument.
fn cellClear(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    // Deleting the contents of an empty cell succeeds, as in CPython 3.15.
    vm.heap.field(a.at(0).asRef(), 0).* = .empty;
    return .none;
}

/// `CellType(contents)`, a cell that holds `contents`, or an empty one.
fn cellNew(vm: *Vm, a: Args) Err!Value {
    assert(a.count() >= 1);
    if (a.names.len > 0) return vm.typeError("cell() takes no keyword arguments", .{});
    if (a.count() > 2) {
        return vm.typeError("cell expected at most 1 argument, got {d}", .{a.count() - 1});
    }
    const c = try vm.heap.allocValues(.cell, vm.class(.cell), 1, .empty);
    if (a.count() == 2) vm.heap.field(c, 0).* = a.at(1);
    assert(vm.heap.kind(c) == .cell);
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

fn codeConsts(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.consts);
}

fn codeNames(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.names);
}

fn codeFreevars(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.freevars);
}

fn codeCellvars(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.cellvars);
}

fn codeNlocals(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.nlocals);
}

fn codePosonly(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.posonly);
}

fn codeKwonly(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.kwonly);
}

fn codeStacksize(vm: *Vm, a: Args) Err!Value {
    return codeField(vm, a, C.stacksize);
}

/// `co_code`: a copy of the code's bytecode, which is this interpreter's own encoding.
fn codeBytes(vm: *Vm, a: Args) Err!Value {
    const c = a.at(0).asRef();
    assert(vm.heap.kind(c) == .code);
    const n = vm.heap.data(vm.heap.field(c, C.bytecode).asRef()).len;
    const out = try @import("seq.zig").newBytesLen(vm, n);
    const src = vm.heap.data(vm.heap.field(c, C.bytecode).asRef());
    assert(src.len == n);
    @memcpy(vm.heap.data(out.asRef()), src);
    return out;
}

fn readU32(bytes: []const u8, at: usize) u32 {
    assert(at + 4 <= bytes.len);
    assert(at % 4 == 0);
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

/// `code_lines(code)`: the line table as a list of (start, end, line) tuples over bytecode
/// offsets, without empty ranges. Offsets before the first entry belong to the first line.
fn codeLines(vm: *Vm, a: Args) Err!Value {
    const c = a.at(0).asRef();
    assert(vm.heap.kind(c) == .code);
    const size: u32 = @intCast(vm.heap.data(vm.heap.field(c, C.bytecode).asRef()).len);
    const count: u32 = @intCast(vm.heap.data(vm.heap.field(c, C.lines).asRef()).len / 8);
    const out = try coll.newList(vm, &.{});
    var start: u32 = 0;
    var line: Value = vm.heap.field(c, C.first_line).*;
    var i: u32 = 0;
    while (i <= count) : (i += 1) {
        const table = vm.heap.data(vm.heap.field(c, C.lines).asRef());
        const end: u32 = if (i < count) @min(readU32(table, i * 8), size) else size;
        if (end > start) {
            const t = try object.newTuple(vm, &.{
                Value.small(start).?, Value.small(end).?, line,
            });
            try coll.listAppend(vm, out.asRef(), t);
            start = end;
        }
        if (i < count) line = Value.small(readU32(table, i * 8 + 4)).?;
    }
    assert(start == size);
    return out;
}

/// The flags that decide how a frame of the code is laid out and runs.
const layout_flags = code_mod.flags.optimized | code_mod.flags.newlocals | code_mod.flags.varargs |
    code_mod.flags.varkeywords | code_mod.flags.class_body | code_mod.flags.module;
/// The flags that make a call return a generator, which `yield` relies on.
const suspend_flags = code_mod.flags.generator | code_mod.flags.coroutine | code_mod.flags.async_generator;

/// Raises ValueError or TypeError for a replacement that the code's instructions cannot run
/// with: another number of names or constants, a name that is no str, or a constant or flag
/// that changes what an instruction or a call reads.
fn checkReplacement(vm: *Vm, src: u32, a: Args) Err!void {
    const line = a.at(4);
    if (line != .none and (line.asSmall() < 0 or line.asSmall() > std.math.maxInt(i32))) {
        return vm.raiseMsg(.ValueError, "co_firstlineno must be a positive integer");
    }
    if (a.at(5) != .none) {
        const flags = a.at(5).asSmall();
        if (flags < 0 or flags > std.math.maxInt(i32)) {
            return vm.raiseMsg(.ValueError, "code: co_flags out of range");
        }
        const old = vm.codeInt(src, C.flags);
        const new: u32 = @intCast(flags);
        const lost = old & suspend_flags & ~new;
        if ((old ^ new) & layout_flags != 0 or lost != 0) {
            return vm.raiseMsg(.ValueError, "replace() cannot change these co_flags");
        }
    }
    for ([_]struct { u32, u32 }{ .{ 6, C.consts }, .{ 7, C.names }, .{ 8, C.varnames } }) |pair| {
        const given = a.at(pair[0]);
        if (given == .none) continue;
        const new = object.tupleItems(vm, given.asRef());
        const old = object.tupleItems(vm, vm.heap.field(src, pair[1]).asRef());
        if (new.len != old.len) return vm.raiseMsg(.ValueError, "replace() cannot change a length");
        for (new, old) |n, o| {
            const constant = pair[1] == C.consts;
            if (if (constant) sameShape(vm, n, o) else text.isExactStr(vm, n)) continue;
            return vm.typeError("replace() cannot put a {s} there", .{object.typeName(vm, n)});
        }
    }
}

/// Whether the constant `new` can stand where `old` does. Code must take the same variables
/// from the function that makes it.
fn sameShape(vm: *Vm, new: Value, old: Value) bool {
    const n = constShape(vm, new);
    const o = constShape(vm, old);
    if (o == .other) return true;
    if (o == .names) return n == .names and n.names == o.names;
    if (n != .code) return false;
    const free = vm.heap.field(new.asRef(), C.freevars).asRef();
    const held = vm.heap.field(old.asRef(), C.freevars).asRef();
    const flags = vm.codeInt(new.asRef(), C.flags) ^ vm.codeInt(old.asRef(), C.flags);
    return flags & layout_flags == 0 and
        object.tupleLen(vm, free) == object.tupleLen(vm, held);
}

/// `code_replace(code, name, qualname, filename, firstlineno, flags, consts, names,
/// varnames)`: a copy of the code with each argument that is not None in place of its field.
/// A new first line shifts every line, and new flags reach the layout the machine reads.
fn codeReplace(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 9);
    const src = a.at(0).asRef();
    assert(vm.heap.kind(src) == .code);
    try checkReplacement(vm, src, a);
    const c = try vm.heap.allocValues(.code, vm.class(.code), C.count, .none);
    const n: u32 = @intCast(vm.heap.data(vm.heap.field(src, C.lines).asRef()).len);
    const lines = try vm.heap.newRaw(.raw, 0, n);
    @memcpy(vm.heap.values(c), vm.heap.values(src));
    @memcpy(vm.heap.data(lines), vm.heap.data(vm.heap.field(src, C.lines).asRef()));
    const f = vm.heap.values(c);
    if (a.at(1) != .none) f[C.name] = a.at(1);
    if (a.at(2) != .none) f[C.qualname] = a.at(2);
    if (a.at(3) != .none) f[C.filename] = a.at(3);
    if (a.at(4) != .none) {
        const shift: i64 = a.at(4).asSmall() - f[C.first_line].asSmall();
        f[C.first_line] = a.at(4);
        const table = vm.heap.data(lines);
        var i: u32 = 0;
        while (i + 8 <= n) : (i += 8) {
            const line: i64 = readU32(table, i + 4);
            const moved: u32 = @intCast(std.math.clamp(line + shift, 1, std.math.maxInt(i32)));
            std.mem.writeInt(u32, table[i + 4 ..][0..4], moved, .little);
        }
    }
    f[C.lines] = .ref(lines);
    if (a.at(6) != .none) f[C.consts] = a.at(6);
    if (a.at(7) != .none) f[C.names] = a.at(7);
    if (a.at(8) != .none) f[C.varnames] = a.at(8);
    if (a.at(5) != .none) {
        const flags: u32 = @intCast(a.at(5).asSmall());
        const layout = try vm.heap.newRaw(.raw, 0, @sizeOf(code_mod.Layout));
        const old = vm.heap.data(vm.heap.field(src, C.layout).asRef());
        var lay = std.mem.bytesToValue(code_mod.Layout, old[0..@sizeOf(code_mod.Layout)]);
        lay.flags = flags;
        @memcpy(vm.heap.data(layout), std.mem.asBytes(&lay));
        const g = vm.heap.values(c);
        g[C.flags] = a.at(5);
        g[C.layout] = .ref(layout);
    }
    return .ref(c);
}

/// The code fields `marshal` writes, which hold a raw cell.
const raw_code_fields = [_]u32{ C.bytecode, C.lines, C.cell_params, C.layout };

fn isRawCodeField(i: u32) bool {
    return std.mem.indexOfScalar(u32, &raw_code_fields, i) != null;
}

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

fn badParts(vm: *Vm) Err {
    return vm.raiseMsg(.ValueError, "bad marshal data (code fields)");
}

/// How deep code nests in the constants of other code. The parser's own bound is lower.
const max_code_depth = 100;

/// Adds to `h` what the instructions of a code object rely on: its fields as `codeParts`
/// lists them, except names and constants, which count by kind. A constant that is code is
/// part of its parent, since `make_function` reads its layout.
fn hashShape(vm: *Vm, h: *HmacSha256, fields: []const Value) Err!void {
    // The constants left to read of each code object on the path to the current one.
    var stack: [max_code_depth][]const Value = undefined;
    stack[0] = try hashFields(vm, h, fields);
    var n: u32 = 1;
    while (n > 0) {
        assert(n <= stack.len);
        const left = &stack[n - 1];
        if (left.len == 0) {
            n -= 1;
            continue;
        }
        const v = left.*[0];
        left.* = left.*[1..];
        try hashConst(vm, h, v);
        if (!isKind(vm, v, .code)) continue;
        if (n == stack.len) return vm.raiseMsg(.ValueError, "code nests too deep");
        stack[n] = try hashFields(vm, h, vm.heap.values(v.asRef()));
        n += 1;
    }
}

/// Adds a code object's own fields and how many constants it has, and returns the constants.
fn hashFields(vm: *Vm, h: *HmacSha256, f: []const Value) Err![]const Value {
    assert(f.len >= C.count);
    try vm.charge(1);
    for (f[0..C.count], 0..) |v, i| {
        if (i != C.consts) try hashField(vm, h, v);
    }
    const consts = object.tupleItems(vm, f[C.consts].asRef());
    var word: [8]u8 = undefined;
    std.mem.writeInt(u64, &word, consts.len, .little);
    h.update(&word);
    return consts;
}

/// Adds one field: a raw cell or bytes by content, a tuple of names by length and an int by
/// value. The names and the file name count only as str.
fn hashField(vm: *Vm, h: *HmacSha256, v: Value) Err!void {
    var word: [9]u8 = @splat(0);
    var data: []const u8 = "";
    if (v.isSmall()) {
        word[0] = 1;
        std.mem.writeInt(i64, word[1..9], v.asSmall(), .little);
    } else if (text.isStr(vm, v)) {
        word[0] = 2;
    } else if (isKind(vm, v, .tuple)) {
        word[0] = 3;
        const items = object.tupleItems(vm, v.asRef());
        for (items) |x| if (!text.isStr(vm, x)) return badParts(vm);
        std.mem.writeInt(u64, word[1..9], items.len, .little);
    } else if (isKind(vm, v, .raw) or isKind(vm, v, .bytes)) {
        word[0] = 4;
        data = vm.heap.data(v.asRef());
        std.mem.writeInt(u64, word[1..9], data.len, .little);
        try vm.charge(data.len / 64 + 1);
    } else if (v != .none) return badParts(vm);
    h.update(&word);
    h.update(data);
}

/// The kinds of a constant that an instruction may read without a check.
const ConstShape = union(enum) { code, names: u32, other };

/// The shape of a constant: code, the names of a call's keywords or a class pattern's
/// attributes, or a value that instructions only push.
fn constShape(vm: *Vm, v: Value) ConstShape {
    if (isKind(vm, v, .code)) return .code;
    if (!isKind(vm, v, .tuple)) return .other;
    const items = object.tupleItems(vm, v.asRef());
    if (items.len == 0) return .other;
    for (items) |x| if (!text.isStr(vm, x)) return .other;
    return .{ .names = @intCast(items.len) };
}

fn hashConst(vm: *Vm, h: *HmacSha256, v: Value) Err!void {
    var word: [5]u8 = @splat(0);
    const shape = constShape(vm, v);
    word[0] = @backingInt(std.meta.activeTag(shape));
    if (shape == .names) std.mem.writeInt(u32, word[1..5], shape.names, .little);
    h.update(&word);
}

/// The tag that lets `code_make` accept a code object's parts: an HMAC under a key the
/// machine draws once and no guest can read. Null when the host supplies no entropy.
fn codeTag(vm: *Vm, fields: []const Value) Err!?[HmacSha256.mac_length]u8 {
    if (vm.code_key == null) {
        const host = vm.host orelse return null;
        var key: [32]u8 = undefined;
        if (!host.entropy(host.context, &key)) return null;
        vm.code_key = key;
    }
    var h = HmacSha256.init(&vm.code_key.?);
    try hashShape(vm, &h, fields);
    var tag: [HmacSha256.mac_length]u8 = undefined;
    h.final(&tag);
    return tag;
}

/// `code_parts(code)`: a tuple of the code's fields, with each raw cell as bytes, then the
/// tag of their shape.
fn codeParts(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    const c = a.at(0).asRef();
    assert(vm.heap.kind(c) == .code);
    const tag = try codeTag(vm, vm.heap.values(c));
    const sealed: Value = if (tag) |*bytes| try seq.newBytes(vm, bytes) else .none;
    const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), C.count + 1, .none);
    vm.heap.values(t)[C.count] = sealed;
    for (0..C.count) |i| {
        const idx: u32 = @intCast(i);
        const f = vm.heap.field(c, idx).*;
        vm.heap.values(t)[i] = if (isRawCodeField(idx) and f != .none) try seq.newBytes(vm, vm.heap.data(f.asRef())) else f;
    }
    assert(vm.heap.values(t).len == C.count + 1);
    return .ref(t);
}

/// `code_make(parts)`: the code object `code_parts` described. `marshal` passes only parts
/// that this process wrote, which an authentication tag proves.
fn codeMake(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    const t = a.at(0);
    if (!isKind(vm, t, .tuple)) return badParts(vm);
    if (object.tupleLen(vm, t.asRef()) != C.count + 1) return badParts(vm);
    for (raw_code_fields) |i| {
        const f = object.tupleItems(vm, t.asRef())[i];
        if (!isKind(vm, f, .bytes)) return badParts(vm);
    }
    const fields = object.tupleItems(vm, t.asRef());
    if (!isKind(vm, fields[C.consts], .tuple)) return badParts(vm);
    // Instructions trust their code, so only parts that `code_parts` wrote make a code object.
    const tag = try codeTag(vm, fields[0..C.count]);
    const given = fields[C.count];
    const ours = tag != null and isKind(vm, given, .bytes) and
        std.mem.eql(u8, &tag.?, seq.bytesOf(vm, given));
    if (!ours) {
        return vm.raiseMsg(.ValueError, "bad marshal data (code from another process)");
    }
    const lay = seq.bytesOf(vm, object.tupleItems(vm, t.asRef())[C.layout]);
    if (lay.len != @sizeOf(code_mod.Layout)) return vm.raiseMsg(.ValueError, "bad marshal data (code layout)");
    var raws: [raw_code_fields.len]u32 = undefined;
    for (raw_code_fields, 0..) |i, k| {
        const n: u32 = @intCast(seq.bytesOf(vm, object.tupleItems(vm, t.asRef())[i]).len);
        raws[k] = try vm.heap.newRaw(.raw, 0, n);
    }
    const c = try vm.heap.allocValues(.code, vm.class(.code), C.count, .none);
    @memcpy(vm.heap.values(c), object.tupleItems(vm, t.asRef())[0..C.count]);
    for (raw_code_fields, 0..) |i, k| {
        @memcpy(vm.heap.data(raws[k]), seq.bytesOf(vm, object.tupleItems(vm, t.asRef())[i]));
        vm.heap.values(c)[i] = .ref(raws[k]);
    }
    return .ref(c);
}

fn tbLineno(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.line).*;
}

fn tbNext(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.next).*;
}

/// `tb_next` assignment: a traceback or None, refused when the chain would reach the
/// receiver. The walk ends at None, and each step moves to a distinct older link.
fn tbSetNext(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 2);
    const tb = a.at(0);
    const next = a.at(1);
    if (next != .none and object.classOf(vm, next) != vm.class(.traceback)) {
        const got = object.typeName(vm, next);
        return vm.typeError("expected traceback object, got '{s}'", .{got});
    }
    var cursor = next;
    while (cursor != .none) {
        if (cursor.asRef() == tb.asRef()) return vm.raiseMsg(.ValueError, "traceback loop detected");
        cursor = vm.heap.field(cursor.asRef(), object.TB.next).*;
    }
    vm.heap.field(tb.asRef(), object.TB.next).* = next;
    return .none;
}

fn tbFrame(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), object.TB.frame).*;
}

/// `tb_lasti` and `f_lasti`: -1, which CPython uses for a frame without an instruction
/// offset, since the code keeps lines and not column positions.
fn noInstruction(vm: *Vm, a: Args) Err!Value {
    _ = vm;
    _ = a;
    return Value.small(-1).?;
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

/// `f_lasti`: the offset of the instruction the frame runs.
fn frameLasti(vm: *Vm, a: Args) Err!Value {
    return Value.small(vm.frameInt(a.at(0).asRef(), F.pc)).?;
}

fn frameCode(vm: *Vm, a: Args) Err!Value {
    return vm.heap.field(a.at(0).asRef(), F.code_).*;
}

fn frameGlobals(vm: *Vm, a: Args) Err!Value {
    return @import("nat_core.zig").globalsOf(vm, vm.heap.field(a.at(0).asRef(), F.globals).asRef());
}

fn frameLocals(vm: *Vm, a: Args) Err!Value {
    return @import("nat_core.zig").localsOf(vm, a.at(0).asRef());
}

/// `f_generator`: the generator or coroutine that owns the frame, or None.
fn frameGenerator(vm: *Vm, a: Args) Err!Value {
    const f = a.at(0).asRef();
    assert(vm.heap.kind(f) == .frame);
    const g = vm.heap.field(f, F.gen).*;
    assert(g == .none or vm.heap.kind(g.asRef()) == .generator);
    return g;
}

/// `f_back`: the calling frame, past the prelude's frames, which stand where CPython runs C
/// code that leaves no frame.
fn frameBack(vm: *Vm, a: Args) Err!Value {
    var back = vm.heap.field(a.at(0).asRef(), F.back).*;
    while (back != .none and vm.heap.field(back.asRef(), F.globals).asRef() == vm.roots.prelude) {
        back = vm.heap.field(back.asRef(), F.back).*;
    }
    if (back != .none) vm.heap.header(back.asRef()).flags |= heap_mod.escaped;
    assert(back == .none or vm.heap.kind(back.asRef()) == .frame);
    return back;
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
        .dict => if (coll.dictLen(vm, c) != 0) try coll.dictCandidates(vm, c, want, out.asRef()),
        .set, .frozenset => try coll.setCandidates(vm, c, want, out.asRef()),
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

/// `thread_frame(function, args)`: the frame that calls `function(*args)`, prepared but not
/// entered, for a new thread's record. A callable that runs without a frame raises.
fn threadFrame(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("thread_frame() takes 2 arguments", .{});
    const t = a.at(1);
    if (!(t.isRef() and vm.heap.kind(t.asRef()) == .tuple)) return vm.typeError("thread_frame() needs a tuple of arguments", .{});
    const outcome = call_mod.prepare(vm, a.at(0), .empty, object.tupleItems(vm, t.asRef()), .none) catch |err| switch (err) {
        error.TailCall => try vm.prepareTail(),
        else => return err,
    };
    switch (outcome) {
        .frame => |f| {
            assert(vm.heap.kind(f) == .frame);
            vm.heap.header(f).flags |= heap_mod.escaped | heap_mod.parked;
            // A thread's function never returns, and one that does ends the run.
            vm.setFrameInt(f, F.mode, @backingInt(vm_mod.Mode.top));
            return .ref(f);
        },
        else => return vm.raiseMsg(.SystemError, "a thread needs a Python function"),
    }
}

/// `thread_switch(save, load)`: stop the running thread into the record `save` and run the
/// thread of record `load`. The swap happens after this call pushes its None, between
/// instructions, so the stopped thread resumes from this call's return.
fn threadSwitch(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2) return vm.typeError("thread_switch() takes 2 arguments", .{});
    for ([_]Value{ a.at(0), a.at(1) }) |r| {
        if (!(r.isRef() and vm.heap.kind(r.asRef()) == .list) or coll.listItems(vm, r.asRef()).len != 4) {
            return vm.raiseMsg(.SystemError, "a thread record is a list of four");
        }
    }
    const load = coll.listItems(vm, a.at(1).asRef());
    const depth = load[2];
    if (load[3] == .true and !(depth.isSmall() and depth.asSmall() >= 1 and depth.asSmall() <= vm_mod.max_depth)) {
        return vm.raiseMsg(.SystemError, "a thread record has no depth");
    }
    if (load[1] != .none and !object.isException(vm, load[1])) {
        return vm.raiseMsg(.SystemError, "a thread record handles no exception");
    }
    const frame = load[0];
    if (!(frame.isRef() and vm.heap.kind(frame.asRef()) == .frame and vm.heap.header(frame.asRef()).flags & heap_mod.parked != 0)) return vm.raiseMsg(.SystemError, "the thread has no frame to run");
    vm.roots.switch_save = a.at(0);
    vm.roots.switch_load = a.at(1);
    vm.switch_pending = true;
    return .none;
}

/// `thread_preempt(function, slice, globals)`: call `function()` every `slice` units of fuel,
/// except in code whose globals are `globals`. A slice of 0 turns preemption off.
fn threadPreempt(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 3) return vm.typeError("thread_preempt() takes 3 arguments", .{});
    const slice = a.at(1);
    if (!slice.isSmall() or slice.asSmall() < 0) return vm.raiseMsg(.ValueError, "a preemption slice is a non-negative int");
    const n: u64 = @intCast(slice.asSmall());
    vm.roots.preempt_fn = if (n == 0) .none else a.at(0);
    vm.roots.preempt_globals = if (n == 0) .none else a.at(2);
    vm.preempt_slice = n;
    vm.preempt_at = if (n == 0) 0 else vm.fuel -| n;
    return .none;
}

/// `fuel_alarm(units, function, every=0)`: call `function()` after `units` more units of
/// fuel, between two instructions, and then every `every` units until cancelled. An exception
/// it raises unwinds through the code it interrupted, so code that swallows one meets the
/// next. Zero units cancel the alarm.
fn fuelAlarm(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2 and a.count() != 3) return vm.typeError("fuel_alarm() takes 2 or 3 arguments", .{});
    const units = a.at(0);
    if (!units.isSmall() or units.asSmall() < 0) return vm.raiseMsg(.ValueError, "an alarm is a non-negative int of fuel");
    const every: i64 = if (a.count() == 3 and a.at(2).isSmall()) a.at(2).asSmall() else 0;
    if (every < 0) return vm.raiseMsg(.ValueError, "an alarm repeats after a non-negative int of fuel");
    vm.alarm_every = @intCast(every);
    const n: u64 = @intCast(units.asSmall());
    vm.alarm_at = if (n == 0 or n >= vm.fuel) 0 else vm.fuel - n;
    vm.roots.alarm_fn = if (vm.alarm_at == 0) .none else a.at(1);
    return .none;
}

/// `unbound(function)`: keep `function` unbound when a class stores it, as a C module's
/// builtin function stays. Returns the function.
fn unboundFn(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !isKind(vm, a.at(0), .function)) return vm.typeError("unbound() takes a function", .{});
    vm.heap.header(a.at(0).asRef()).flags |= heap_mod.unbound;
    return a.at(0);
}

/// `recursion_limit(n)`: bounds the depth of Python frames at `n`, or at the machine's own
/// bound when that is lower. The caller's prelude frame does not count, as in CPython, where
/// the function is native.
fn recursionLimit(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !a.at(0).isSmall()) return vm.typeError("recursion_limit() takes an int", .{});
    const n = a.at(0).asSmall();
    assert(vm.depth >= 1);
    const depth: i64 = vm.depth - 1;
    if (n <= depth) {
        const fmt = "cannot set the recursion limit to {d} at the recursion depth {d}: the limit is too low";
        return vm.raiseFmt(.RecursionError, fmt, .{ n, depth });
    }
    vm.recursion_limit = @intCast(@min(n, vm_mod.max_depth));
    assert(vm.recursion_limit > depth);
    return .none;
}

/// `trace_set(on)`: turn event reports for `sys.settrace` and `sys.setprofile` on or off.
/// Frames already running report no call, as in CPython, so each is marked as reported.
fn traceSet(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("trace_set() takes 1 argument", .{});
    const on = a.at(0) == .true;
    if (on and !vm.trace_set) {
        var f: Value = if (vm.roots.frame != 0) .ref(vm.roots.frame) else .none;
        var n: u32 = 0;
        while (f != .none and n < 1 << 20) : (n += 1) {
            const fr = f.asRef();
            vm.heap.header(fr).flags |= heap_mod.traced_call;
            vm.setFrameInt(fr, F.tline, vm.lineOf(fr));
            vm.setFrameInt(fr, F.tpc, vm.frameInt(fr, F.pc));
            f = vm.heap.field(fr, F.back).*;
        }
    }
    vm.trace_set = on;
    return .none;
}

/// `trace_pause(delta)`: a trace function starts (1) or ends (-1), and reports pause while
/// one runs.
fn tracePause(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !a.at(0).isSmall()) return vm.typeError("trace_pause() takes an int", .{});
    const d = a.at(0).asSmall();
    if (d > 0) vm.trace_paused += 1 else if (vm.trace_paused > 0) vm.trace_paused -= 1;
    return .none;
}

/// `trace_opcodes(frame, on)`: report an 'opcode' event before each instruction of `frame`.
fn traceOpcodes(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 2 or !a.at(0).isRef() or vm.heap.header(a.at(0).asRef()).kind != .frame) return vm.typeError("trace_opcodes() takes a frame and a bool", .{});
    const fr = a.at(0).asRef();
    if (a.at(1) == .true) vm.heap.header(fr).flags |= heap_mod.trace_opcodes else vm.heap.header(fr).flags &= ~heap_mod.trace_opcodes;
    return .none;
}

/// `frame_jump(frame, line, commit)`: check a jump of `frame` to `line` from a trace
/// function and return the count of unbound locals it binds, or make the jump.
fn frameJump(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 3 or !a.at(0).isRef() or vm.heap.header(a.at(0).asRef()).kind != .frame) return vm.typeError("frame_jump() takes a frame, a line and a bool", .{});
    if (object.classOf(vm, a.at(1)) != vm.class(.int)) return vm.raiseMsg(.ValueError, "lineno must be an integer");
    if (!a.at(1).isSmall()) return vm.raiseMsg(.ValueError, "lineno out of range");
    if (vm.trace_paused == 0) return vm.raiseMsg(.ValueError, "f_lineno can only be set in a trace function");
    const event = vm.trace_event;
    if (std.mem.eql(u8, event, "call")) return vm.raiseMsg(.ValueError, "can't jump from the 'call' trace event of a new frame");
    if (!std.mem.eql(u8, event, "line")) return vm.raiseMsg(.ValueError, "can only jump from a 'line' trace event");
    const n = try frame_jump.setLine(vm, a.at(0).asRef(), a.at(1).asSmall(), a.at(2) == .true);
    return Value.small(n).?;
}

/// `trace_rethrow(exc)`: raise `exc` again after its report, adding no traceback entry.
fn traceRethrow(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !object.isInstance(vm, a.at(0), vm.class(.BaseException))) return vm.typeError("trace_rethrow() takes an exception", .{});
    vm.roots.exc = a.at(0);
    vm.reraise = true;
    return error.Raise;
}
