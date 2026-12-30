//! Natives for the global functions, `Object`, `Array`, `Number`, `Boolean`, `Math`, the error
//! constructors, `Map`, `Set`, `Proxy`, `Date`, and the Promise statics that call nothing.
//! Constructors come first in `table`, so their statics install on them.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const bigint = @import("bigint.zig");
const builtins = @import("builtins.zig");
const number = @import("number.zig");
const date = @import("date.zig");
const iter = @import("iter.zig");
const symbol = @import("symbol.zig");
const promise = @import("promise.zig");
const object = @import("object.zig");
const ops = @import("ops.zig");
const compiler = @import("compiler.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Native = builtins.Native;
const arg = builtins.arg;

pub const table = [_]Native{
    .{ .path = "Object", .len = 1, .f = objectCtor },
    .{ .path = "Function", .len = 1, .f = functionCtor },
    .{ .path = "%GeneratorFunction", .len = 1, .f = functionCtor },
    .{ .path = "%AsyncFunction", .len = 1, .f = functionCtor },
    .{ .path = "%AsyncGeneratorFunction", .len = 1, .f = functionCtor },
    .{ .path = "Array", .len = 1, .f = arrayCtor },
    .{ .path = "String", .len = 1, .f = stringCtor },
    .{ .path = "Number", .len = 1, .f = numberCtor },
    .{ .path = "Boolean", .len = 1, .f = booleanCtor },
    .{ .path = "Map", .len = 0, .f = collectionCtor },
    .{ .path = "Set", .len = 0, .f = collectionCtor },
    .{ .path = "Iterator", .len = 0, .f = iteratorCtor },
    .{ .path = "WeakMap", .len = 0, .f = collectionCtor },
    .{ .path = "WeakSet", .len = 0, .f = collectionCtor },
    .{ .path = "WeakRef", .len = 1, .f = weakRefCtor },
    .{ .path = "FinalizationRegistry", .len = 1, .f = registryCtor },
    .{ .path = "Date", .len = 7, .f = dateCtor },
    .{ .path = "Error", .len = 1, .f = errorCtor },
    .{ .path = "TypeError", .len = 1, .f = typeErrorCtor },
    .{ .path = "RangeError", .len = 1, .f = rangeErrorCtor },
    .{ .path = "SyntaxError", .len = 1, .f = syntaxErrorCtor },
    .{ .path = "ReferenceError", .len = 1, .f = referenceErrorCtor },
    .{ .path = "EvalError", .len = 1, .f = errorCtorOf("eval_error") },
    .{ .path = "URIError", .len = 1, .f = errorCtorOf("uri_error") },
    .{ .path = "InternalError", .len = 1, .f = errorCtorOf("internal_error") },
    .{ .path = "AggregateError", .len = 2, .f = aggregateErrorCtor },
    .{ .path = "__intrinsics.aggregate", .len = 1, .f = aggregateOf },
    .{ .path = "SuppressedError", .len = 3, .f = suppressedErrorCtor },
    .{ .path = "DisposableStack", .len = 0, .f = disposableCtor(0) },
    .{ .path = "AsyncDisposableStack", .len = 0, .f = disposableCtor(1) },
    .{ .path = "__intrinsics.disposable", .len = 2, .f = disposableOf },
    .{ .path = "__intrinsics.converted", .len = 4, .f = convertedOf },
    .{ .path = "__intrinsics.sortStart", .len = 1, .f = sortStart },
    .{ .path = "__intrinsics.sortStep", .len = 2, .f = sortStep },
    .{ .path = "__intrinsics.reserve", .len = 2, .f = reserveRoom },
    .{ .path = "Proxy", .len = 2, .f = proxyCtor },
    .{ .path = "parseInt", .len = 2, .f = parseIntFn },
    .{ .path = "eval", .len = 1, .f = globalEval },
    .{ .path = "%evalScript", .len = 1, .f = globalEval },
    .{ .path = "%transferAgent", .len = 2, .f = transferAgent },
    .{ .path = "__intrinsics.realm", .len = 2, .f = createRealm },
    .{ .path = "__intrinsics.compileRealm", .len = 1, .f = globalEval },
    .{ .path = "__intrinsics.realmPrototype", .len = 3, .f = realmPrototype },
    .{ .path = "__intrinsics.foreignArray", .len = 1, .f = foreignArray },
    .{ .path = "__intrinsics.evalScript", .len = 1, .f = globalEval },
    .{ .path = "%IsHTMLDDA", .len = 1, .f = htmlDda },
    .{ .path = "%strictEval", .len = 1, .f = globalEval },
    .{ .path = "parseFloat", .len = 1, .f = parseFloatFn },
    .{ .path = "isNaN", .len = 1, .f = isNaNFn },
    .{ .path = "isFinite", .len = 1, .f = isFiniteFn },
    .{ .path = "queueMicrotask", .len = 1, .f = queueMicrotask },
    .{ .path = "__intrinsics.exit", .len = 0, .f = exit },
    .{ .path = "Object.keys", .len = 1, .f = objectKeys },
    .{ .path = "Object.values", .len = 1, .f = objectValues },
    .{ .path = "Object.entries", .len = 1, .f = objectEntries },
    .{ .path = "Object.assign", .len = 2, .f = objectAssign },
    .{ .path = "Object.fromEntries", .len = 1, .f = objectFromEntries },
    .{ .path = "Object.getPrototypeOf", .len = 1, .f = objectGetPrototypeOf },
    .{ .path = "Object.create", .len = 2, .f = objectCreate },
    .{ .path = "Object.getOwnPropertyNames", .len = 1, .f = objectNames },
    .{ .path = "Object.hasOwn", .len = 2, .f = objectHasOwn },
    .{ .path = "Object.is", .len = 2, .f = objectIs },
    .{ .path = "Error.isError", .len = 1, .f = errorIsError },
    .{ .path = "Object.prototype.hasOwnProperty", .len = 1, .f = hasOwnProperty },
    .{ .path = "Object.prototype.toString", .len = 0, .f = objectToString },
    .{ .path = "Object.prototype.valueOf", .len = 0, .f = objectValueOf },
    .{ .path = "Function.prototype.bind", .len = 1, .f = bind },
    .{ .path = "Function.prototype.toString", .len = 0, .f = functionToString },
    .{ .path = "Array.isArray", .len = 1, .f = arrayIsArray },
    .{ .path = "__intrinsics.classTag", .len = 1, .f = classTagFn },
    .{ .path = "__intrinsics.asyncState", .len = 2, .f = asyncStateFn },
    .{ .path = "Array.from", .len = 1, .f = arrayFrom },
    .{ .path = "Array.of", .len = 0, .f = arrayOf },
    .{ .path = "Array.prototype.push", .len = 1, .f = push },
    .{ .path = "Array.prototype.pop", .len = 0, .f = pop },
    .{ .path = "Array.prototype.shift", .len = 0, .f = shift },
    .{ .path = "Array.prototype.unshift", .len = 1, .f = unshift },
    .{ .path = "Array.prototype.slice", .len = 2, .f = arraySlice },
    .{ .path = "Array.prototype.splice", .len = 2, .f = splice },
    .{ .path = "Array.prototype.concat", .len = 1, .f = concat },
    .{ .path = "Array.prototype.join", .len = 1, .f = join },
    .{ .path = "Array.prototype.toString", .len = 0, .f = arrayToString },
    .{ .path = "Array.prototype.reverse", .len = 0, .f = reverse },
    .{ .path = "Array.prototype.indexOf", .len = 1, .f = arrayIndexOf },
    .{ .path = "Array.prototype.lastIndexOf", .len = 1, .f = arrayLastIndexOf },
    .{ .path = "Array.prototype.includes", .len = 1, .f = arrayIncludes },
    .{ .path = "Array.prototype.at", .len = 1, .f = arrayAt },
    .{ .path = "Array.prototype.fill", .len = 1, .f = fill },
    .{ .path = "Array.prototype.keys", .len = 0, .f = arrayKeys },
    .{ .path = "Array.prototype.values", .len = 0, .f = arrayValues },
    .{ .path = "Array.prototype.entries", .len = 0, .f = arrayEntries },
    .{ .path = "Array.prototype.flat", .len = 0, .f = flat },
    .{ .path = "Number.isFinite", .len = 1, .f = numberIsFinite },
    .{ .path = "Number.isInteger", .len = 1, .f = numberIsInteger },
    .{ .path = "Number.isNaN", .len = 1, .f = numberIsNaN },
    .{ .path = "Number.isSafeInteger", .len = 1, .f = numberIsSafeInteger },
    .{ .path = "Number.prototype.toString", .len = 1, .f = numberToString },
    .{ .path = "Number.prototype.toFixed", .len = 1, .f = toFixed },
    .{ .path = "Number.prototype.toPrecision", .len = 1, .f = toPrecision },
    .{ .path = "Number.prototype.toExponential", .len = 1, .f = toExponential },
    .{ .path = "Number.prototype.valueOf", .len = 0, .f = numberValueOf },
    .{ .path = "Number.prototype.toLocaleString", .len = 0, .f = toLocaleString },
    .{ .path = "Boolean.prototype.toString", .len = 0, .f = booleanToString },
    .{ .path = "Boolean.prototype.valueOf", .len = 0, .f = booleanValueOf },
    .{ .path = "Error.prototype.toString", .len = 0, .f = errorToString },
    .{ .path = "Math.abs", .len = 1, .f = mathFn(.abs) },
    .{ .path = "Math.ceil", .len = 1, .f = mathFn(.ceil) },
    .{ .path = "Math.floor", .len = 1, .f = mathFn(.floor) },
    .{ .path = "Math.round", .len = 1, .f = mathFn(.round) },
    .{ .path = "Math.trunc", .len = 1, .f = mathFn(.trunc) },
    .{ .path = "Math.sign", .len = 1, .f = mathFn(.sign) },
    .{ .path = "Math.sqrt", .len = 1, .f = mathFn(.sqrt) },
    .{ .path = "Math.cbrt", .len = 1, .f = mathFn(.cbrt) },
    .{ .path = "Math.exp", .len = 1, .f = mathFn(.exp) },
    .{ .path = "Math.expm1", .len = 1, .f = mathFn(.expm1) },
    .{ .path = "Math.log", .len = 1, .f = mathFn(.log) },
    .{ .path = "Math.log2", .len = 1, .f = mathFn(.log2) },
    .{ .path = "Math.log10", .len = 1, .f = mathFn(.log10) },
    .{ .path = "Math.log1p", .len = 1, .f = mathFn(.log1p) },
    .{ .path = "Math.sin", .len = 1, .f = mathFn(.sin) },
    .{ .path = "Math.cos", .len = 1, .f = mathFn(.cos) },
    .{ .path = "Math.tan", .len = 1, .f = mathFn(.tan) },
    .{ .path = "Math.asin", .len = 1, .f = mathFn(.asin) },
    .{ .path = "Math.acos", .len = 1, .f = mathFn(.acos) },
    .{ .path = "Math.atan", .len = 1, .f = mathFn(.atan) },
    .{ .path = "Math.sinh", .len = 1, .f = mathFn(.sinh) },
    .{ .path = "Math.cosh", .len = 1, .f = mathFn(.cosh) },
    .{ .path = "Math.tanh", .len = 1, .f = mathFn(.tanh) },
    .{ .path = "Math.asinh", .len = 1, .f = mathFn(.asinh) },
    .{ .path = "Math.acosh", .len = 1, .f = mathFn(.acosh) },
    .{ .path = "Math.atanh", .len = 1, .f = mathFn(.atanh) },
    .{ .path = "Math.fround", .len = 1, .f = mathFn(.fround) },
    .{ .path = "Math.f16round", .len = 1, .f = mathFn(.f16round) },
    .{ .path = "Math.imul", .len = 2, .f = imul },
    .{ .path = "Math.clz32", .len = 1, .f = mathFn(.clz32) },
    .{ .path = "Math.atan2", .len = 2, .f = atan2 },
    .{ .path = "Math.pow", .len = 2, .f = mathPow },
    .{ .path = "Math.max", .len = 2, .f = mathMax },
    .{ .path = "Math.min", .len = 2, .f = mathMin },
    .{ .path = "Math.hypot", .len = 2, .f = hypot },
    .{ .path = "Math.random", .len = 0, .f = random },
    .{ .path = "Map.prototype.get", .len = 1, .f = mapGet },
    .{ .path = "Map.prototype.set", .len = 2, .f = mapSet },
    .{ .path = "Map.prototype.has", .len = 1, .f = Collection(.map).has },
    .{ .path = "Map.prototype.delete", .len = 1, .f = Collection(.map).delete },
    .{ .path = "Map.prototype.clear", .len = 0, .f = Collection(.map).clear },
    .{ .path = "Map.prototype.get size", .len = 0, .f = Collection(.map).size },
    .{ .path = "Map.prototype.keys", .len = 0, .f = Collection(.map).keys },
    .{ .path = "Map.prototype.values", .len = 0, .f = Collection(.map).values },
    .{ .path = "Map.prototype.entries", .len = 0, .f = Collection(.map).entries },
    .{ .path = "WeakMap.prototype.set", .len = 2, .f = weakMapSet },
    .{ .path = "WeakMap.prototype.get", .len = 1, .f = weakMapGet },
    .{ .path = "WeakMap.prototype.has", .len = 1, .f = weakHas(.weakmap) },
    .{ .path = "WeakMap.prototype.delete", .len = 1, .f = weakDelete(.weakmap) },
    .{ .path = "WeakSet.prototype.add", .len = 1, .f = weakSetAdd },
    .{ .path = "WeakSet.prototype.has", .len = 1, .f = weakHas(.weakset) },
    .{ .path = "WeakSet.prototype.delete", .len = 1, .f = weakDelete(.weakset) },
    .{ .path = "WeakRef.prototype.deref", .len = 0, .f = weakRefDeref },
    .{ .path = "FinalizationRegistry.prototype.register", .len = 2, .f = registryRegister },
    .{ .path = "FinalizationRegistry.prototype.unregister", .len = 1, .f = registryUnregister },
    .{ .path = "Set.prototype.add", .len = 1, .f = setAdd },
    .{ .path = "Set.prototype.has", .len = 1, .f = Collection(.set).has },
    .{ .path = "Set.prototype.delete", .len = 1, .f = Collection(.set).delete },
    .{ .path = "Set.prototype.clear", .len = 0, .f = Collection(.set).clear },
    .{ .path = "Set.prototype.get size", .len = 0, .f = Collection(.set).size },
    .{ .path = "Set.prototype.keys", .len = 0, .f = Collection(.set).values },
    .{ .path = "Set.prototype.values", .len = 0, .f = Collection(.set).values },
    .{ .path = "Set.prototype.entries", .len = 0, .f = Collection(.set).entries },
    .{ .path = "ArrayIterator.prototype.next", .len = 0, .f = iteratorNext },
    .{ .path = "MapIterator.prototype.next", .len = 0, .f = iteratorNext },
    .{ .path = "SetIterator.prototype.next", .len = 0, .f = iteratorNext },
    .{ .path = "Promise.resolve", .len = 1, .f = promiseResolve },
    .{ .path = "Promise.reject", .len = 1, .f = promiseReject },
    .{ .path = "Promise.prototype.then", .len = 2, .f = promiseThen },
    .{ .path = "__intrinsics.isPromise", .len = 1, .f = isPromiseNative },
    .{ .path = "__intrinsics.performThen", .len = 3, .f = performThenNative },
    .{ .path = "__intrinsics.promiseAllReady", .len = 2, .f = promiseAllReady },
    .{ .path = "__intrinsics.promiseAllElement", .len = 2, .f = promiseAllElement },
    .{ .path = "Date.now", .len = 0, .f = dateNow },
    .{ .path = "Date.parse", .len = 1, .f = dateParse },
    .{ .path = "Date.UTC", .len = 7, .f = dateUTC },
    .{ .path = "Date.prototype.getTime", .len = 0, .f = dateGetTime },
    .{ .path = "Date.prototype.valueOf", .len = 0, .f = dateGetTime },
    .{ .path = "Date.prototype.toISOString", .len = 0, .f = dateToISOString },
    .{ .path = "Date.prototype.toJSON", .len = 1, .f = dateToJSON },
    .{ .path = "Date.prototype.toString", .len = 0, .f = dateString(.full) },
    .{ .path = "Date.prototype.toDateString", .len = 0, .f = dateString(.date) },
    .{ .path = "Date.prototype.toTimeString", .len = 0, .f = dateString(.time) },
    .{ .path = "Date.prototype.toUTCString", .len = 0, .f = dateString(.utc) },
    .{ .path = "Date.prototype.getTimezoneOffset", .len = 0, .f = dateTimezoneOffset },
    .{ .path = "Date.prototype.setTime", .len = 1, .f = dateSetTime },
} ++ dateGetters() ++ dateSetters();

/// Constants: `NaN`, `Infinity`, `undefined`, `globalThis`, and the `Math` and `Number` values.
pub fn setupValues(vm: *Vm) Error!void {
    const g = Value.object(vm.realm.global);
    const hidden = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    try vm_mod.setOwn(vm, g, try vm.key("NaN"), Value.number(std.math.nan(f64)), hidden);
    try vm_mod.setOwn(vm, g, try vm.key("Infinity"), Value.number(std.math.inf(f64)), hidden);
    try vm_mod.setOwn(vm, g, try vm.key("undefined"), .undefined, hidden);
    try vm_mod.setOwn(vm, g, try vm.key("globalThis"), g, vm_mod.prop_hidden);
    const math = try builtins.globalObject(vm, "Math");
    const constants = .{
        .{ "PI", std.math.pi },       .{ "E", std.math.e },             .{ "LN2", std.math.ln2 },
        .{ "LN10", std.math.ln10 },   .{ "LOG2E", std.math.log2e },     .{ "LOG10E", std.math.log10e },
        .{ "SQRT2", std.math.sqrt2 }, .{ "SQRT1_2", std.math.sqrt1_2 },
    };
    inline for (constants) |c| try vm_mod.setOwn(vm, math, try vm.key(c[0]), Value.number(c[1]), hidden);
    const number_ctor = try builtins.globalObject(vm, "Number");
    const numbers = .{
        .{ "MAX_SAFE_INTEGER", 9007199254740991.0 },  .{ "MIN_SAFE_INTEGER", -9007199254740991.0 },
        .{ "EPSILON", std.math.floatEps(f64) },       .{ "MAX_VALUE", std.math.floatMax(f64) },
        .{ "MIN_VALUE", 5e-324 },                     .{ "POSITIVE_INFINITY", std.math.inf(f64) },
        .{ "NEGATIVE_INFINITY", -std.math.inf(f64) }, .{ "NaN", std.math.nan(f64) },
    };
    inline for (numbers) |c| try vm_mod.setOwn(vm, number_ctor, try vm.key(c[0]), Value.number(c[1]), hidden);
}

fn objectValueOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isNullish()) return vm.throwType("not an object", .{});
    return if (this.isObject()) this else vm_mod.box(vm, this);
}

