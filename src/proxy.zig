//! Proxy objects: creation, revocation, and the intrinsics `builtins.js` runs their internal
//! methods with (ECMA-262 10.5).
//! A proxy keeps its target in `a`, its handler in `b`, and in `c` whether it is callable. It
//! has no prototype and no properties of its own: every property operation on it goes to
//! JavaScript (`proxyGet`, `proxySet`, and the rest in `builtins.js`). A revoked proxy has a
//! target and handler of 0 and keeps `c`.

const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");

const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const arg = builtins.arg;

pub const table = [_]builtins.Native{
    .{ .path = "Proxy.revocable", .len = 2, .f = revocable },
    .{ .path = "%ProxyRevoke%", .len = 0, .f = revoke },
    .{ .path = "__intrinsics.proxyParts", .len = 1, .f = proxyParts },
    .{ .path = "__intrinsics.isProxy", .len = 1, .f = isProxyFn },
    .{ .path = "__intrinsics.isConstructor", .len = 1, .f = isConstructorFn },
    .{ .path = "__intrinsics.chainHasProxy", .len = 1, .f = chainHasProxy },
    .{ .path = "__intrinsics.boundData", .len = 1, .f = boundData },
    .{ .path = "Function.prototype.@@hasInstance", .len = 1, .f = hasInstance },
};

/// A new proxy of `target` and `handler`. It joins the objects a setter search visits
/// (`has_accessor`), so an assignment through a prototype chain finds it.
pub fn make(vm: *Vm, target: Value, handler: Value) Error!Value {
    if (!target.isObject() or !handler.isObject()) return vm.throwType("not an object", .{});
    const p = try vm.newObject(0, .proxy);
    const o = vm.objMut(p);
    o.a = target.payload();
    o.b = handler.payload();
    o.c = @intFromBool(vm_mod.isCallable(vm, target));
    o.bits |= heap_mod.has_accessor;
    assert(o.proto == 0);
    return p;
}

/// Installs `Function.prototype[Symbol.hasInstance]`, which no path names.
pub fn setup(vm: *Vm) Error!void {
    const f = try builtins.newNative(vm, builtins.nativeId("Function.prototype.@@hasInstance"));
    const fixed = vm_mod.prop_hidden | vm_mod.prop_readonly | vm_mod.prop_nonconfig;
    try vm_mod.setOwn(vm, Value.object(vm.realm.function), vm.realm.sym_has_instance, f, fixed);
    assert(vm.realm.sym_has_instance != 0);
}

/// `Proxy.revocable(target, handler)`: `{ proxy, revoke }`, where `revoke` keeps the proxy in
/// its `value` until it runs.
fn revocable(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const p = try make(vm, arg(args, 0), arg(args, 1));
    const r = try builtins.newNative(vm, builtins.nativeId("%ProxyRevoke%"));
    vm.objMut(r).value = p;
    const out = try vm.newObject(vm.realm.object, .plain);
    try vm_mod.setOwn(vm, out, try vm.key("proxy"), p, 0);
    try vm_mod.setOwn(vm, out, try vm.key("revoke"), r, 0);
    assert(vm.obj(out).count == 2);
    return out;
}

fn revoke(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    _ = args;
    const self = vm.objMut(vm.current_native);
    if (self.value == .undefined) return .undefined;
    const p = vm.objMut(self.value);
    assert(p.class == .proxy);
    p.a = 0;
    p.b = 0;
    self.value = .undefined;
    return .undefined;
}

/// `[target, handler]` of proxy `p`, or a TypeError once it is revoked.
fn proxyParts(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const p = arg(args, 0);
    assert(vm_mod.isProxy(vm, p));
    const o = vm.obj(p);
    if (o.a == 0) return vm.throwType("revoked proxy", .{});
    const pair = try vm.newArray(2);
    const fresh = vm.obj(p);
    vm.elementsMut(pair)[0] = Value.object(fresh.a);
    vm.elementsMut(pair)[1] = Value.object(fresh.b);
    return pair;
}

fn isProxyFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(vm_mod.isProxy(vm, arg(args, 0)));
}

fn chainHasProxy(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(vm_mod.chainProxy(vm, arg(args, 0)) != null);
}

/// Only the realm's own methods may read the bound target, receiver and arguments.
fn boundData(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const f = arg(args, 0);
    if (!f.isObject() or vm.obj(f).class != .native) return .undefined;
    if (builtins.special(vm.obj(f).a) != .bound) return .undefined;
    return vm.obj(f).value;
}

/// Classify native paths at compile time, outside the allocation path of every `new`.
const constructors = blk: {
    @setEvalBranchQuota(100_000);
    var bits: [(builtins.table.len + 31) / 32]u32 = @splat(0);
    for (builtins.table, 0..) |entry, id| {
        const full = entry.path;
        if (std.mem.eql(u8, full, "%IsHTMLDDA")) continue;
        // Named intrinsic constructors such as `%GeneratorFunction` omit the closing `%`.
        const named = full.len > 1 and full[0] == '%' and full[full.len - 1] != '%';
        const path = if (named) full[1..] else full;
        if (path.len > 0 and std.ascii.isUpper(path[0]) and
            std.mem.indexOfScalar(u8, path, '.') == null)
        {
            bits[id / 32] |= @as(u32, 1) << (id % 32);
        }
    }
    break :blk bits;
};

/// Whether `v` has a [[Construct]]: a closure of constructor code, a constructor native, a
/// bound function of one, or a proxy of one.
pub fn isConstructor(vm: *Vm, v: Value) bool {
    var f = v;
    var depth: u32 = 0;
    while (depth < 10_000) : (depth += 1) {
        if (!f.isObject()) return false;
        const o = vm.obj(f);
        switch (o.class) {
            .closure => return vm_mod.isConstructorCode(vm.heap.code(o.a).flags) or
                vm.heap.code(o.a).flags & vm_mod.code_class != 0,
            .proxy => {
                if (o.a == 0) return o.c != 0;
                f = Value.object(o.a);
            },
            .native => {
                if (builtins.special(o.a) == .bound) {
                    f = vm.elements(o.value)[0];
                    continue;
                }
                return constructors[o.a / 32] & (@as(u32, 1) << @truncate(o.a)) != 0;
            },
            else => return false,
        }
    }
    return false;
}

fn isConstructorFn(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    return Value.boolean(isConstructor(vm, arg(args, 0)));
}

/// `Function.prototype[Symbol.hasInstance](v)`: OrdinaryHasInstance, natively for a plain
/// function and a value whose chain holds no proxy, else in `builtins.js`.
fn hasInstance(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    if (!vm_mod.isCallable(vm, this)) return .false;
    const o = vm.obj(this);
    const bound = o.class == .native and builtins.special(o.a) == .bound;
    if (o.class == .proxy or bound or vm_mod.chainProxy(vm, v) != null)
        return vm.slowPath("hasInstance");
    if (!v.isObject()) return .false;
    const proto = switch (try vm_mod.lookup(vm, this, try vm.key("prototype"))) {
        .value => |p| p,
        .accessor, .proxy => return vm.slowPath("hasInstance"),
    };
    if (!proto.isObject())
        return vm.throwType("operand 'prototype' property is not an object", .{});
    return Value.boolean(vm_mod.protoChainHas(vm, v, proto.payload()));
}
