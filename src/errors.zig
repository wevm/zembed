//! Error stacks: `Error.prototype.stack`, `Error.captureStackTrace`, `Error.stackTraceLimit`,
//! and `Error.prepareStackTrace`. An error keeps its stack text in its `value`, which the
//! getter on `Error.prototype` reads, so an error has no own `stack` until code sets one.
//!
//! No trace calls `Error.prepareStackTrace`, because a trace
//! starts inside the interpreter or a native, where no JavaScript may run. The accessor keeps
//! the value it was set to. A `stackTraceLimit` object reads as NaN instead of through its
//! `valueOf`, and a symbol or bigint reads as NaN instead of throwing.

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
    .{ .path = "Error.captureStackTrace", .len = 2, .f = captureStackTrace },
    .{ .path = "Error.get stackTraceLimit", .len = 0, .f = getLimit },
    .{ .path = "Error.set stackTraceLimit", .len = 1, .f = setLimit },
    .{ .path = "Error.get prepareStackTrace", .len = 0, .f = getPrepare },
    .{ .path = "Error.set prepareStackTrace", .len = 1, .f = setPrepare },
    .{ .path = "Error.prototype.get stack", .len = 0, .f = getStack },
    .{ .path = "Error.prototype.set stack", .len = 1, .f = setStack },
};

/// Makes the object that holds `Error.stackTraceLimit`, 10 at first.
pub fn setup(vm: *Vm) Error!void {
    const state = try vm.newObject(0, .plain);
    vm.objMut(state).value = Value.number(10);
    vm.realm.error_state = state.payload();
    try vm_mod.setOwn(vm, state, try vm.key("prepare"), .undefined, vm_mod.prop_hidden);
    assert(vm.realm.error_state != 0);
}

fn getStack(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (!this.isObject()) return vm.throwType("not an object", .{});
    const o = vm.obj(this);
    if (o.class != .err) return .undefined;
    if (o.value != .undefined) assert(o.value.isString());
    return o.value;
}

fn setStack(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const v = arg(args, 0);
    if (!this.isObject()) return vm.throwType("not an object", .{});
    if (!v.isString()) return vm.throwType("Error.prototype.stack setter expects a string", .{});
    if (this.payload() == vm.realm.err) {
        return vm.throwType("Error.prototype.stack setter called on the home object", .{});
    }
    const k = try vm.key("stack");
    if (vm.obj(this).class == .proxy or vm.obj(this).bits & heap_mod.has_accessor != 0) {
        return vm.slowPath("setStack");
    }
    if (vm_mod.findOwn(vm, this.payload(), k) == null) {
        if (vm.obj(this).lock & heap_mod.lock_closed != 0) {
            return vm.throwType("object is not extensible", .{});
        }
        try vm_mod.setOwn(vm, this, k, v, 0);
    } else try vm_mod.setProp(vm, this, k, v);
    assert(vm_mod.findOwn(vm, this.payload(), k) != null);
    return .undefined;
}

/// `Error.captureStackTrace(target, filter)`: an own `stack` on `target` that lists the frames
/// below the innermost call of `filter`, or every frame when no call of it runs.
fn captureStackTrace(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = this;
    const target = arg(args, 0);
    if (!target.isObject()) return vm.throwType("not an object", .{});
    const filter = arg(args, 1);
    const after: u32 = if (filter.isObject() and vm.obj(filter).class == .closure)
        filter.payload()
    else
        0;
    const stack = try vm.stackTrace(.{ .after = after });
    const flags = vm_mod.prop_hidden;
    try vm_mod.setOwn(vm, target, try vm.key("stack"), Value.string(stack), flags);
    assert(vm_mod.findOwn(vm, target.payload(), try vm.key("stack")) != null);
    return .undefined;
}

fn getLimit(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isNullish()) return vm.throwType("not an object", .{});
    assert(vm.realm.error_state != 0);
    return vm.heap.obj(vm.realm.error_state).value;
}

fn setLimit(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (this.isNullish()) return vm.throwType("not an object", .{});
    assert(vm.realm.error_state != 0);
    vm.heap.objMut(vm.realm.error_state).value = arg(args, 0);
    return .undefined;
}

fn getPrepare(vm: *Vm, this: Value, args: []const Value) Error!Value {
    _ = args;
    if (this.isNullish()) return vm.throwType("not an object", .{});
    assert(vm.realm.error_state != 0);
    return vm_mod.getProp(vm, Value.object(vm.realm.error_state), try vm.key("prepare"));
}

fn setPrepare(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (this.isNullish()) return vm.throwType("not an object", .{});
    assert(vm.realm.error_state != 0);
    const state = Value.object(vm.realm.error_state);
    try vm_mod.setOwn(vm, state, try vm.key("prepare"), arg(args, 0), vm_mod.prop_hidden);
    return .undefined;
}