fn str(vm: *Vm, text: []const u8) Error!Value {
    return Value.string(try vm.heap.latin1(text));
}

fn num(x: f64) Value {
    return Value.number(x);
}

fn requireObject(vm: *Vm, v: Value) Error!Value {
    if (!v.isObject()) return vm.throwType("not an object", .{});
    return v;
}

fn objectCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (vm.from_super) return vm.newObject(vm.realm.object, .plain);
    const v = arg(args, 0);
    if (v.isObject()) return v;
    if (v.isNullish()) return vm.newObject(vm.realm.object, .plain);
    return vm_mod.box(vm, v);
}

/// CreateDynamicFunction (ECMA-262 20.2.1.1.1) for `Function` and the constructors of
/// generator, async, and async generator functions. The source is
/// `<prefix> anonymous(<params>\n) {\n<body>\n}`, compiled as one function.
fn functionCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const id = vm.obj(vm.current_native).a;
    if (id == builtins.nativeId("Function")) {
        for (args) |v| if (v.isObject()) return vm.slowPath("Function");
    }
    const prefix = if (id == builtins.nativeId("%GeneratorFunction"))
        "function*"
    else if (id == builtins.nativeId("%AsyncFunction"))
        "async function"
    else if (id == builtins.nativeId("%AsyncGeneratorFunction"))
        "async function*"
    else
        "function";
    const gpa = vm.compile_gpa orelse return vm.throwError(vm.realm.syntax_error, "dynamic code is not available");
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    const params_close = dynamicSource(vm, gpa, &src, prefix, args) catch |err| switch (err) {
        error.OutOfMemory => return vm.throwError(vm.realm.internal_error, "out of memory"),
        else => |e| return e,
    };
    // A subclass's `super(...)` gives the function the subclass's prototype afterwards.
    return compileDynamic(vm, gpa, src.items, .{
        .is_async = std.mem.startsWith(u8, prefix, "async"),
        .params_close = params_close,
        .sloppy_this = !compiler.useStrict(src.items[params_close + 4 ..]),
        .text = 0,
        .message = &.{},
    });
}

/// Writes the source of a dynamic function into `src`, each argument converted to a string,
/// and returns the offset of the `)` after the parameters.
fn dynamicSource(vm: *Vm, gpa: std.mem.Allocator, src: *std.ArrayList(u8), prefix: []const u8, args: []const Value) (Error || error{OutOfMemory})!u32 {
    var w: std.Io.Writer.Allocating = .fromArrayList(gpa, src);
    defer src.* = w.toArrayList();
    const out = &w.writer;
    out.print("{s} anonymous(", .{prefix}) catch return error.OutOfMemory;
    var cursor: u32 = 0;
    var i: u32 = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (i > 0) out.writeByte(',') catch return error.OutOfMemory;
        const s = try vm_mod.toStrNext(vm, args[i], &cursor);
        vm.heap.writeSource(s, out) catch return error.OutOfMemory;
    }
    const params_close: u32 = @intCast(out.end + 1);
    out.writeAll("\n) {\n") catch return error.OutOfMemory;
    if (args.len > 0) {
        const body = try vm_mod.toStrNext(vm, args[args.len - 1], &cursor);
        vm.heap.writeSource(body, out) catch return error.OutOfMemory;
    }
    out.writeAll("\n}") catch return error.OutOfMemory;
    assert(out.end > params_close);
    return params_close;
}

/// The host's HTML collection returns null for an empty lookup.
fn htmlDda(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (args.len == 0 or (args[0].isString() and vm.heap.strLen(args[0].payload()) == 0)) return .null;
    return .undefined;
}

fn foreignArray(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const o = vm.obj(args[0]);
    return Value.boolean(o.class == .native and o.a == builtins.nativeId("Array") and o.pad2 != vm.realm.active);
}

/// GetFunctionRealm follows proxies and bound targets without reading user properties.
pub fn functionRealm(vm: *Vm, function: Value) Error!u32 {
    var f = function;
    for (0..10_000) |_| {
        const o = vm.obj(f);
        if (o.class == .proxy) {
            if (o.a == 0) return vm.throwType("revoked proxy", .{});
            f = Value.object(o.a);
        } else if (o.class == .native and builtins.special(o.a) == .bound) {
            f = vm.elements(o.value)[0];
        } else return o.pad2;
    }
    return vm.throwType("constructor chain too deep", .{});
}

fn realmPrototype(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const target = try functionRealm(vm, args[0]);
    const source = try functionRealm(vm, args[1]);
    if (source == target) return args[2];
    const old = vm.realm.active;
    defer vm.selectRealm(old);
    vm.selectRealm(source);
    const original = vm.realm;
    vm.selectRealm(target);
    inline for (@typeInfo(vm_mod.Realm).@"struct".field_names) |name| {
        if (@field(original, name) == args[2].payload() and @field(vm.realm, name) != 0)
            return Value.object(@field(vm.realm, name));
    }
    return args[2];
}

/// Stop at the next fuel boundary without charging the unused slice to the worker.
fn transferAgent(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const id = arg(args, 0);
    if (!id.isNumber() or !(id.asNumber() >= 0 and id.asNumber() < @as(f64, @floatFromInt(vm.agents.len))))
        return vm.throwType("invalid agent", .{});
    vm.transfer = @intFromFloat(id.asNumber());
    vm.entry = arg(args, 1);
    vm.remaining = vm.fuel;
    vm.fuel = 0;
    return .undefined;
}

fn rebind(vm: *Vm, factory: Value) Error!Value {
    const fresh = try vm.newObject(vm.realm.function, .closure);
    vm.objMut(fresh).a = vm.obj(factory).a;
    vm.objMut(fresh).b = vm.obj(factory).b;
    vm.objMut(fresh).c = vm.obj(factory).c;
    return fresh;
}

/// Reuse the bootstrap code, with fresh constructors and agent-wide symbols.
fn createRealm(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const init = vm.obj(args[0]);
    if (vm.realm.primary == 0) vm.realm.primary = try vm.realmStorage();
    const child = try vm.realmStorage();
    const parent = vm.realm;
    vm.realm = .{ .primary = parent.primary, .active = child, .symbols = parent.symbols, .sym_registry = parent.sym_registry };
    defer vm.realm = parent;
    try builtins.setup(vm);
    const intrinsics = try builtins.globalObject(vm, "__intrinsics");
    try vm_mod.setOwn(vm, intrinsics, try vm.key("realmSlots"), args[1], 0);
    if (parent.initializers != 0) {
        const original = Value.object(parent.initializers);
        const list = try vm.newArray(0);
        for (vm.elements(original)[0..vm.obj(original).b]) |factory| {
            try vm.arrayPush(list, try rebind(vm, factory));
        }
        vm.realm.initializers = list.payload();
        try vm_mod.setOwn(vm, intrinsics, try vm.key("initializers"), list, 0);
        // The image hook prepares the child realm for its initializers, such as the Intl
        // formatter that `src/lib/intl/native.js` keeps. Images without the hook link nothing.
        if (vm.image_call) |call| _ = try call(vm, .realm, &.{});
    }
    if (compiler.modules and parent.modules != 0) {
        const module = @import("module_natives.zig");
        const factory = try vm_mod.getProp(vm, Value.object(parent.modules), try vm.key("initialize"));
        const fresh = try rebind(vm, factory);
        const imports = try vm.newObject(0, .plain);
        inline for (module.names) |name| {
            const native = try builtins.newNative(vm, builtins.nativeId("%modules." ++ name));
            try vm_mod.setOwn(vm, imports, try vm.key(name), native, 0);
        }
        try vm_mod.setOwn(vm, intrinsics, try vm.key("imports"), imports, 0);
        try vm_mod.setOwn(vm, intrinsics, try vm.key("initializeModules"), fresh, 0);
    }
    const f = try vm.newObject(vm.realm.function, .closure);
    vm.objMut(f).a = init.a;
    vm.objMut(f).b = init.b;
    vm.objMut(f).c = init.c;
    vm.saveRealm();
    return f;
}

/// Direct calls inherit the caller's local bindings and strictness.
fn globalEval(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const x = arg(args, 0);
    if (!x.isString()) return x;
    const gpa = vm.compile_gpa orelse return vm.throwError(vm.realm.syntax_error, "dynamic code is not available");
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    vm.heap.writeSource(x.payload(), &w.writer) catch return vm.throwError(vm.realm.internal_error, "out of memory");
    const script = try compileDynamic(vm, gpa, w.written(), null);
    if (vm.obj(vm.current_native).a == builtins.nativeId("__intrinsics.compileRealm")) return script;
    // The code runs as a call of the compiled script in eval's place.
    vm.redirect = script;
    return .hole;
}

/// Compiles `src` into the heap and returns its closure: a dynamic function's source, or
/// eval code when `options` is null. The source's bytes move into a heap cell first, which
/// the functions keep for their text.
fn compileDynamic(vm: *Vm, gpa: std.mem.Allocator, src: []const u8, options: ?compiler.Dynamic) Error!Value {
    const n: u32 = @intCast(src.len);
    const text = try vm.heap.rawCell(.bytes, n);
    vm.heap.headerMut(text).len = n;
    const bytes = vm.heap.rawMut(u8, text)[0..n];
    @memcpy(bytes, src);
    var message: [256]u8 = undefined;
    var diag: compiler.Diagnostic = .{};
    const compiled = if (options) |o| blk: {
        var dynamic = o;
        dynamic.text = text;
        dynamic.message = &message;
        break :blk compiler.compileFunction(gpa, &vm.heap, bytes, 3, &diag, dynamic);
    } else blk: {
        const id = vm.obj(vm.current_native).a;
        const script = id == builtins.nativeId("%evalScript") or id == builtins.nativeId("__intrinsics.evalScript");
        const scope = if (id == builtins.nativeId("%strictEval")) vm.obj(vm.obj(vm.current_native).value).a else 0;
        break :blk compiler.compileEval(gpa, &vm.heap, bytes, &diag, text, &message, script, scope);
    };
    const code = compiled catch |err| switch (err) {
        error.NeedGc => return error.NeedGc,
        error.OutOfMemory => return vm.throwError(vm.realm.internal_error, "out of memory"),
        error.Syntax => return vm.throwError(vm.realm.syntax_error, diag.message),
    };
    const closure = try ops.makeClosure(vm, Value.object(code));
    // Compilation costs fuel per byte rather than per code unit. The charge
    // follows the last allocation, so a retry after a collection charges once, and it draws
    // on the overdraft past a slice's fuel, so a sliced run spends what an unsliced one does.
    try bigint.charge(vm, @as(u64, n) * 4);
    return closure;
}

