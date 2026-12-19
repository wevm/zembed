//! Suspended frames shared by generators and async jobs. An activation owns its registers
//! and handlers on the heap until a caller with enough stack space restores them.

const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Frame = vm_mod.Frame;
const Error = vm_mod.Error;
const Value = @import("heap.zig").Value;

/// Save registers below the resume destination. Delegation keeps both iterator registers.
pub fn suspendFrame(vm: *Vm, f: *const Frame, pc: u32, end: u32) Error!Value {
    assert(end <= vm.sp);
    assert(end >= f.base);
    const n = end - f.base;
    assert(f.handlers <= vm.nh);
    assert(vm.nh <= vm.handlers.len);
    const nh = vm.nh - f.handlers;
    const values = try vm.heap.rawCell(.values, (5 + n) * 8);
    const meta = try vm.heap.rawCell(.bytes, (4 + nh * 3) * 4);
    const act = try vm.newObject(0, .activation);
    const vs = vm.heap.rawMut(Value, values);
    vs[0] = Value.object(f.closure);
    vs[1] = Value.object(f.code);
    vs[2] = f.this;
    vs[3] = f.rest;
    vs[4] = if (f.promise == 0) .undefined else Value.object(f.promise);
    @memcpy(vs[5..][0..n], vm.stack[f.base..][0..n]);
    const m = vm.heap.rawMut(u32, meta);
    m[0] = pc;
    m[1] = n;
    m[2] = nh;
    m[3] = 0;
    var i: u32 = 0;
    while (i < nh) : (i += 1) {
        const h = vm.handlers[f.handlers + i];
        m[4 + i * 3] = @backingInt(h.kind);
        m[5 + i * 3] = h.pc;
        m[6 + i * 3] = h.sp - f.base;
    }
    const o = vm.objMut(act);
    o.a = values;
    o.b = meta;
    return act;
}

/// A different caller can resume the activation. Reserve its largest register window,
/// including the same scratch space as run.enter, even when few locals survived the pause.
pub fn fits(vm: *Vm, base: u32, values: []const Value, saved: u32) bool {
    const code = vm.heap.code(values[1].payload());
    assert(base <= vm.stack.len);
    assert(saved >= code.nslots);
    return @max(saved + 64, code.nslots + code.stack + 16) < vm.stack.len - base;
}

/// Pushes a frame from `activation` at the top of the stack, ready to step, with `flags` and
/// `derived` (a generator frame's generator object).
pub fn resumeFrame(vm: *Vm, activation: Value, flags: u8, derived: u32) Error!void {
    assert(activation.isObject());
    const o = vm.obj(activation);
    assert(o.class == .activation);
    const vs = vm.heap.raw(Value, o.a);
    const m = vm.heap.raw(u32, o.b);
    const n = m[1];
    const nh = m[2];
    if (vm.fp >= vm.frames.len or !fits(vm, vm.sp, vs, n) or vm.nh + nh > vm.handlers.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    const base = vm.sp;
    @memcpy(vm.stack[base..][0..n], vs[5..][0..n]);
    vm.sp = base + n;
    vm.frames[vm.fp] = .{
        .closure = vs[0].payload(),
        .code = vs[1].payload(),
        .pc = m[0],
        .base = base,
        .ret_sp = base,
        .this = vs[2],
        .rest = vs[3],
        .promise = if (vs[4] == .undefined) 0 else vs[4].payload(),
        .derived = derived,
        .handlers = vm.nh,
        .via = vm.via,
        .flags = flags,
    };
    vm.fp += 1;
    var i: u32 = 0;
    while (i < nh) : (i += 1) {
        vm.handlers[vm.nh] = .{
            .kind = @fromBackingInt(@as(u8, @intCast(m[4 + i * 3]))),
            .pc = m[5 + i * 3],
            .sp = base + m[6 + i * 3],
        };
        vm.nh += 1;
    }
}
