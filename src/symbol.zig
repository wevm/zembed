//! Symbols: `Symbol()`, `Symbol.for`, the well-known symbols, and symbol-keyed properties. A
//! symbol is a string cell flagged `symbol_flag` that holds its description, so a property
//! table keys it like a string, and `Heap.strEql` makes it equal only itself.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const iter = @import("iter.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "Symbol", .len = 0, .f = symbolCtor },
    .{ .path = "Symbol.for", .len = 1, .f = symbolFor },
    .{ .path = "Symbol.keyFor", .len = 1, .f = keyFor },
    .{ .path = "Symbol.prototype.toString", .len = 0, .f = toString },
    .{ .path = "Symbol.prototype.valueOf", .len = 0, .f = valueOf },
    .{ .path = "Object.getOwnPropertySymbols", .len = 1, .f = ownSymbols },
    .{ .path = "Symbol.prototype.get description", .len = 0, .f = description },
    .{ .path = "Symbol.prototype.@@toPrimitive", .len = 1, .f = valueOf },
    .{ .path = "String.prototype.@@iterator", .len = 0, .f = stringIterator },
    .{ .path = "Iterator.prototype.@@iterator", .len = 0, .f = selfIterator },
};

/// The well-known symbols in enumeration order, each with the realm field that keeps it, or
/// none when only `Symbol` holds it.
const well_known = .{
    .{ "sym_to_primitive", "toPrimitive" },
    .{ "sym_iterator", "iterator" },
    .{ "", "match" },
    .{ "", "matchAll" },
    .{ "", "replace" },
    .{ "", "search" },
    .{ "", "split" },
    .{ "sym_to_string_tag", "toStringTag" },
    .{ "sym_is_concat_spreadable", "isConcatSpreadable" },
    .{ "sym_has_instance", "hasInstance" },
    .{ "sym_species", "species" },
    .{ "", "unscopables" },
    .{ "sym_async_iterator", "asyncIterator" },
    .{ "", "dispose" },
    .{ "", "asyncDispose" },
    // Decorators use this symbol as their metadata key.
    .{ "", "metadata" },
};

/// Makes the well-known symbols, the registry, and `Symbol.prototype[Symbol.toPrimitive]`.
pub fn setup(vm: *Vm) Error!void {
    const ctor = try builtins.globalObject(vm, "Symbol");
    const hidden = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    inline for (well_known) |w| {
        const s = if (vm.realm.symbols == 0) try make(vm, try vm.key("Symbol." ++ w[1])) else (try vm_mod.getProp(vm, Value.object(vm.realm.symbols), try vm.key(w[1]))).payload();
        if (w[0].len > 0) @field(vm.realm, w[0]) = s;
        try vm_mod.setOwn(vm, ctor, try vm.key(w[1]), Value.symbol(s), hidden);
    }
    vm.realm.symbols = ctor.payload();
    if (vm.realm.sym_registry == 0) vm.realm.sym_registry = (try vm.newObject(0, .plain)).payload();
    const to_primitive = try builtins.newNative(
        vm,
        builtins.nativeId("Symbol.prototype.@@toPrimitive"),
    );
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly;
    try vm_mod.setOwn(
        vm,
        Value.object(vm.realm.symbol),
        vm.realm.sym_to_primitive,
        to_primitive,
        fixed,
    );
    assert(vm.realm.sym_iterator != 0);
}

/// A new symbol whose description is a copy of string `desc`, or none.
pub fn make(vm: *Vm, desc: ?u32) Error!u32 {
    const len: u32 = if (desc) |d| vm.heap.strLen(d) else 0;
    const is_wide = if (desc) |d| vm.heap.strWide(d) else false;
    const s = try vm.heap.newString(len, is_wide);
    if (desc) |d| {
        if (is_wide) @memcpy(vm.heap.wideUnitsMut(s), vm.heap.wideUnits(d)) else {
            @memcpy(vm.heap.narrowMut(s), vm.heap.narrow(d));
        }
    }
    const h = vm.heap.headerMut(s);
    h.flags |= heap_mod.symbol_flag;
    if (desc == null) h.flags |= heap_mod.no_description;
    assert(vm.heap.isSym(s));
    return s;
}

/// `Symbol(description)` as text: `Symbol(description)`.
pub fn text(vm: *Vm, sym: Value) Error!u32 {
    assert(sym.isSymbol());
    const s = sym.payload();
    const open = try vm.key("Symbol(");
    const copy = try vm.heap.substring(s, 0, vm.heap.strLen(s));
    vm.heap.headerMut(copy).flags &= ~(heap_mod.symbol_flag | heap_mod.no_description);
    return vm.heap.concat(try vm.heap.concat(open, copy), try vm.key(")"));
}

fn symbolCtor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    if (vm.constructing) return vm.throwType("not a constructor", .{});
    const d = arg(args, 0);
    const desc: ?u32 = if (d == .undefined) null else try vm_mod.toStr(vm, d);
    return Value.symbol(try make(vm, desc));
}

fn symbolFor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const k = try vm_mod.toStr(vm, arg(args, 0));
    const registry = Value.object(vm.realm.sym_registry);
    if (vm_mod.findOwn(vm, registry.payload(), k)) |i| {
        return vm_mod.props(vm, registry.payload())[i].value;
    }
    const s = Value.symbol(try make(vm, k));
    try vm_mod.setOwn(vm, registry, k, s, 0);
    return s;
}

fn keyFor(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const s = arg(args, 0);
    if (!s.isSymbol()) return vm.throwType("not a symbol", .{});
    for (vm_mod.props(vm, vm.realm.sym_registry)) |p| {
        if (p.value == s) return Value.string(p.key);
    }
    return .undefined;
}

fn thisSymbol(vm: *Vm, this: Value) Error!Value {
    if (this.isSymbol()) return this;
    if (this.isObject() and vm.obj(this).class == .box and vm.obj(this).value.isSymbol()) {
        return vm.obj(this).value;
    }
    return vm.throwType("not a symbol", .{});
}

fn toString(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return Value.string(try text(vm, try thisSymbol(vm, this)));
}

fn valueOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    return thisSymbol(vm, this);
}

fn description(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    const s = (try thisSymbol(vm, this)).payload();
    if (vm.heap.header(s).flags & heap_mod.no_description != 0) return .undefined;
    const copy = try vm.heap.substring(s, 0, vm.heap.strLen(s));
    vm.heap.headerMut(copy).flags &= ~heap_mod.symbol_flag;
    return Value.string(copy);
}

fn ownSymbols(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const v = arg(args, 0);
    if (v.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const list = try vm.newArray(0);
    if (!v.isObject()) return list;
    var i: u32 = 0;
    while (i < vm_mod.props(vm, v.payload()).len) : (i += 1) {
        const p = vm_mod.props(vm, v.payload())[i];
        if (p.flags & vm_mod.prop_private != 0 or !vm.heap.isSym(p.key)) continue;
        try vm.arrayPush(list, Value.symbol(p.key));
    }
    return list;
}

fn stringIterator(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isNullish()) return vm.throwType("Cannot convert undefined or null to object", .{});
    const s = Value.string(try vm_mod.toStr(vm, this));
    assert(s.isString());
    const proto = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("stringIteratorProto"));
    const it = try iter.newIter(vm, s, 1);
    vm.objMut(it).proto = proto.payload();
    return it;
}

fn selfIterator(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = vm;
    _ = args;
    return this;
}