fn arrayCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (args.len == 1 and args[0].isNumber()) {
        const n = try vm_mod.arrayLength(vm, args[0]);
        // `new Array(n)` has length n and no elements.
        const a = try vm.newArray(0);
        if (n > 0) vm.setLength(a, n);
        return a;
    }
    const a = try vm.newArray(@intCast(args.len));
    @memcpy(vm.elementsMut(a), args);
    return a;
}

fn arrayOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    // Another constructor as the receiver, such as a subclass, builds the result in JavaScript.
    const is_array = this.isObject() and vm.obj(this).class == .native and vm.obj(this).a == builtins.nativeId("Array");
    if (!is_array) return vm.slowPath("arrayOf");
    const a = try vm.newArray(@intCast(args.len));
    @memcpy(vm.elementsMut(a), args);
    return a;
}

fn stringCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = blk: {
        if (args.len == 0) break :blk try str(vm, "");
        if (@import("builtin").mode != .small and args[0].isNumber()) {
            break :blk Value.string(try vm_mod.numberString(vm, args[0].asNumber()));
        }
        if (args[0].isSymbol() and !vm.constructing) return Value.string(try symbol.text(vm, args[0]));
        if (try vm_mod.needsJs(vm, args[0])) {
            return vm.slowPath(if (vm.constructing) "stringObject" else "str");
        }
        break :blk Value.string(try vm_mod.toStr(vm, args[0]));
    };
    return if (vm.constructing) vm_mod.box(vm, s) else s;
}

fn numberCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing and args.len > 0 and try vm_mod.needsJs(vm, args[0])) return vm.slowPath("Number");
    const prim = if (args.len > 0 and args[0].isObject() and vm.obj(args[0]).class == .box) vm.obj(args[0]).value else arg(args, 0);
    // Number(value) converts a BigInt by its value (ECMA-262 21.1.1.1).
    const n = if (args.len == 0) num(0) else if (prim.isBigInt()) num(bigint.toNumber(vm, prim)) else num(try vm_mod.toNumber(vm, args[0]));
    return if (vm.constructing) vm_mod.box(vm, n) else n;
}

fn booleanCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const b = Value.boolean(vm_mod.toBool(vm, arg(args, 0)));
    return if (vm.constructing) vm_mod.box(vm, b) else b;
}

fn newErrorOf(vm: *Vm, proto: u32, args: []const Value) Error!Value {
    const msg = arg(args, 0);
    const e = try vm.newObject(proto, .err);
    if (msg != .undefined) {
        try vm_mod.setOwn(vm, e, try vm.key("message"), Value.string(try vm_mod.toStr(vm, msg)), vm_mod.prop_hidden);
    }
    const options = arg(args, 1);
    if (options.isObject() and try builtins.hasProperty(vm, options, try vm.key("cause"))) {
        try vm_mod.setOwn(vm, e, try vm.key("cause"), try vm_mod.getProp(vm, options, try vm.key("cause")), vm_mod.prop_hidden);
    }
    vm.objMut(e).value = Value.string(try vm.stackTrace(.{}));
    return e;
}

fn errorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (arg(args, 0).isObject() or arg(args, 1).isObject()) return vm.slowPath("Error");
    return newErrorOf(vm, vm.realm.err, args);
}

fn typeErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return newErrorOf(vm, vm.realm.type_error, args);
}

fn rangeErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return newErrorOf(vm, vm.realm.range_error, args);
}

fn syntaxErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return newErrorOf(vm, vm.realm.syntax_error, args);
}

fn referenceErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return newErrorOf(vm, vm.realm.reference_error, args);
}

fn errorCtorOf(comptime proto: []const u8) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            assert(@field(vm.realm, proto) != 0);
            return newErrorOf(vm, @field(vm.realm, proto), args);
        }
    }.f;
}

/// `new AggregateError(errors, message, options)`: the message and options come after the
/// errors, which the error holds as an array.
fn aggregateErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (try iter.needsProtocol(vm, arg(args, 0))) return vm.slowPath("AggregateError");
    const list = try vm.newArray(0);
    try iter.appendAll(vm, list, arg(args, 0));
    const rest = if (args.len > 1) args[1..] else &[_]Value{};
    const e = try newErrorOf(vm, vm.realm.aggregate_error, rest);
    try vm_mod.setOwn(vm, e, try vm.key("errors"), list, vm_mod.prop_hidden);
    assert(vm.obj(e).class == .err);
    return e;
}

/// `new SuppressedError(error, suppressed, message, options)` (Explicit Resource Management
/// 11.1): `error` and `suppressed` follow the message.
fn suppressedErrorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const rest = if (args.len > 2) args[2..] else &[_]Value{};
    const e = try newErrorOf(vm, vm.realm.suppressed_error, rest);
    try vm_mod.setOwn(vm, e, try vm.key("error"), arg(args, 0), vm_mod.prop_hidden);
    try vm_mod.setOwn(vm, e, try vm.key("suppressed"), arg(args, 1), vm_mod.prop_hidden);
    assert(vm.obj(e).class == .err);
    return e;
}

/// `new DisposableStack()` and `new AsyncDisposableStack()`: an empty stack whose record,
/// `{ disposed, list }`, `builtins.js` reads through `__intrinsics.disposable`.
fn disposableCtor(comptime kind: u32) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            _ = args;
            if (!vm.constructing) return vm.throwType("Constructor requires 'new'", .{});
            const proto = if (kind == 0) vm.realm.disposable else vm.realm.async_disposable;
            const record = try vm.newObject(vm.realm.object, .plain);
            try vm_mod.setOwn(vm, record, try vm.key("disposed"), .false, 0);
            try vm_mod.setOwn(vm, record, try vm.key("list"), try vm.newArray(0), 0);
            const s = try vm.newObject(proto, .disposable);
            vm.objMut(s).b = kind;
            vm.objMut(s).value = record;
            assert(vm.obj(s).class == .disposable);
            return s;
        }
    }.f;
}

/// `__intrinsics.disposable(o, kind)`: the record of stack `o` of `kind`, or a TypeError.
fn disposableOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const o = arg(args, 0);
    const kind: u32 = if (arg(args, 1) == .true) 1 else 0;
    if (!o.isObject() or vm.obj(o).class != .disposable or vm.obj(o).b != kind) {
        return vm.throwType("{s} object expected", .{if (kind == 0) "DisposableStack" else "AsyncDisposableStack"});
    }
    assert(vm.obj(o).value.isObject());
    return vm.obj(o).value;
}

/// `__intrinsics.converted(depth, pc, o, p)`: records primitive `p` for object `o`, which the
/// instruction at `pc` of the frame at count `depth` reads when it runs again (`run.convert`).
fn convertedOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    assert(arg(args, 2).isObject());
    assert(!arg(args, 3).isObject());
    const list = if (vm.realm.converted != 0) Value.object(vm.realm.converted) else try vm.newArray(0);
    assert(args.len >= 4);
    for (args[0..4]) |v| try vm.arrayPush(list, v);
    vm.realm.converted = list.payload();
    return .undefined;
}

/// `Promise.any` rejects with an AggregateError with no message and no stack.
fn aggregateOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const e = try vm.newObject(vm.realm.aggregate_error, .err);
    try vm_mod.setOwn(vm, e, try vm.key("errors"), arg(args, 0), vm_mod.prop_hidden);
    assert(vm.obj(e).class == .err);
    return e;
}

fn errorToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!this.isObject()) return vm.throwType("not an object", .{});
    if (try vm_mod.errorNeedsJs(vm, this)) return vm.slowPath("toString");
    return Value.string(try vm_mod.errorString(vm, this));
}

fn proxyCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    return @import("proxy.zig").make(vm, arg(args, 0), arg(args, 1));
}

fn parseIntFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    const radix = arg(args, 1);
    const r: i32 = if (radix == .undefined) 0 else number.toInt32(try vm_mod.toNumber(vm, radix));
    return num(number.parseInt(vm_mod.input(vm, s), r));
}

fn parseFloatFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    return num(number.parseFloat(vm_mod.input(vm, s)));
}

fn isNaNFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(std.math.isNan(try vm_mod.toNumber(vm, arg(args, 0))));
}

fn isFiniteFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(std.math.isFinite(try vm_mod.toNumber(vm, arg(args, 0))));
}

fn queueMicrotask(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const f = arg(args, 0);
    if (!vm_mod.isCallable(vm, f)) return vm.throwType("not a function", .{});
    try promise.enqueue(vm, f, .undefined, .undefined, 0);
    return .undefined;
}

/// `exit()`: throws the mark no handler catches, which ends the cell successfully.
fn exit(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.throwValue(Value.object(vm.realm.exit_mark));
}

fn objectKeys(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (v.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    if (v.isString()) return stringKeys(vm, v.payload());
    if (!v.isObject()) return vm.newArray(0);
    return iter.ownKeys(vm, v);
}

fn objectNames(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (v.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    if (v.isString()) return iter.ownNames(vm, try vm_mod.box(vm, v));
    if (!v.isObject()) return vm.newArray(0);
    return iter.ownNames(vm, v);
}

/// A string's own keys: the index of each code unit.
fn stringKeys(vm: *Vm, s: u32) Error!Value {
    const n = vm.heap.strLen(s);
    const keys = try vm.newArray(n);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        vm.elementsMut(keys)[i] = Value.string(try vm_mod.numberString(vm, @floatFromInt(i)));
    }
    assert(vm.obj(keys).b == n);
    return keys;
}

fn objectValues(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return objectPairs(vm, this, args, false);
}

fn objectEntries(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return objectPairs(vm, this, args, true);
}

fn objectPairs(vm: *Vm, this: Value, args: []const Value, pairs: bool) Error!Value {
    const v = arg(args, 0);
    if (v.isObject() and vm.obj(v).bits & heap_mod.has_accessor != 0) {
        return vm.slowPath(if (pairs) "entries" else "values");
    }
    const keys = try objectKeys(vm, this, args);
    const n = vm.obj(keys).b;
    const out = try vm.newArray(n);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const k = vm.elements(keys)[i];
        const value = try vm_mod.getProp(vm, v, k.payload());
        if (pairs) {
            const pair = try vm.newArray(2);
            vm.elementsMut(pair)[0] = k;
            vm.elementsMut(pair)[1] = value;
            vm.elementsMut(out)[i] = pair;
        } else vm.elementsMut(out)[i] = value;
    }
    return out;
}

fn objectAssign(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!arg(args, 0).isObject()) return vm.slowPath("assign");
    const target = try requireObject(vm, arg(args, 0));
    // A native sets data properties only: a setter on the target or its prototype, a getter on
    // a source, and a source's own `__proto__`, which names `Object.prototype`'s setter, take
    // the JavaScript path, whose assignments run them.
    const t = vm.obj(target);
    const plain_class = t.class == .plain or t.class == .array;
    const plain_proto = t.proto == 0 or t.proto == vm.realm.object or t.proto == vm.realm.array;
    if (!plain_class or !plain_proto or t.bits & heap_mod.has_accessor != 0) {
        return vm.slowPath("assign");
    }
    const proto_key = try vm.key("__proto__");
    for (args[1..]) |src| {
        if (!src.isObject()) continue;
        if (vm.obj(src).bits & heap_mod.has_accessor != 0) return vm.slowPath("assign");
        if (vm_mod.findOwn(vm, src.payload(), proto_key) != null) return vm.slowPath("assign");
    }
    for (args[1..]) |src| try builtins.assign(vm, target, src, &.{}, true);
    return target;
}

fn objectFromEntries(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.slowPath("fromEntries");
}

fn objectGetPrototypeOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (v.isNullish()) return vm.throwType("not an object", .{});
    return protoOf(vm, v);
}

/// The prototype of `v`, which is not null or undefined, or null.
pub fn protoOf(vm: *Vm, v: Value) Value {
    assert(!v.isNullish());
    const r = vm.realm;
    const proto: u32 = if (v.isObject()) vm.obj(v).proto else if (v.isSymbol()) r.symbol else if (v.isString())
        r.string
    else if (v.isNumber()) r.number else if (v.isBigInt()) r.bigint else r.boolean;
    return if (proto == 0) .null else Value.object(proto);
}

fn objectCreate(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const proto = arg(args, 0);
    if (proto != .null and !proto.isObject()) return vm.throwType("not an object", .{});
    // Property descriptors take `Object.defineProperties`, which may run getters.
    if (arg(args, 1) != .undefined) return vm.slowPath("createWith");
    return vm.newObject(if (proto == .null) 0 else proto.payload(), .plain);
}

fn objectHasOwn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (arg(args, 1).isObject()) return vm.slowPath("hasOwn");
    return hasOwnProperty(vm, arg(args, 0), args[@min(args.len, 1)..]);
}

fn errorIsError(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    return Value.boolean(v.isObject() and vm.obj(v).class == .err);
}

fn objectIs(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const a = arg(args, 0);
    const b = arg(args, 1);
    return Value.boolean(vm_mod.sameValue(vm, a, b));
}

fn hasOwnProperty(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (arg(args, 0).isObject()) return vm.slowPath("hasOwnProperty");
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const k = try vm_mod.toKey(vm, arg(args, 0));
    if (this.isString()) {
        const n = vm.heap.strLen(this.payload());
        if (vm_mod.arrayIndex(vm, k)) |i| return Value.boolean(i < n);
        return Value.boolean(vm.heap.strIs(k, "length"));
    }
    if (!this.isObject()) return .false;
    const o = vm.obj(this);
    if (o.class == .array) {
        if (vm_mod.arrayIndex(vm, k)) |i| if (i < o.buffered() and vm.elements(this)[i] != .hole) return .true;
        if (vm.heap.strIs(k, "length")) return .true;
    }
    // A function's `length` and `name`, a boxed string's units, and a typed array's elements
    // are virtual properties, which `object.own` serves.
    switch (o.class) {
        .typed, .closure, .native, .box => return Value.boolean(try object.hasOwn(vm, this, k)),
        else => return Value.boolean(vm_mod.findOwn(vm, this.payload(), k) != null),
    }
}

fn objectToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this == .undefined) return str(vm, "[object Undefined]");
    if (this == .null) return str(vm, "[object Null]");
    const v = if (this.isObject()) this else try vm_mod.box(vm, this);
    return Value.string(try vm_mod.objectTag(vm, v) orelse return vm.slowPath("objectToString"));
}

fn bind(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!vm_mod.isCallable(vm, this)) return vm.throwType("not a function", .{});
    const n: u32 = @intCast(@max(args.len, 1) + 1);
    const data = try vm.newArray(n);
    const d = vm.elementsMut(data);
    d[0] = this;
    d[1] = arg(args, 0);
    if (args.len > 1) @memcpy(d[2..], args[1..]);
    const f = try builtins.newNative(vm, @backingInt(builtins.Special.bound));
    vm.objMut(f).value = data;
    return f;
}

fn functionToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!vm_mod.isCallable(vm, this)) return vm.throwType("not a function", .{});
    return Value.string(try vm_mod.functionText(vm, this));
}

/// `Array.from` calls its mapping function and the iteration protocol, so it runs in
/// JavaScript: `from` in builtins.js.
fn arrayFrom(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.slowPath("from");
}

/// `__intrinsics.classTag(o)`: the `builtinTag` of `Object.prototype.toString` for object `o`.
fn classTagFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const o = arg(args, 0);
    assert(o.isObject());
    return Value.string(try vm_mod.classTag(vm, o));
}

/// `__intrinsics.asyncState(gen, state)`: the record `builtins.js` keeps for an async generator,
/// in the generator's own `d`, so it dies with the generator. With `state`, sets it first. Null
/// when `gen` is no generator, and undefined before the first set.
fn asyncStateFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const gen = arg(args, 0);
    if (!gen.isObject() or vm.obj(gen).class != .generator) return .null;
    if (args.len > 1) {
        assert(args[1].isObject());
        vm.objMut(gen).d = args[1].payload();
    }
    const d = vm.obj(gen).d;
    if (args.len >= 2) assert(d != 0);
    return if (d == 0) .undefined else Value.object(d);
}

fn arrayIsArray(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    var v = arg(args, 0);
    var depth: u32 = 0;
    // A proxy is an array when its target is one (ECMA-262 7.2.2).
    while (vm_mod.isProxy(vm, v) and depth < 10_000) : (depth += 1) {
        if (vm.obj(v).a == 0) return vm.throwType("revoked proxy", .{});
        v = Value.object(vm.obj(v).a);
    }
    return Value.boolean(v.isObject() and vm.obj(v).class == .array);
}

/// Whether `v` is a dense array whose prototype is the realm's `Array.prototype`. A subclass's
/// instance takes the generic path, which reads its `Symbol.species`.
fn realmArray(vm: *Vm, v: Value) bool {
    return vm_mod.denseArray(vm, v) and vm.obj(v).proto == vm.realm.array;
}

/// Locked arrays need the generic path: a method can make no writes, or fail partway through.
fn thisArray(vm: *Vm, this: Value, comptime slow: []const u8) Error!?Value {
    if (!realmArray(vm, this) or vm.obj(this).lock != 0) {
        _ = try vm.slowPath(slow);
        return null;
    }
    return this;
}

/// The dense array a method that only reads works on, or null when `this` is anything else and
/// the method runs `slow`, its generic path in `builtins.js`.
fn denseThis(vm: *Vm, this: Value, comptime slow: []const u8) Error!?Value {
    if (realmArray(vm, this)) return this;
    _ = try vm.slowPath(slow);
    return null;
}

fn push(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!vm_mod.plainAppend(vm)) return vm.slowPath("arrayPush");
    const a = (try denseThis(vm, this, "arrayPush")) orelse return .hole;
    if (vm.obj(a).lock & heap_mod.lock_closed != 0) {
        if (args.len == 0) return vm.slowPath("arrayPush");
        return vm.throwType("object is not extensible", .{});
    }
    if (@import("builtin").mode != .small and args.len == 1) {
        try vm.arrayPush(a, args[0]);
        return num(@floatFromInt(vm.obj(a).b));
    }
    const n = vm.obj(a).b;
    try vm.reserve(a, n + @as(u32, @intCast(args.len)));
    const o = vm.objMut(a);
    @memcpy(vm.heap.rawMut(Value, o.a)[n..][0..args.len], args);
    o.b = n + @as(u32, @intCast(args.len));
    return num(@floatFromInt(o.b));
}

fn pop(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const a = (try denseThis(vm, this, "arrayPop")) orelse return .hole;
    const o = vm.objMut(a);
    if (o.lock & heap_mod.lock_sealed != 0) {
        if (o.b == 0) return vm.slowPath("arrayPop");
        return vm.throwType("could not delete property", .{});
    }
    if (o.b == 0) return .undefined;
    o.b -= 1;
    return vm.heap.raw(Value, o.a)[o.b];
}

fn shift(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const a = (try thisArray(vm, this, "arrayShift")) orelse return .hole;
    const o = vm.objMut(a);
    if (o.b == 0) return .undefined;
    const elems = vm.heap.rawMut(Value, o.a)[0..o.b];
    const first = elems[0];
    std.mem.copyForwards(Value, elems[0 .. elems.len - 1], elems[1..]);
    o.b -= 1;
    return first;
}

fn unshift(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!vm_mod.plainAppend(vm)) return vm.slowPath("arrayUnshift");
    const a = (try thisArray(vm, this, "arrayUnshift")) orelse return .hole;
    const n = vm.obj(a).b;
    const k: u32 = @intCast(args.len);
    try vm.reserve(a, n + k);
    const o = vm.objMut(a);
    const elems = vm.heap.rawMut(Value, o.a)[0 .. n + k];
    std.mem.copyBackwards(Value, elems[k..], elems[0..n]);
    @memcpy(elems[0..k], args);
    o.b = n + k;
    return num(@floatFromInt(o.b));
}

/// A relative index argument clamped to `[0, len]`, as slice and splice read them.
pub fn relIndex(vm: *Vm, v: Value, len: u32, default: u32) Error!u32 {
    if (v == .undefined) return default;
    const x = @trunc(try vm_mod.toNumber(vm, v));
    if (std.math.isNan(x)) return 0;
    const n: f64 = @floatFromInt(len);
    const r = if (x < 0) @max(0, n + x) else @min(x, n);
    return @intFromFloat(r);
}

fn arraySlice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return try denseSlice(vm, this, args) orelse vm.slowPath("arraySlice");
}

/// Fast dispatch can copy the slots only when no getter or conversion can run JavaScript.
pub fn denseSlice(vm: *Vm, a: Value, args: []const Value) Error!?Value {
    if (!realmArray(vm, a) or !plainSpecies(vm, a)) return null;
    if (arg(args, 0).isObject() or arg(args, 1).isObject()) return null;
    const len = vm.obj(a).b;
    const from = try relIndex(vm, arg(args, 0), len, 0);
    const to = try relIndex(vm, arg(args, 1), len, len);
    const n = if (to > from) to - from else 0;
    const out = try vm.newArray(n);
    @memcpy(vm.elementsMut(out), vm.elements(a)[from..][0..n]);
    return out;
}

fn splice(vm: *Vm, this: Value, args: []const Value) Error!Value {
    // Small builds share the species algorithms in the realm image instead of linking two.
    if (@import("builtin").mode == .small) return vm.slowPath("arraySplice");
    const a = (try thisArray(vm, this, "arraySplice")) orelse return .hole;
    if (!vm_mod.plainAppend(vm) or !plainSpecies(vm, a) or
        arg(args, 0).isObject() or arg(args, 1).isObject())
        return vm.slowPath("arraySplice");
    const len = vm.obj(a).b;
    const start = try relIndex(vm, arg(args, 0), len, 0);
    var count: u32 = if (args.len == 0) 0 else if (args.len == 1) len - start else blk: {
        const x = @trunc(try vm_mod.toNumber(vm, args[1]));
        break :blk if (std.math.isNan(x) or x < 0) 0 else @intFromFloat(@min(x, @as(f64, @floatFromInt(len - start))));
    };
    count = @min(count, len - start);
    const items: []const Value = if (args.len > 2) args[2..] else &.{};
    const k: u32 = @intCast(items.len);
    const removed = try vm.newArray(count);
    try vm.reserve(a, len - count + k);
    @memcpy(vm.elementsMut(removed), vm.elements(a)[start..][0..count]);
    const o = vm.objMut(a);
    const elems = vm.heap.rawMut(Value, o.a);
    const tail = len - start - count;
    if (k > count) {
        std.mem.copyBackwards(Value, elems[start + k ..][0..tail], elems[start + count ..][0..tail]);
    } else std.mem.copyForwards(Value, elems[start + k ..][0..tail], elems[start + count ..][0..tail]);
    @memcpy(elems[start..][0..k], items);
    o.b = len - count + k;
    return removed;
}

/// Whether concat copies array `v`'s slots as they are, and fill writes them: a realm array
/// without attributed elements. ECMA-262 reads and writes a hole through the prototype chain,
/// so the caller also checks the prototypes for elements.
fn slotCopy(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    const attributed = heap_mod.indexed | heap_mod.length_readonly;
    return o.class == .array and o.proto == vm.realm.array and o.bits & attributed == 0;
}

/// Whether `concat` on `this` and `args` observes nothing of JavaScript: `this` and each
/// object argument are realm arrays with no own named properties, `Array.prototype` keeps the
/// realm's Array with its native species, and no prototype holds `Symbol.isConcatSpreadable`
/// (ECMA-262 23.1.3.2, ArraySpeciesCreate and IsConcatSpreadable).
fn concatPlain(vm: *Vm, this: Value, args: []const Value) Error!bool {
    if (!slotCopy(vm, this) or vm.obj(this).count != 0) return false;
    for (args) |v| {
        if (!v.isObject()) continue;
        if (!slotCopy(vm, v) or vm.obj(v).count != 0) return false;
    }
    // A hole reads through the prototypes, so they must hold no element for it to stay one.
    // Not every hole sets the `holey` bit, so the check runs for every array.
    if (protoHasIndex(vm, vm.realm.array) or protoHasIndex(vm, vm.realm.object)) return false;
    if (vm.obj(Value.object(vm.realm.array)).proto != vm.realm.object) return false;
    if (!plainSpecies(vm, this)) return false;
    const spread = try vm_mod.lookup(vm, this, vm.realm.sym_is_concat_spreadable);
    assert(vm.realm.sym_is_concat_spreadable != 0);
    return spread == .value and spread.value == .undefined;
}

/// ArraySpeciesCreate can allocate directly only for the realm's original species.
fn plainSpecies(vm: *Vm, this: Value) bool {
    assert(vm.obj(this).class == .array);
    assert(vm.obj(this).proto == vm.realm.array);
    if (vm.obj(this).count != 0) return false;
    // Cache the slot, never its value. This avoids allocating a constructor key per slice.
    const all = vm_mod.props(vm, vm.realm.array);
    const slot = &vm.own_cache[vm_mod.ownSlot(vm.realm.array, @intCast(all.len))];
    if (slot.* >= all.len or !vm.heap.strIs(all[slot.*].key, "constructor")) {
        for (all, 0..) |p, i| {
            if (vm.heap.strIs(p.key, "constructor")) {
                slot.* = @intCast(i);
                break;
            }
        } else return false;
    }
    const p = all[slot.*];
    if (p.flags & (vm_mod.prop_private | vm_mod.prop_accessor) != 0) return false;
    if (!isNativeAt(vm, p.value, "Array")) return false;
    const at = p.value.payload();
    const i = vm_mod.findOwn(vm, at, vm.realm.sym_species) orelse return false;
    const species = vm_mod.props(vm, at)[i];
    return species.flags & vm_mod.prop_accessor != 0 and
        isNativeAt(vm, vm.obj(species.value).value, "%Species.get @@species");
}

/// Whether prototype object `at` has an own property whose key is an array index. An array,
/// as `Array.prototype` is, keeps its elements apart from its properties.
fn protoHasIndex(vm: *Vm, at: u32) bool {
    assert(at != 0);
    const o = vm.heap.obj(at);
    if (o.class == .array) {
        if (o.bits & heap_mod.indexed != 0) return true;
        for (vm.elements(Value.object(at))) |e| if (e != .hole) return true;
    }
    for (vm_mod.props(vm, at)) |p| {
        if (p.flags & vm_mod.prop_private != 0) continue;
        if (vm_mod.arrayIndex(vm, p.key) != null) return true;
    }
    return false;
}

fn concat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (@import("builtin").mode == .small) return vm.slowPath("arrayConcat");
    if (!try concatPlain(vm, this, args)) return vm.slowPath("arrayConcat");
    var total: u64 = vm.obj(this).b;
    var holey = vm.obj(this).bits & heap_mod.holey;
    for (args) |v| {
        const array = v.isObject();
        if (array) assert(vm.obj(v).class == .array);
        if (array) holey |= vm.obj(v).bits & heap_mod.holey;
        total += if (array) vm.obj(v).b else 1;
    }
    if (total > std.math.maxInt(u32)) return vm.throwError(vm.realm.range_error, "invalid array length");
    const out = try vm.newArray(if (holey == 0) @intCast(total) else 0);
    if (holey != 0 and total > 0) vm.setLength(out, @intCast(total));
    var at: u32 = 0;
    for (0..args.len + 1) |i| {
        const v = if (i == 0) this else args[i - 1];
        if (!v.isObject()) {
            try vm_mod.setIndex(vm, out, at, v);
            at += 1;
            continue;
        }
        const items = vm.elements(v);
        if (holey == 0) {
            @memcpy(vm.elementsMut(out)[at..][0..items.len], items);
        } else for (items, at..) |item, j| {
            if (item != .hole) try vm_mod.setIndex(vm, out, @intCast(j), item);
        }
        at += vm.obj(v).b;
    }
    assert(at == total);
    return out;
}

fn join(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = (try denseThis(vm, this, "join")) orelse return .hole;
    for (vm.elements(a)) |e| {
        if (try vm_mod.needsJs(vm, e)) return vm.slowPath("join");
    }
    const sep_v = arg(args, 0);
    const sep = if (sep_v == .undefined) try vm.key(",") else try vm_mod.toStr(vm, sep_v);
    return Value.string(try vm_mod.joinArray(vm, a, sep));
}

fn arrayToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.slowPath("arrayToString");
}

fn reverse(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const a = (try thisArray(vm, this, "arrayReverse")) orelse return .hole;
    std.mem.reverse(Value, vm.elementsMut(a));
    return a;
}

fn arrayIndexOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = (try denseThis(vm, this, "arrayIndexOf")) orelse return .hole;
    const len = vm.obj(a).b;
    if (len == 0) return num(-1);
    if (arg(args, 1).isObject()) return vm.slowPath("arrayIndexOf");
    var i = try relIndex(vm, arg(args, 1), len, 0);
    while (i < len) : (i += 1) {
        if (vm_mod.strictEquals(vm, vm.elements(a)[i], arg(args, 0))) return num(@floatFromInt(i));
    }
    return num(-1);
}

/// `lastIndexOf(x, from)`: a `from` that is present, even undefined, starts the search there.
fn arrayLastIndexOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = (try denseThis(vm, this, "arrayLastIndexOf")) orelse return .hole;
    const len: f64 = @floatFromInt(vm.obj(a).b);
    if (len == 0) return num(-1);
    if (arg(args, 1).isObject()) return vm.slowPath("arrayLastIndexOf");
    const n: f64 = if (args.len > 1) blk: {
        const x = try vm_mod.toNumber(vm, args[1]);
        break :blk if (std.math.isNan(x)) 0 else @trunc(x);
    } else len - 1;
    const start = if (n >= 0) @min(n, len - 1) else len + n;
    if (start < 0) return num(-1);
    var i: u32 = @intFromFloat(start + 1);
    while (i > 0) {
        i -= 1;
        if (vm_mod.strictEquals(vm, vm.elements(a)[i], arg(args, 0))) return num(@floatFromInt(i));
    }
    return num(-1);
}

fn arrayIncludes(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = (try denseThis(vm, this, "arrayIncludes")) orelse return .hole;
    const len = vm.obj(a).b;
    if (len == 0) return .false;
    if (arg(args, 1).isObject()) return vm.slowPath("arrayIncludes");
    var i = try relIndex(vm, arg(args, 1), len, 0);
    while (i < len) : (i += 1) {
        if (vm_mod.sameValueZero(vm, vm.elements(a)[i], arg(args, 0))) return .true;
    }
    return .false;
}

fn arrayAt(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const a = (try denseThis(vm, this, "arrayAt")) orelse return .hole;
    if (arg(args, 0).isObject()) return vm.slowPath("arrayAt");
    const len: f64 = @floatFromInt(vm.obj(a).b);
    var x = @trunc(try vm_mod.toNumber(vm, arg(args, 0)));
    if (std.math.isNan(x)) x = 0;
    if (x < 0) x += len;
    if (x < 0 or x >= len) return .undefined;
    return vm.elements(a)[@intFromFloat(x)];
}

fn fill(vm: *Vm, this: Value, args: []const Value) Error!Value {
    // A holey array without attributed elements fills its slots, as `new Array(n).fill(v)` does.
    if (!slotCopy(vm, this) or vm.obj(this).lock != 0 or !vm_mod.plainAppend(vm) or
        arg(args, 1).isObject() or arg(args, 2).isObject()) return vm.slowPath("arrayFill");
    const a = this;
    const len = vm.obj(a).b;
    const from = try relIndex(vm, arg(args, 1), len, 0);
    const to = try relIndex(vm, arg(args, 2), len, len);
    if (to > from) {
        if (from > vm.obj(a).c) return vm.slowPath("arrayFill");
        try vm.reserve(a, to);
        @memset(vm.elementsMut(a)[from..to], arg(args, 0));
    }
    vm_mod.settleHoles(vm, a);
    return a;
}

/// Both native iterator kinds check the live length at each step.
fn nativeSource(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    return o.class == .typed or (o.class == .array and o.bits & heap_mod.has_accessor == 0);
}

fn arrayKeys(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!nativeSource(vm, this)) return vm.slowPath("arrayKeys");
    return iter.newIter(vm, this, 0);
}

fn arrayValues(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!nativeSource(vm, this)) return vm.slowPath("arrayValues");
    return iter.newIter(vm, this, 1);
}

fn arrayEntries(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!nativeSource(vm, this)) return vm.slowPath("arrayEntries");
    return iter.newIter(vm, this, 2);
}

fn flat(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (@import("builtin").mode == .small) return vm.slowPath("arrayFlat");
    const a = (try denseThis(vm, this, "arrayFlat")) orelse return .hole;
    const depth_v = arg(args, 0);
    if (!plainSpecies(vm, a) or depth_v.isObject()) return vm.slowPath("arrayFlat");
    const d = if (depth_v == .undefined) 1 else @trunc(try vm_mod.toNumber(vm, depth_v));
    if (d > 32) return vm.slowPath("arrayFlat");
    var depth: u32 = if (d > 0) @intFromFloat(d) else 0;
    var current = a;
    while (depth > 0) : (depth -= 1) {
        const out = try vm.newArray(0);
        var nested = false;
        var i: u32 = 0;
        while (i < vm.obj(current).b) : (i += 1) {
            const e = vm.elements(current)[i];
            if (vm_mod.isProxy(vm, e)) return vm.slowPath("arrayFlat");
            if (e.isObject() and vm.obj(e).class == .array) {
                if (!vm_mod.denseArray(vm, e)) return vm.slowPath("arrayFlat");
                nested = true;
                var j: u32 = 0;
                while (j < vm.obj(e).b) : (j += 1) try vm.arrayPush(out, vm.elements(e)[j]);
            } else try vm.arrayPush(out, e);
        }
        current = out;
        if (!nested) break;
    }
    if (current == a) return arraySlice(vm, a, &.{});
    return current;
}

fn numberIsFinite(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = vm;
    _ = this;
    const v = arg(args, 0);
    return Value.boolean(v.isNumber() and std.math.isFinite(v.asNumber()));
}

fn numberIsInteger(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = vm;
    _ = this;
    const v = arg(args, 0);
    return Value.boolean(v.isNumber() and std.math.isFinite(v.asNumber()) and @trunc(v.asNumber()) == v.asNumber());
}

fn numberIsSafeInteger(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const is_int = try numberIsInteger(vm, this, args);
    return Value.boolean(is_int == .true and @abs(args[0].asNumber()) <= 9007199254740991);
}

fn numberIsNaN(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = vm;
    _ = this;
    const v = arg(args, 0);
    return Value.boolean(v.isNumber() and std.math.isNan(v.asNumber()));
}

fn thisNumber(vm: *Vm, this: Value) Error!f64 {
    if (this.isNumber()) return this.asNumber();
    if (this.isObject() and vm.obj(this).class == .box and vm.obj(this).value.isNumber()) return vm.obj(this).value.asNumber();
    return vm.throwType("not a number", .{});
}

fn numberValueOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return num(try thisNumber(vm, this));
}

fn numberToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const x = try thisNumber(vm, this);
    const radix_v = arg(args, 0);
    const radix: f64 = if (radix_v == .undefined) 10 else try digitsArg(vm, radix_v);
    if (radix < 2 or radix > 36) return vm.throwError(vm.realm.range_error, "toString() radix argument must be between 2 and 36");
    if (radix == 10) return Value.string(try vm_mod.numberString(vm, x));
    var buf: [1100]u8 = undefined;
    return str(vm, number.toStringRadix(x, @intFromFloat(radix), &buf));
}

/// ToIntegerOrInfinity of a digits argument (ECMA-262 21.1.3.3, 21.1.3.2, 21.1.3.5).
fn digitsArg(vm: *Vm, v: Value) Error!f64 {
    const d = if (v == .undefined) 0 else @trunc(try vm_mod.toNumber(vm, v));
    const out = if (std.math.isNan(d)) 0 else d;
    assert(!std.math.isNan(out));
    return out;
}

fn digitsRange(vm: *Vm, d: f64, lo: f64) Error!u8 {
    if (d < lo or d > 100) return vm.throwError(vm.realm.range_error, "invalid number of digits");
    assert(d >= 0);
    return @intFromFloat(d);
}

fn toFixed(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const x = try thisNumber(vm, this);
    const d = try digitsArg(vm, arg(args, 0));
    const f = try digitsRange(vm, d, 0);
    var buf: [256]u8 = undefined;
    return str(vm, number.toFixed(x, f, &buf));
}

fn toPrecision(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const x = try thisNumber(vm, this);
    if (arg(args, 0) == .undefined) return Value.string(try vm_mod.numberString(vm, x));
    const d = try digitsArg(vm, arg(args, 0));
    if (!std.math.isFinite(x)) return Value.string(try vm_mod.numberString(vm, x));
    const p = try digitsRange(vm, d, 1);
    var buf: [256]u8 = undefined;
    return str(vm, number.toPrecision(x, p, &buf));
}

fn toExponential(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const x = try thisNumber(vm, this);
    var buf: [256]u8 = undefined;
    const d = try digitsArg(vm, arg(args, 0));
    if (!std.math.isFinite(x)) return Value.string(try vm_mod.numberString(vm, x));
    if (arg(args, 0) == .undefined) return str(vm, number.toExponential(x, null, &buf));
    return str(vm, number.toExponential(x, try digitsRange(vm, d, 0), &buf));
}

/// Without Intl, `toLocaleString` uses the number's `toString`.
fn toLocaleString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return Value.string(try vm_mod.numberString(vm, try thisNumber(vm, this)));
}

fn thisBoolean(vm: *Vm, this: Value) Error!bool {
    if (this == .true or this == .false) return this == .true;
    if (this.isObject() and vm.obj(this).class == .box) {
        const v = vm.obj(this).value;
        if (v == .true or v == .false) return v == .true;
    }
    return vm.throwType("not a boolean", .{});
}

fn booleanToString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return str(vm, if (try thisBoolean(vm, this)) "true" else "false");
}

fn booleanValueOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return Value.boolean(try thisBoolean(vm, this));
}

const MathOp = enum {
    abs,
    ceil,
    floor,
    round,
    trunc,
    sign,
    sqrt,
    cbrt,
    exp,
    expm1,
    log,
    log2,
    log10,
    log1p,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    fround,
    f16round,
    clz32,
};

fn mathFn(comptime m: MathOp) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = this;
            const x = try vm_mod.toNumber(vm, arg(args, 0));
            return num(apply(m, x));
        }
    }.f;
}

fn apply(comptime m: MathOp, x: f64) f64 {
    const libm = @import("libm.zig");
    return switch (m) {
        .abs => @abs(x),
        .ceil => @ceil(x),
        .floor => @floor(x),
        .round => blk: {
            // Adding half first can round an odd integer up at the precision boundary.
            const lower = @floor(x);
            break :blk if (x - lower >= 0.5) @ceil(x) else lower;
        },
        .trunc => @trunc(x),
        .sign => if (std.math.isNan(x) or x == 0) x else if (x > 0) 1 else -1,
        .sqrt => @sqrt(x),
        .cbrt => std.math.cbrt(x),
        .exp => libm.exp(x),
        .expm1 => libm.expm1(x),
        .log => @log(x),
        .log2 => if (x > 0 and x < std.math.floatMin(f64)) @log2(x * 0x1p54) - 54 else @log2(x),
        .log10 => @log10(x),
        .log1p => libm.log1p(x),
        .sin => @sin(x),
        .cos => @cos(x),
        .tan => @tan(x),
        .asin => libm.asin(x),
        .acos => libm.acos(x),
        .atan => libm.atan(x),
        .sinh => libm.sinh(x),
        .cosh => libm.cosh(x),
        .tanh => libm.tanh(x),
        .asinh => libm.asinh(x),
        .acosh => libm.acosh(x),
        .atanh => libm.atanh(x),
        .fround => @floatCast(@as(f32, @floatCast(x))),
        .f16round => @floatCast(@as(f16, @floatCast(x))),
        .clz32 => @floatFromInt(@clz(number.toUint32(x))),
    };
}

fn imul(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const a: i32 = @bitCast(number.toUint32(try vm_mod.toNumber(vm, arg(args, 0))));
    const b: i32 = @bitCast(number.toUint32(try vm_mod.toNumber(vm, arg(args, 1))));
    return num(@floatFromInt(a *% b));
}

fn atan2(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return num(@import("libm.zig").atan2(try vm_mod.toNumber(vm, arg(args, 0)), try vm_mod.toNumber(vm, arg(args, 1))));
}

fn mathPow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return num(ops.pow(try vm_mod.toNumber(vm, arg(args, 0)), try vm_mod.toNumber(vm, arg(args, 1))));
}

fn mathMax(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    var r = -std.math.inf(f64);
    for (args) |a| {
        const x = try vm_mod.toNumber(vm, a);
        if (std.math.isNan(x)) r = x else if (!std.math.isNan(r) and (x > r or (x == 0 and r == 0 and !std.math.signbit(x)))) r = x;
    }
    return num(r);
}

fn mathMin(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    var r = std.math.inf(f64);
    for (args) |a| {
        const x = try vm_mod.toNumber(vm, a);
        if (std.math.isNan(x)) r = x else if (!std.math.isNan(r) and (x < r or (x == 0 and r == 0 and std.math.signbit(x)))) r = x;
    }
    return num(r);
}

fn hypot(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    // Fold C's hypot over the arguments, so the result has its rounding.
    var r: f64 = 0;
    var first = true;
    for (args) |a| {
        const x = try vm_mod.toNumber(vm, a);
        r = if (first) @abs(x) else @import("libm.zig").hypot(r, x);
        first = false;
    }
    return num(r);
}

/// xorshift64* seeded by the host, so a run replays from its seed, unless host sources draw.
fn random(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    if (vm.journal) |*s| {
        if (s.number) |f| {
            const n = s.read(f);
            assert(n >= 0);
            return num(if (n < 1) n else 0);
        }
    }
    var x = vm.random_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    vm.random_state = x;
    const bits = (x *% 0x2545F4914F6CDD1D) >> 11;
    return num(@as(f64, @floatFromInt(bits)) / 9007199254740992.0);
}

fn collectionCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const id = vm.obj(vm.current_native).a;
    const name = builtins.table[id].path;
    const class: heap_mod.Class, var proto: u32, const adder: u32 = switch (id) {
        builtins.nativeId("Map") => .{ .map, vm.realm.map, builtins.nativeId("Map.prototype.set") },
        builtins.nativeId("Set") => .{ .set, vm.realm.set, builtins.nativeId("Set.prototype.add") },
        builtins.nativeId("WeakMap") => .{ .weakmap, vm.realm.weakmap, builtins.nativeId("WeakMap.prototype.set") },
        builtins.nativeId("WeakSet") => .{ .weakset, vm.realm.weakset, builtins.nativeId("WeakSet.prototype.add") },
        else => unreachable,
    };
    if (!vm.constructing) {
        if (class == .weakmap or class == .weakset) return vm.throwType("must be called with new", .{});
        return vm.throwType("{s} constructor requires 'new'", .{name});
    }
    // The adder lookup observes the subclass before the first iterator step.
    if (vm.from_super) {
        const p = try vm_mod.getProp(vm, vm.frame().new_target, try vm.key("prototype"));
        if (p.isObject()) proto = p.payload();
    }
    assert(proto != 0);
    const out = try vm.newObject(proto, class);
    const src = arg(args, 0);
    if (src.isNullish()) return out;
    if (!try fillDense(vm, out, src, adder)) _ = try vm.slowPath(name);
    return out;
}

// Dense values and the original adder need no calls or intermediate array. Check the
// entire input before insertion so an observable entry or a weak key error runs in order.
fn fillDense(vm: *Vm, out: Value, src: Value, adder: u32) Error!bool {
    if (!vm_mod.denseArray(vm, src)) return false;
    const class = vm.obj(out).class;
    const pairs = class == .map or class == .weakmap;
    const weak = class == .weakmap or class == .weakset;
    const method = try vm_mod.lookup(vm, out, try vm.key(if (pairs) "set" else "add"));
    if (method != .value or !method.value.isObject()) return false;
    const f = vm.obj(method.value);
    if (f.class != .native or f.a != adder or !iter.iterable(vm, src)) return false;
    if (vm.obj(src).b == 0) return true;
    const items = vm.elements(src);
    if (pairs or weak) for (items) |v| {
        if (pairs and (!vm_mod.denseArray(vm, v) or vm.obj(v).b < 2)) return false;
        if (weak and !canBeHeldWeakly(vm, if (pairs) vm.elements(v)[0] else v)) return false;
    };
    for (items) |v| {
        if (pairs) {
            const entry = vm.elements(v);
            try put(vm, out, entry[0], entry[1]);
        } else try put(vm, out, v, .undefined);
    }
    return true;
}

// A WeakMap or WeakSet holds its entries as ephemerons, which the collector clears once their
// keys die (`gc.zig`). WeakRef retains its target and registries never schedule cleanup jobs.

/// Whether `v` can be a weak key: an object, or a symbol that `Symbol.for` did not register.
fn canBeHeldWeakly(vm: *Vm, v: Value) bool {
    if (v.isObject()) return true;
    if (!v.isSymbol()) return false;
    for (vm_mod.props(vm, vm.realm.sym_registry)) |p| {
        if (p.value == v) return false;
    }
    return true;
}

fn thisWeak(vm: *Vm, this: Value, class: heap_mod.Class) Error!Value {
    if (this.isObject() and vm.obj(this).class == class) return this;
    return vm.throwType("{s} object expected", .{switch (class) {
        .weakmap => "WeakMap",
        .weakset => "WeakSet",
        .weakref => "WeakRef",
        .registry => "FinalizationRegistry",
        else => unreachable,
    }});
}

fn weakMapSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const m = try thisWeak(vm, this, .weakmap);
    if (!canBeHeldWeakly(vm, arg(args, 0))) return vm.throwType("invalid value used as WeakMap key", .{});
    try put(vm, m, arg(args, 0), arg(args, 1));
    return m;
}

fn weakMapGet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const m = try thisWeak(vm, this, .weakmap);
    const i = try find(vm, m, arg(args, 0)) orelse return .undefined;
    assert(vm.obj(m).a != 0);
    return vm.heap.raw(Value, vm.obj(m).a)[i * 2 + 1];
}

fn weakSetAdd(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisWeak(vm, this, .weakset);
    if (!canBeHeldWeakly(vm, arg(args, 0))) return vm.throwType("invalid value used as WeakSet key", .{});
    try put(vm, s, arg(args, 0), .undefined);
    return s;
}

fn weakHas(comptime class: heap_mod.Class) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const c = try thisWeak(vm, this, class);
            return Value.boolean(try find(vm, c, arg(args, 0)) != null);
        }
    }.f;
}

fn weakDelete(comptime class: heap_mod.Class) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = try thisWeak(vm, this, class);
            return removeEntry(vm, this, arg(args, 0));
        }
    }.f;
}

fn weakRefCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    if (!canBeHeldWeakly(vm, arg(args, 0))) return vm.throwType("invalid target", .{});
    const r = try vm.newObject(vm.realm.weakref, .weakref);
    vm.objMut(r).value = arg(args, 0);
    return r;
}

fn weakRefDeref(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const r = try thisWeak(vm, this, .weakref);
    return vm.obj(r).value;
}

fn registryCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) return vm.throwType("must be called with new", .{});
    if (!vm_mod.isCallable(vm, arg(args, 0))) return vm.throwType("cleanup must be callable", .{});
    return vm.newObject(vm.realm.registry, .registry);
}

fn registryRegister(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = try thisWeak(vm, this, .registry);
    if (!canBeHeldWeakly(vm, arg(args, 0))) return vm.throwType("invalid target", .{});
    if (arg(args, 0) == arg(args, 1)) return vm.throwType("held value cannot be the target", .{});
    // With no cleanup jobs, unregister observes only whether any cell has this token.
    const token = arg(args, 2);
    if (token != .undefined) {
        if (!canBeHeldWeakly(vm, token)) return vm.throwType("invalid unregister token", .{});
        try put(vm, this, token, .undefined);
    }
    return .undefined;
}

fn registryUnregister(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = try thisWeak(vm, this, .registry);
    if (!canBeHeldWeakly(vm, arg(args, 0))) return vm.throwType("invalid unregister token", .{});
    return removeEntry(vm, this, arg(args, 0));
}

fn thisCollection(vm: *Vm, this: Value, class: heap_mod.Class) Error!Value {
    if (this.isObject() and vm.obj(this).class == class) return this;
    return vm.throwType("{s} object expected", .{if (class == .set) "Set" else "Map"});
}

/// The entry index of key `k` in collection `c`.
// A collection keeps its entries in insertion order in `a`: `b` entries used, `c` live, a
// deleted entry's key a hole. From `index_min` entries on, `d` holds a hash index over them:
// a raw cell of `u32` slots, twice the entries' capacity, each an entry's position plus one,
// probed linearly. The collector moves cells, which changes the hashes of objects and
// symbols, so a collection clears `d` (`gc.zig`) and the next lookup builds the index again.
const index_min = 16;

/// The hash of a key, consistent with SameValueZero: a string by its code units, a number by
/// its value with -0 as +0 and one NaN, anything else by its bits.
fn keyHash(vm: *Vm, k: Value) u32 {
    var h: u64 = 0xcbf29ce484222325;
    if (k.isString()) {
        const at = k.payload();
        if (vm.heap.strWide(at)) {
            for (vm.heap.wideUnits(at)) |u| h = (h ^ u) *% 0x100000001b3;
        } else {
            for (vm.heap.narrow(at)) |u| h = (h ^ u) *% 0x100000001b3;
        }
    } else if (k.isNumber()) {
        const x = k.asNumber();
        const canonical: f64 = if (x == 0) 0 else if (std.math.isNan(x)) std.math.nan(f64) else x;
        const bits: u64 = @bitCast(canonical);
        // Small integers have zero low mantissa bits. Use the high product bits for probing.
        return @truncate(((bits ^ (bits >> 32)) *% 0x9E3779B97F4A7C15) >> 32);
    } else if (k.isBigInt()) {
        h = (h ^ bigint.hash(vm, k)) *% 0x9E3779B97F4A7C15;
    } else {
        h = (h ^ @backingInt(k)) *% 0x9E3779B97F4A7C15;
    }
    return @truncate(h ^ (h >> 29));
}

/// The index of collection `c`, built if it has none, or null when it is small or the heap
/// has no room for one, where a lookup scans the entries instead. A heap that can still grow
/// grows first: until it did, each lookup would scan. The checks on `d` keep a snapshot's
/// bytes from naming another cell as an index.
fn indexOf(vm: *Vm, c: Value) Error!?[]u32 {
    const o = vm.obj(c);
    if (o.b < index_min) return null;
    const slots = (vm.heap.header(o.a).size - 16) / 16 * 2;
    assert(std.math.isPowerOfTwo(slots));
    if (o.d != 0 and o.d % 16 == 0 and o.d + 16 <= vm.heap.top) {
        const h = vm.heap.header(o.d);
        const bytes = @backingInt(heap_mod.RawKind.bytes);
        if (h.kind == .raw and h.flags == bytes and h.size == 16 + slots * 4) {
            return vm.heap.rawMut(u32, o.d)[0..slots];
        }
    }
    const cell = vm.heap.rawCell(.bytes, slots * 4) catch |err| {
        if (vm.gc_retry or !vm.heap.growable()) return null;
        return err;
    };
    const index = vm.heap.rawMut(u32, cell)[0..slots];
    @memset(index, 0);
    const fresh = vm.objMut(c);
    fresh.d = cell;
    const entries = vm.heap.raw(Value, fresh.a);
    var i: u32 = 0;
    while (i < fresh.b) : (i += 1) {
        if (entries[i * 2] != .hole) indexAdd(vm, index, entries[i * 2], i);
    }
    return index;
}

/// Adds entry `i` with key `k` to `index`, which has an empty slot: it holds twice as many
/// slots as the collection has room for entries.
fn indexAdd(vm: *Vm, index: []u32, k: Value, i: u32) void {
    const mask: u32 = @intCast(index.len - 1);
    var at = keyHash(vm, k) & mask;
    var probes: u32 = 0;
    while (index[at] != 0) : (probes += 1) {
        assert(probes < index.len);
        at = (at + 1) & mask;
    }
    index[at] = i + 1;
}

fn find(vm: *Vm, c: Value, k: Value) Error!?u32 {
    return probe(vm, c, k, null);
}

/// A miss leaves the insertion slot valid until the collection grows or moves.
fn probe(vm: *Vm, c: Value, k: Value, vacant: ?*?*u32) Error!?u32 {
    const o = vm.obj(c);
    if (o.a == 0) return null;
    if (try indexOf(vm, c)) |index| {
        const fresh = vm.obj(c);
        const entries = vm.heap.raw(Value, fresh.a);
        const mask: u32 = @intCast(index.len - 1);
        var at = keyHash(vm, k) & mask;
        var probes: u32 = 0;
        while (index[at] != 0 and probes < index.len) : (probes += 1) {
            const i = index[at] - 1;
            const live = i < fresh.b and entries[i * 2] != .hole;
            if (live and (entries[i * 2] == k or vm_mod.sameValueZero(vm, entries[i * 2], k))) return i;
            at = (at + 1) & mask;
        }
        if (vacant) |slot| {
            if (index[at] == 0) slot.* = &index[at];
        }
        return null;
    }
    const entries = vm.heap.raw(Value, o.a);
    var i: u32 = 0;
    while (i < o.b) : (i += 1) {
        if (entries[i * 2] != .hole and vm_mod.sameValueZero(vm, entries[i * 2], k)) return i;
    }
    return null;
}

/// Sets key `k` to `v`, appending a new entry. -0 keys normalize to +0.
fn put(vm: *Vm, c: Value, k: Value, v: Value) Error!void {
    const key = if (k.isNumber() and k.asNumber() == 0) num(0) else k;
    var vacant: ?*u32 = null;
    if (try probe(vm, c, key, &vacant)) |i| {
        vm.heap.rawMut(Value, vm.obj(c).a)[i * 2 + 1] = v;
        return;
    }
    const o = vm.obj(c);
    const cap: u32 = if (o.a == 0) 0 else (vm.heap.header(o.a).size - 16) / 16;
    if (o.b == cap) {
        const fresh_cap = @max(8, cap * 2);
        const cell = try vm.heap.rawCell(.values, fresh_cap * 16);
        const fresh = vm.objMut(c);
        if (fresh.a != 0) @memcpy(vm.heap.rawMut(Value, cell)[0 .. fresh.b * 2], vm.heap.raw(Value, fresh.a)[0 .. fresh.b * 2]);
        for (vm.heap.rawMut(Value, cell)[fresh.b * 2 ..]) |*e| e.* = .undefined;
        fresh.a = cell;
        // The index has the old capacity's slots: the next lookup builds one for the new.
        fresh.d = 0;
        vacant = null;
    }
    const fresh = vm.objMut(c);
    const entries = vm.heap.rawMut(Value, fresh.a);
    entries[fresh.b * 2] = key;
    entries[fresh.b * 2 + 1] = v;
    if (vacant) |slot| slot.* = fresh.b + 1;
    fresh.b += 1;
    fresh.c += 1;
}

fn mapGet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const m = try thisCollection(vm, this, .map);
    const i = try find(vm, m, arg(args, 0)) orelse return .undefined;
    return vm.heap.raw(Value, vm.obj(m).a)[i * 2 + 1];
}

fn mapSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const m = try thisCollection(vm, this, .map);
    try put(vm, m, arg(args, 0), arg(args, 1));
    return m;
}

fn setAdd(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const s = try thisCollection(vm, this, .set);
    try put(vm, s, arg(args, 0), .undefined);
    return s;
}

/// Deletes key `k` from collection `c`, leaving a hole that iteration skips.
fn removeEntry(vm: *Vm, c: Value, k: Value) Error!Value {
    const i = try find(vm, c, k) orelse return .false;
    const o = vm.objMut(c);
    vm.heap.rawMut(Value, o.a)[i * 2] = .hole;
    vm.heap.rawMut(Value, o.a)[i * 2 + 1] = .undefined;
    o.c -= 1;
    return .true;
}

fn Collection(comptime class: heap_mod.Class) type {
    return struct {
        fn has(vm: *Vm, this: Value, args: []const Value) Error!Value {
            const c = try thisCollection(vm, this, class);
            return Value.boolean(try find(vm, c, arg(args, 0)) != null);
        }

        fn delete(vm: *Vm, this: Value, args: []const Value) Error!Value {
            return removeEntry(vm, try thisCollection(vm, this, class), arg(args, 0));
        }

        fn clear(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            const o = vm.objMut(try thisCollection(vm, this, class));
            if (o.a != 0) @memset(vm.heap.rawMut(Value, o.a)[0 .. o.b * 2], .hole);
            o.c = 0;
            return .undefined;
        }

        fn size(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            const c = try thisCollection(vm, this, class);
            assert(vm.obj(c).c <= vm.obj(c).b);
            return num(@floatFromInt(vm.obj(c).c));
        }

        fn keys(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            return iter.newIter(vm, try thisCollection(vm, this, class), 0);
        }

        fn values(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            return iter.newIter(vm, try thisCollection(vm, this, class), 1);
        }

        fn entries(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            return iter.newIter(vm, try thisCollection(vm, this, class), 2);
        }
    };
}

/// `Iterator`, an abstract class: only `super(...)` of a class that extends it constructs one.
fn iteratorCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    if (!vm.constructing) return vm.throwType("constructor requires 'new'", .{});
    if (!vm.from_super) return vm.throwType("abstract class not constructable", .{});
    assert(vm.realm.iterator_proto != 0);
    return vm.newObject(vm.realm.iterator_proto, .plain);
}

fn iteratorNext(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const brand: u32 = switch (vm.obj(vm.current_native).a) {
        builtins.nativeId("MapIterator.prototype.next") => 1,
        builtins.nativeId("SetIterator.prototype.next") => 2,
        else => 0,
    };
    if (brand == 0 and (!this.isObject() or vm.obj(this).class != .iter))
        return vm.slowPath("arrayNext");
    if (!this.isObject() or vm.obj(this).class != .iter or vm.obj(this).pad2 != brand)
        return vm.throwType("not an iterator", .{});
    var position = Value.number(0);
    // A collection retries this native from the start, so the cursor moves back with it.
    const saved = .{ vm.obj(this).b, vm.obj(this).value };
    errdefer {
        vm.objMut(this).b = saved[0];
        vm.objMut(this).value = saved[1];
    }
    const v = try iter.next(vm, this, &position);
    const result = try vm.newObject(vm.realm.object, .plain);
    try vm_mod.setOwn(vm, result, try vm.key("value"), v orelse .undefined, 0);
    try vm_mod.setOwn(vm, result, try vm.key("done"), Value.boolean(v == null), 0);
    return result;
}

/// Whether `v` is the native function at table path `path`.
fn isNativeAt(vm: *Vm, v: Value, comptime path: []const u8) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    return o.class == .native and o.a == builtins.nativeId(path);
}

/// `v.constructor`, or null when JavaScript decides it: a getter or a proxy.
fn constructorOf(vm: *Vm, v: Value) Error!?Value {
    return switch (try vm_mod.lookup(vm, v, try vm.key("constructor"))) {
        .value => |c| c,
        .accessor, .proxy => null,
    };
}

/// Whether SpeciesConstructor(`p`, %Promise%) is the realm's Promise without running
/// JavaScript: `p.constructor` is undefined, or the native Promise with its native species
/// getter.
fn promiseSpecies(vm: *Vm, p: Value) Error!bool {
    assert(promise.isPromise(vm, p));
    const c = try constructorOf(vm, p) orelse return false;
    if (c == .undefined) return true;
    if (!isNativeAt(vm, c, "Promise")) return false;
    const found = try vm_mod.lookup(vm, c, vm.realm.sym_species);
    if (found != .accessor) return false;
    return isNativeAt(vm, vm.obj(found.accessor).value, "%Species.get @@species");
}

/// Adoption can skip the unused derived promise only when neither `then` nor species runs JS.
pub fn canAdopt(vm: *Vm, p: Value, then: Value) Error!bool {
    if (!promise.isPromise(vm, p)) return false;
    if (!isNativeAt(vm, then, "Promise.prototype.then")) return false;
    return promiseSpecies(vm, p);
}

/// PromiseResolve(%Promise%, x). Another constructor, or a promise whose `constructor` is not
/// the native Promise, takes the slow path `promiseResolve`.
fn promiseResolve(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const x = arg(args, 0);
    if (!isNativeAt(vm, this, "Promise")) return vm.slowPath("promiseResolve");
    if (promise.isPromise(vm, x)) {
        const c = try constructorOf(vm, x) orelse return vm.slowPath("promiseResolve");
        if (!isNativeAt(vm, c, "Promise")) return vm.slowPath("promiseResolve");
        return x;
    }
    if (try promise.needsLookup(vm, x)) return vm.slowPath("promiseResolve");
    return promise.toPromise(vm, x);
}

fn promiseReject(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!isNativeAt(vm, this, "Promise")) return vm.slowPath("promiseReject");
    const p = try promise.create(vm);
    try promise.reject(vm, p, arg(args, 0));
    return p;
}

/// `then` for a promise whose species is the realm's Promise. Any other takes the slow path
/// `promiseThen`, which builds the derived promise through the species constructor.
fn promiseThen(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!promise.isPromise(vm, this)) return vm.throwType("not a promise", .{});
    if (!try promiseSpecies(vm, this)) return vm.slowPath("promiseThen");
    return performThen(vm, this, arg(args, 0), arg(args, 1));
}

/// PerformPromiseThen with a derived promise of the realm's Promise.
fn performThen(vm: *Vm, p: Value, ok: Value, err: Value) Error!Value {
    assert(promise.isPromise(vm, p));
    const derived = try promise.create(vm);
    const on_ok = if (vm_mod.isCallable(vm, ok)) ok else .undefined;
    const on_err = if (vm_mod.isCallable(vm, err)) err else .undefined;
    try promise.addReaction(vm, p, on_ok, on_err, derived, 0);
    return derived;
}

/// `__intrinsics.performThen(p, onFulfilled, onRejected)`, for `builtins.js`.
fn performThenNative(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const p = arg(args, 0);
    if (!promise.isPromise(vm, p)) return vm.throwType("not a promise", .{});
    return performThen(vm, p, arg(args, 1), arg(args, 2));
}

/// `__intrinsics.promiseAllReady(C, list)`, for `builtins.js`: whether `Promise.all` with
/// constructor `C` over `list` reads only data properties and calls only natives that run no
/// JavaScript before its loop adds the reactions. `C` is a native Promise whose `resolve` is
/// the native one. `list` is a dense array without accessors whose iterator and its `next` are
/// the native ones. Every element is a promise whose `constructor` is `C` and whose `then` and
/// species are the native ones (ECMA-262 27.2.4.1, 27.2.4.7.1 and 27.2.5.4).
fn promiseAllReady(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const c = arg(args, 0);
    const list = arg(args, 1);
    if (!isNativeAt(vm, c, "Promise")) return .false;
    if (!isNativeAt(vm, try dataOf(vm, c, try vm.key("resolve")), "Promise.resolve")) return .false;
    if (!realmArray(vm, list) or !nativeSource(vm, list) or vm.obj(list).value.isObject())
        return .false;
    const values = try dataOf(vm, list, vm.realm.sym_iterator);
    if (!isNativeAt(vm, values, "Array.prototype.values")) return .false;
    const next = try dataOf(vm, Value.object(vm.realm.iterator), try vm.key("next"));
    if (!isNativeAt(vm, next, "ArrayIterator.prototype.next")) return .false;
    const then_key = try vm.key("then");
    const o = vm.obj(list);
    if (o.b > o.c) return .false;
    // Promises without own properties that share a checked prototype read the same values.
    var checked: u32 = 0;
    for (vm.heap.raw(Value, o.a)[0..o.b]) |x| {
        if (!promise.isPromise(vm, x)) return .false;
        const p = vm.obj(x);
        if (checked != 0 and p.count == 0 and p.proto == checked) continue;
        if ((try constructorOf(vm, x)) != c) return .false;
        if (!isNativeAt(vm, try dataOf(vm, x, then_key), "Promise.prototype.then")) return .false;
        if (!try promiseSpecies(vm, x)) return .false;
        checked = if (p.count == 0) p.proto else 0;
    }
    assert(o.b <= o.c);
    return .true;
}

/// `__intrinsics.promiseAllElement(state, i)`, for `builtins.js`: the resolve element function
/// of index `i` for a `Promise.all` whose state array `state` holds the values, the resolve
/// function of the result and the count of elements left (ECMA-262 27.2.4.1.3).
fn promiseAllElement(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const state = arg(args, 0);
    const i = arg(args, 1);
    if (!realmArray(vm, state) or vm.elements(state).len != 3) return vm.throwType("bad state", .{});
    const resolve = vm.elements(state)[1];
    const resolving = resolve.isObject() and vm.obj(resolve).class == .native and
        vm.obj(resolve).a == @backingInt(builtins.Special.resolve_fn);
    if (!resolving or !i.isNumber()) return vm.throwType("bad state", .{});
    const index = i.asNumber();
    if (!(index >= 0 and index < @as(f64, @floatFromInt(vm.elements(vm.elements(state)[0]).len))))
        return vm.throwType("bad state", .{});
    const f = try builtins.newNative(vm, @backingInt(builtins.Special.all_element));
    vm.objMut(f).value = state;
    vm.objMut(f).b = @intFromFloat(index);
    assert(vm.obj(f).c == 0);
    return f;
}

/// The value of data property `key` of `v` or its prototypes, or `undefined` for a getter, a
/// proxy or a missing property. It runs no JavaScript.
fn dataOf(vm: *Vm, v: Value, key: u32) Error!Value {
    return switch (try vm_mod.lookup(vm, v, key)) {
        .value => |found| found,
        .accessor, .proxy => .undefined,
    };
}

/// `__intrinsics.isPromise(v)`: IsPromise (ECMA-262 27.2.1.6), for `builtins.js`.
fn isPromiseNative(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    assert(vm.realm.global != 0);
    return Value.boolean(promise.isPromise(vm, arg(args, 0)));
}

fn thisDate(vm: *Vm, this: Value) Error!f64 {
    if (this.isObject() and vm.obj(this).class == .date) return vm.obj(this).value.asNumber();
    return vm.throwType("not a Date object", .{});
}

fn newDate(vm: *Vm, t: f64) Error!Value {
    const d = try vm.newObject(vm.realm.date, .date);
    vm.objMut(d).value = num(t);
    return d;
}

fn dateCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (!vm.constructing) {
        var buf: [64]u8 = undefined;
        return str(vm, date.toString(vm.now(), &buf));
    }
    if (args.len == 0) return newDate(vm, vm.now());
    if (args.len == 1) {
        const v = args[0];
        if (v.isObject() and vm.obj(v).class == .date) return newDate(vm, vm.obj(v).value.asNumber());
        if (v.isObject()) return vm.slowPath("dateFromObject");
        if (v.isString()) return newDate(vm, date.parse(vm_mod.input(vm, v.payload())));
        const t = try vm_mod.toNumber(vm, v);
        return newDate(vm, if (std.math.isFinite(t) and @abs(t) <= 8.64e15) @trunc(t) + 0 else std.math.nan(f64));
    }
    return newDate(vm, try timeFromParts(vm, args));
}

fn timeFromParts(vm: *Vm, args: []const Value) Error!f64 {
    var parts: [7]f64 = .{ std.math.nan(f64), 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(args.len, 7)], 0..) |a, i| parts[i] = try vm_mod.toNumber(vm, a);
    if (std.math.isFinite(parts[0])) {
        const y = @trunc(parts[0]);
        if (y >= 0 and y <= 99) parts[0] = 1900 + y;
    }
    return date.makeTime(parts[0], parts[1], parts[2], parts[3], parts[4], parts[5], parts[6]);
}

fn dateNow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return num(vm.now());
}

fn dateParse(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = try vm_mod.toStr(vm, arg(args, 0));
    return num(date.parse(vm_mod.input(vm, s)));
}

fn dateUTC(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return num(try timeFromParts(vm, args));
}

fn dateGetTime(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return num(try thisDate(vm, this));
}

fn dateSetTime(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = try thisDate(vm, this);
    const t = try vm_mod.toNumber(vm, arg(args, 0));
    const clipped = if (std.math.isFinite(t) and @abs(t) <= 8.64e15) @trunc(t) + 0 else std.math.nan(f64);
    vm.objMut(this).value = num(clipped);
    return num(clipped);
}

fn dateTimezoneOffset(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const t = try thisDate(vm, this);
    return num(if (std.math.isNan(t)) t else 0);
}

fn dateToISOString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const t = try thisDate(vm, this);
    if (!std.math.isFinite(t)) return vm.throwError(vm.realm.range_error, "invalid time value");
    var buf: [32]u8 = undefined;
    return str(vm, date.toISOString(t, &buf));
}

fn dateToJSON(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    return vm.slowPath("dateJSON");
}

const DateForm = enum { full, date, time, utc };

fn dateString(comptime form: DateForm) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            const t = try thisDate(vm, this);
            var buf: [64]u8 = undefined;
            return str(vm, switch (form) {
                .full => date.toString(t, &buf),
                .date => date.toDateString(t, &buf),
                .time => date.toTimeString(t, &buf),
                .utc => date.toUTCString(t, &buf),
            });
        }
    }.f;
}

const Field = enum { year, month, day, weekday, hour, minute, second, ms };

fn dateGetter(comptime field: Field) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            _ = args;
            const t = try thisDate(vm, this);
            if (!std.math.isFinite(t)) return num(std.math.nan(f64));
            const p = date.parts(t);
            return num(switch (field) {
                .year => @floatFromInt(p.year),
                .month => @floatFromInt(p.month),
                .day => @floatFromInt(p.day),
                .weekday => @floatFromInt(p.weekday),
                .hour => @floatFromInt(p.hour),
                .minute => @floatFromInt(p.minute),
                .second => @floatFromInt(p.second),
                .ms => @floatFromInt(p.ms),
            });
        }
    }.f;
}

/// `setFullYear` and the rest: each replaces up to `max` fields from `first`, in the order
/// year, month, day, hours, minutes, seconds, milliseconds. Local time is UTC here.
fn dateSetter(comptime first: u8, comptime max: u8, comptime slow: []const u8) builtins.Fn {
    return struct {
        fn f(vm: *Vm, this: Value, args: []const Value) Error!Value {
            var t = try thisDate(vm, this);
            var values: [max]f64 = undefined;
            const n: u8 = @intCast(@max(1, @min(args.len, max)));
            for (args[0..@min(args.len, max)]) |a| if (a.isObject()) return vm.slowPath(slow);
            for (values[0..n], 0..) |*v, i| v.* = try vm_mod.toNumber(vm, arg(args, @intCast(i)));
            if (std.math.isNan(t)) {
                if (first != 0) return num(t);
                t = 0;
            }
            const p = date.parts(t);
            var fields = [7]f64{
                @floatFromInt(p.year), @floatFromInt(p.month),  @floatFromInt(p.day),
                @floatFromInt(p.hour), @floatFromInt(p.minute), @floatFromInt(p.second),
                @floatFromInt(p.ms),
            };
            for (values[0..n], 0..) |v, i| fields[first + i] = v;
            const out = date.makeTime(fields[0], fields[1], fields[2], fields[3], fields[4], fields[5], fields[6]);
            assert(first + n <= 7);
            vm.objMut(this).value = num(out);
            return num(out);
        }
    }.f;
}

fn dateSetters() [14]Native {
    const names = .{ "FullYear", "Month", "Date", "Hours", "Minutes", "Seconds", "Milliseconds" };
    const firsts = [_]u8{ 0, 1, 2, 3, 4, 5, 6 };
    const maxes = [_]u8{ 3, 2, 1, 4, 3, 2, 1 };
    var out: [14]Native = undefined;
    inline for (names, 0..) |name, i| {
        const f = dateSetter(firsts[i], maxes[i], "set" ++ name);
        out[i * 2] = .{ .path = "Date.prototype.set" ++ name, .len = maxes[i], .f = f };
        out[i * 2 + 1] = .{ .path = "Date.prototype.setUTC" ++ name, .len = maxes[i], .f = f };
    }
    comptime assert(out.len == names.len * 2);
    return out;
}

fn dateGetters() [16]Native {
    const names = .{ "FullYear", "Month", "Date", "Day", "Hours", "Minutes", "Seconds", "Milliseconds" };
    const fields = [_]Field{ .year, .month, .day, .weekday, .hour, .minute, .second, .ms };
    var out: [16]Native = undefined;
    inline for (names, 0..) |name, i| {
        out[i * 2] = .{ .path = "Date.prototype.get" ++ name, .len = 0, .f = dateGetter(fields[i]) };
        out[i * 2 + 1] = .{ .path = "Date.prototype.getUTC" ++ name, .len = 0, .f = dateGetter(fields[i]) };
    }
    return out;
}

/// The slots of a sort's state array before its buffer: the operands of the pending
/// comparison, the merge's registers, and the items array.
const Sort = enum(u32) { a, b, width, lo, mid, hi, i, j, k, from, pending, items };
const sort_head: u32 = @typeInfo(Sort).@"enum".field_names.len;

/// `__intrinsics.reserve(list, source)`: room in `builtins.js`'s own array `list` for the
/// elements of `source` when it is a dense array, whose buffer holds that many values, so the
/// appends that follow grow `list` once. A sparse array, whose holes the copy skips, a proxy,
/// or any other value reserves nothing, and `list`'s length and contents stay as they were.
fn reserveRoom(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const list = arg(args, 0);
    const source = arg(args, 1);
    assert(list.isObject());
    assert(vm.obj(list).class == .array);
    const dense = source.isObject() and vm.obj(source).class == .array and
        vm.obj(source).bits & heap_mod.not_dense == 0;
    if (dense) {
        try vm.reserve(list, vm.obj(list).b + vm.obj(source).b);
    }
    return .undefined;
}

/// `__intrinsics.sortStart(items)`: the state of a stable bottom-up merge sort of the dense
/// array `items`, which `builtins.js`'s `mergeSort` drives with `sortStep`. The state holds
/// `sort_head` registers and a buffer of `items`'s length. Each pass merges between `items`
/// and that buffer. No native calls back into the interpreter.
fn sortStart(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const items = arg(args, 0);
    assert(items.isObject());
    assert(vm.obj(items).class == .array);
    const n = vm.obj(items).b;
    // `newArray` refuses a length past its bound, so `n` stays far below 2^32.
    const st = try vm.newArray(sort_head + n);
    const cells = vm.elementsMut(st);
    assert(vm.elements(items).len == n);
    cells[@backingInt(Sort.items)] = items;
    const regs = [_]Sort{ .width, .lo, .mid, .hi, .i, .j, .k, .from, .pending };
    const init = [_]u32{ 1, 0, @min(1, n), @min(2, n), 0, @min(1, n), 0, 0, 0 };
    for (regs, init) |r, v| cells[@backingInt(r)] = Value.number(@floatFromInt(v));
    return st;
}

/// Asks the processor to load the first two cache lines of object `v`, where a small object
/// keeps its header and its inline properties. A hint only: it changes no state.
fn prefetchItem(vm: *Vm, v: Value) void {
    if (!v.isObject()) return;
    const at = v.payload();
    assert(at % 16 == 0);
    if (@as(u64, at) + 128 > vm.heap.bytes.len) return;
    @prefetch(vm.heap.bytes.ptr + at, .{});
    @prefetch(vm.heap.bytes.ptr + at + 64, .{});
}

/// The pure numeric part of a comparator. Nothing here allocates or calls JavaScript.
/// An unsupported operation, even halfway through a comparison, leaves its pair and fuel
/// untouched for `mergeSort`. The bytecode and constants last only until this native returns.
const SortCompare = struct {
    const bc = @import("bytecode.zig");
    const depth = 8;
    bytes: []const u8,
    consts: []const Value,
    locals: []Value,
    cost: u32,
    difference: bool,

    fn init(vm: *Vm) ?SortCompare {
        // Only builtins.js's mergeSort(items, cmp) can call this intrinsic. Its other slots
        // hold st, r and x. The comparator and sortStep both take two arguments.
        const f = vm.frame();
        const caller = vm.heap.code(f.code);
        if (caller.source != 0 or caller.nparams != 2 or caller.nslots != 5) return null;
        assert(vm.sp == f.base + caller.nslots + 3);
        const locals = vm.stack[f.base..][0..caller.nslots];
        const cmp = locals[1];
        if (!cmp.isObject() or vm.obj(cmp).class != .closure) return null;
        const c = vm.heap.code(vm.obj(cmp).a);
        const plain = vm_mod.code_arrow | vm_mod.code_method | vm_mod.code_named;
        if (c.flags & ~plain != 0 or c.nparams != 2 or c.stack > depth) return null;
        if (vm.fp >= vm.frames.len) return null;
        if (vm.sp - 2 + c.nslots + c.stack + 16 >= vm.stack.len) return null;
        const len = vm.heap.header(c.code).len;
        if (len > 96) return null;
        // From one sortStep call to the next, the number path takes every poll in the
        // loop. The skipped `+x` arm and the return contain no calls or jumps.
        const body = vm.heap.raw(u8, caller.code)[0..vm.heap.header(caller.code).len];
        var pc = f.pc;
        var cost: u32 = 0;
        while (pc < body.len) {
            const op: bc.Op = @fromBackingInt(body[pc]);
            cost += @intFromBool(bc.polls(op));
            pc += bc.size(op);
        }
        assert(cost >= 2);
        const bytes = vm.heap.raw(u8, c.code)[0..len];
        return .{
            .bytes = bytes,
            .difference = len >= 8 and bytes[0] == @backingInt(bc.Op.reg_pair) and
                bc.readU16(bytes, 1) == 0 and bc.readU16(bytes, 4) == 1 and
                bytes[6] == @backingInt(bc.Op.sub) and bytes[7] == @backingInt(bc.Op.ret),
            .consts = vm.heap.raw(Value, c.consts),
            .locals = locals,
            .cost = cost,
        };
    }

    /// Only an own data property of a plain object can skip the interpreter's lookup.
    fn field(vm: *Vm, v: Value, k: Value) ?Value {
        if (!v.isObject()) return null;
        const o = vm.obj(v);
        if (o.class != .plain or o.bits & heap_mod.is_arguments != 0) return null;
        assert(k.isString());
        const all = vm_mod.props(vm, v.payload());
        const guess = vm.own_cache[vm_mod.ownSlot(k.payload(), o.count)];
        const i = if (guess < all.len and all[guess].key == k.payload())
            guess
        else
            vm_mod.findOwn(vm, v.payload(), k.payload()) orelse return null;
        assert(i < all.len);
        if (all[i].flags & (vm_mod.prop_accessor | vm_mod.prop_private) != 0) return null;
        return all[i].value;
    }

    fn before(c: *const SortCompare, vm: *Vm, a: Value, b: Value) ?bool {
        var stack: [depth]f64 = undefined;
        var sp: u32 = 0;
        var pc: u32 = 0;
        var cost = c.cost;
        assert(cost > 0);
        assert(c.locals.len == 5);
        // Only forward branches over tie breakers. Each step consumes at least one byte.
        while (pc < c.bytes.len) {
            const op: bc.Op = @fromBackingInt(c.bytes[pc]);
            const at = pc + 1;
            pc += bc.size(op);
            switch (op) {
                .reg_math => {
                    const x = c.bytes[at];
                    const y = c.bytes[at + 1];
                    if (x > 1 or y > 1 or !a.isNumber() or !b.isNumber()) return null;
                    const left = if (x == 0) a.asNumber() else b.asNumber();
                    const right = if (y == 0) a.asNumber() else b.asNumber();
                    const math: bc.Op = @fromBackingInt(c.bytes[at + 2]);
                    stack[sp] = switch (math) {
                        .add => left + right,
                        .sub => left - right,
                        .mul => left * right,
                        .div => left / right,
                        .mod => ops.numeric(.mod, left, right),
                        else => return null,
                    };
                    sp += 1;
                },
                .get_loc, .reg_pair => {
                    const slot = bc.readU16(c.bytes, at);
                    if (slot > 1) return null;
                    var v = if (slot == 0) a else b;
                    if (pc < c.bytes.len and c.bytes[pc] == @backingInt(bc.Op.get_field)) {
                        const k = c.consts[bc.readU16(c.bytes, pc + 1)];
                        v = field(vm, v, k) orelse return null;
                        pc += bc.size(.get_field);
                    }
                    if (!v.isNumber()) return null;
                    stack[sp] = v.asNumber();
                    sp += 1;
                },
                .push_i8 => {
                    stack[sp] = @floatFromInt(@as(i8, @bitCast(c.bytes[at])));
                    sp += 1;
                },
                .push_const => {
                    const v = c.consts[bc.readU16(c.bytes, at)];
                    if (!v.isNumber()) return null;
                    stack[sp] = v.asNumber();
                    sp += 1;
                },
                .add, .sub, .mul, .div, .mod => {
                    const x = stack[sp - 2];
                    const y = stack[sp - 1];
                    stack[sp - 2] = switch (op) {
                        .add => x + y,
                        .sub => x - y,
                        .mul => x * y,
                        .div => x / y,
                        else => ops.numeric(.mod, x, y),
                    };
                    sp -= 1;
                },
                .jump_true_keep => {
                    const delta = bc.readI32(c.bytes, at);
                    if (delta < 0) return null;
                    const x = stack[sp - 1];
                    if (x != 0 and !std.math.isNan(x)) pc += @intCast(delta);
                    cost += 1;
                },
                .pop => sp -= 1,
                .ret => {
                    if (vm.fuel < cost) return null;
                    const r = Value.number(stack[sp - 1]);
                    vm.fuel -= cost;
                    c.locals[3] = r;
                    c.locals[4] = r;
                    return r.asNumber() < 0;
                },
                else => return null,
            }
        }
        return null;
    }
};

fn sortReg(cells: []const Value, r: Sort) u32 {
    assert(cells.len >= sort_head);
    assert(cells[@backingInt(r)].isNumber());
    return @intFromFloat(cells[@backingInt(r)].asNumber());
}

/// Save the pending pair and the registers before any comparator that might collect.
fn sortPending(vm: *Vm, cells: []Value, src: []const Value, now: [9]u32) Value {
    _, _, const mid, const hi, const i, const j, _, _, _ = now;
    assert(i < mid);
    assert(j < hi);
    cells[@backingInt(Sort.a)] = src[j];
    cells[@backingInt(Sort.b)] = src[i];
    // The next comparison reads the item after `i` or the one after `j`. Fetching both while
    // the comparator runs hides the miss on items a sort reads in no memory order.
    if (i + 1 < mid) prefetchItem(vm, src[i + 1]);
    if (j + 1 < hi) prefetchItem(vm, src[j + 1]);
    const regs = [_]Sort{ .width, .lo, .mid, .hi, .i, .j, .k, .from, .pending };
    for (regs, now) |r, v| cells[@backingInt(r)] = Value.number(@floatFromInt(v));
    return .true;
}

/// `__intrinsics.sortStep(state, r)`: applies `r`, the pending comparison's result as a
/// number, then merges until the next comparison that needs JavaScript. It returns true with
/// the operands in slots 0 and 1, or false once sorted, with the array cut to the sorted items.
/// A negative `r` takes the right operand first (ECMA-262 23.1.3.30.2), and NaN orders as 0.
fn sortStep(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const st = arg(args, 0);
    assert(st.isObject());
    assert(vm.obj(st).class == .array);
    const cells = vm.elementsMut(st);
    assert(cells.len >= sort_head);
    const n: u32 = @intCast(cells.len - sort_head);
    // A collection between steps may move the items, so their cells are read on each step.
    const items = vm.elementsMut(cells[@backingInt(Sort.items)]);
    assert(items.len == n);
    var width = sortReg(cells, .width);
    var lo = sortReg(cells, .lo);
    var mid = sortReg(cells, .mid);
    var hi = sortReg(cells, .hi);
    var i = sortReg(cells, .i);
    var j = sortReg(cells, .j);
    var k = sortReg(cells, .k);
    var from = sortReg(cells, .from);
    const buffer = cells[sort_head..][0..n];
    var src = if (from == 0) items else buffer;
    var dst = if (from == 0) buffer else items;
    var pending = sortReg(cells, .pending) == 1;
    // Below sort_head the last comparison's registers survive past the new length, in
    // snapshot bytes. Leave short sorts and the rest of a declined sort to mergeSort.
    const cmp = if (!pending and n >= sort_head) SortCompare.init(vm) else null;
    while (width < n) {
        while (i < mid and j < hi) : (k += 1) {
            const before = if (cmp) |*c| blk: {
                if (c.difference and src[j].isNumber() and src[i].isNumber()) {
                    if (vm.fuel < c.cost) break;
                    vm.fuel -= c.cost;
                    const r = Value.number(src[j].asNumber() - src[i].asNumber());
                    c.locals[3] = r;
                    c.locals[4] = r;
                    break :blk r.asNumber() < 0;
                }
                if (i + 3 < mid) prefetchItem(vm, src[i + 3]);
                if (j + 3 < hi) prefetchItem(vm, src[j + 3]);
                break :blk c.before(vm, src[j], src[i]) orelse break;
            } else if (pending) blk: {
                pending = false;
                const r = arg(args, 1);
                break :blk r.isNumber() and r.asNumber() < 0;
            } else break;
            dst[k] = src[if (before) j else i];
            j += @intFromBool(before);
            i += @intFromBool(!before);
        }
        if (i < mid and j < hi) {
            return sortPending(vm, cells, src, .{ width, lo, mid, hi, i, j, k, from, 1 });
        }
        // At most one run has a tail, and the other buffer holds its destination.
        const tail = if (i < mid) src[i..mid] else src[j..hi];
        assert(tail.len == hi - k);
        @memcpy(dst[k..hi], tail);
        lo = hi;
        if (lo >= n) {
            // The pass is done: the buffer becomes the source of the next, twice as wide.
            from = 1 - from;
            std.mem.swap([]Value, &src, &dst);
            width *|= 2;
            lo = 0;
        }
        mid = @min(lo + width, n);
        hi = @min(lo + width *| 2, n);
        i = lo;
        j = mid;
        k = lo;
    }
    // The sorted items move to the front, which lies before the buffer or in another array.
    std.mem.copyForwards(Value, cells[0..n], src);
    vm.objMut(st).b = n;
    return .false;
}
