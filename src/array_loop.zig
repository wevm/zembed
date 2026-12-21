//! Guarded execution of dense Array loops from builtins.js (ECMA-262 23.1.3).
//! As in SortCompare in natives.zig, only pure callbacks can skip their frames. A miss
//! leaves the current iteration and every unfinished poll to ordinary dispatch.
const std = @import("std");
const bc = @import("bytecode.zig");
const builtins = @import("builtins.zig");
const heap = @import("heap.zig");
const ops = @import("ops.zig");
const state = @import("vm.zig");
const Vm = state.Vm;
const Value = heap.Value;
const Op = bc.Op;

// Match the realm's own code, never a method by its mutable JavaScript name.
fn start(comptime signature: []const u8) comptime_int {
    @setEvalBranchQuota(500000);
    return std.mem.indexOf(u8, @embedFile("builtins.js"), signature).?;
}

fn ordinary(vm: *Vm, callback: Value) ?*const heap.Code {
    if (!callback.isObject()) return null;
    const o = vm.obj(callback);
    if (o.class != .closure) return null;
    return plainCode(vm.heap.code(o.a));
}

fn plainCode(c: *const heap.Code) ?*const heap.Code {
    if (c.flags & ~(state.code_arrow | state.code_named | state.code_method) != 0) return null;
    if (c.nslots > 8 or c.stack > 8) return null;
    return c;
}

fn callsDirectly(vm: *Vm, callback: Value, key: u32) bool {
    const o = vm.obj(callback);
    if (o.proto != vm.realm.function or o.count != 0) return false;
    return hasCall(vm, key);
}

fn hasCall(vm: *Vm, key: u32) bool {
    const i = state.findOwn(vm, vm.realm.function, key) orelse return false;
    const p = state.props(vm, vm.realm.function)[i];
    if (p.flags & state.prop_accessor != 0 or !p.value.isObject()) return false;
    const method = vm.obj(p.value);
    return method.class == .native and method.a == @backingInt(builtins.Special.call);
}

fn data(vm: *Vm, obj: Value, key: Value) ?Value {
    if (!key.isString()) return null;
    if (obj.isString() and vm.heap.strIs(key.payload(), "length")) {
        return Value.number(@floatFromInt(vm.heap.strLen(obj.payload())));
    }
    if (!obj.isObject() or vm.obj(obj).class != .plain or vm.obj(obj).bits != 0) return null;
    const props = state.props(vm, obj.payload());
    const guess = vm.own_cache[state.ownSlot(key.payload(), @intCast(props.len))];
    const i = if (guess < props.len and props[guess].key == key.payload()) guess else state.findOwn(vm, obj.payload(), key.payload()) orelse return null;
    const p = props[i];
    if (p.flags != 0) return null;
    return p.value;
}

/// A bounded expression of data loads, comparisons and tail calls. All temporaries
/// stay private until the predicate returns, including its outstanding fuel charge.
fn predicate(vm: *Vm, code: *const heap.Code, captures: []const Value, input: Value, cost: *u64) ?bool {
    var c = code;
    var caps = captures;
    var arg = input;
    for (0..3) |_| {
        if (c.nparams == 0) return null;
        const bytes = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
        if (bytes.len > 64) return null;
        var stack: [8]Value = undefined;
        var sp: u32 = 0;
        var pc: u32 = 0;
        while (pc < bytes.len) {
            const op: Op = @fromBackingInt(bytes[pc]);
            const at = pc + 1;
            pc += bc.size(op);
            switch (op) {
                .get_loc, .get_cap, .push_i8, .push_const => {
                    stack[sp] = switch (op) {
                        .get_loc => if (bc.readU16(bytes, at) == 0) arg else return null,
                        .get_cap => blk: {
                            const box = caps[bc.readU16(bytes, at)];
                            if (!box.isObject()) return null;
                            break :blk vm.obj(box).value;
                        },
                        .push_const => vm.heap.raw(Value, c.consts)[bc.readU16(bytes, at)],
                        else => Value.number(@floatFromInt(@as(i8, @bitCast(bytes[at])))),
                    };
                    if (stack[sp] == .hole) return null;
                    if (op == .get_cap and pc + 4 <= bytes.len and bytes[pc] == @backingInt(Op.get_loc) and
                        bc.readU16(bytes, pc + 1) == 0)
                    {
                        const load: Op = @fromBackingInt(bytes[pc + 3]);
                        if (load == .get_elem or load == .get_method_elem) {
                            const v = data(vm, stack[sp], arg) orelse return null;
                            if (load == .get_method_elem) sp += 1;
                            stack[sp] = v;
                            pc += 4;
                        }
                    }
                    sp += 1;
                },
                .get_field => stack[sp - 1] = data(vm, stack[sp - 1], vm.heap.raw(Value, c.consts)[bc.readU16(bytes, at)]) orelse return null,
                .get_method_elem, .get_elem => {
                    const v = data(vm, stack[sp - 2], stack[sp - 1]) orelse return null;
                    if (op == .get_elem) sp -= 1;
                    stack[sp - 1] = v;
                },
                .ge, .lt, .gt, .le => {
                    const x = stack[sp - 2];
                    const y = stack[sp - 1];
                    if (!x.isNumber() or !y.isNumber()) return null;
                    const pass = compare(op, x.asNumber(), y.asNumber());
                    if (pc < bytes.len and bytes[pc] == @backingInt(Op.ret)) return pass;
                    sp -= 1;
                    stack[sp - 1] = Value.boolean(pass);
                },
                .jump_false_keep, .jump_true_keep => {
                    const by = bc.readI32(bytes, at);
                    if (by < 0) return null;
                    cost.* += 1;
                    if (state.toBool(vm, stack[sp - 1]) == (op == .jump_true_keep)) pc += @intCast(by);
                },
                .pop => sp -= 1,
                .call, .call_method => {
                    if (bytes[at] != 1 or pc >= bytes.len or bytes[pc] != @backingInt(Op.ret)) return null;
                    const fn_value = stack[sp - 2];
                    c = ordinary(vm, fn_value) orelse return null;
                    caps = vm.heap.raw(Value, vm.obj(fn_value).b);
                    arg = stack[sp - 1];
                    cost.* += 1;
                    break;
                },
                .ret => return state.toBool(vm, stack[sp - 1]),
                else => return null,
            }
        } else return null;
    }
    return null;
}

fn compare(op: Op, x: f64, y: f64) bool {
    return switch (op) {
        .ge => x >= y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        else => unreachable,
    };
}

/// A fresh callback cannot escape a pure predicate. Borrow its boxes until the call
/// returns, or leave the closure instruction intact on a guard miss or short slice.
pub const Every = struct {
    items: []const Value,
    code: *const heap.Code,
    caps: [8]Value,
};

pub fn prepare(vm: *Vm, array: Value, key: Value, callback: Value, slot: u16, box: Value) ?Every {
    if (!state.denseArray(vm, array) or vm.fp + 4 >= vm.frames.len) return null;
    const receiver = vm.obj(array);
    if (receiver.count != 0 or receiver.proto != vm.realm.array) return null;
    const i = state.findOwn(vm, receiver.proto, key.payload()) orelse return null;
    const p = state.props(vm, receiver.proto)[i];
    if (p.flags & state.prop_accessor != 0) return null;
    const method = p.value;
    if (!method.isObject() or vm.obj(method).class != .closure) return null;
    const c = vm.heap.code(vm.obj(method).a);
    if (c.source != 0 or c.code >= vm.pinned or c.text_start != start("every(f, self = undefined) {")) return null;
    if (vm.realm.converted != 0 or vm.in_native or vm.heap.limit -| vm.heap.top < 256) return null;
    if (vm.frame().base + vm.heap.code(vm.frame().code).nslots + 128 >= vm.stack.len) return null;
    const items = vm.elements(array);
    if (items.len == 0 or items.len > 256 or c.nslots != 8) return null;
    const code = plainCode(vm.heap.code(callback.payload())) orelse return null;
    if (code.ncaps > 8 or !hasCall(vm, vm.heap.raw(Value, c.consts)[0].payload())) return null;
    var caps: [8]Value = undefined;
    for (vm.heap.raw(u32, code.caps)[0..code.ncaps], 0..) |desc, j| {
        if (desc == std.math.maxInt(u32)) return null;
        caps[j] = if (desc & 1 != 0) ops.capBox(vm, @intCast(desc >> 1)) else if (desc >> 1 == slot) box else vm.stack[vm.frame().base + (desc >> 1)];
    }
    return .{ .items = items, .code = code, .caps = caps };
}

pub fn every(vm: *Vm, e: *const Every, charge: *u64) ?Value {
    // Method call, default self, toObj, lengthOf and callable take 1 + 1 + 4 + 4 + 2 polls.
    var cost: u64 = 12;
    for (e.items) |item| {
        // Loop test, presence, callback and its result. Only success takes the back edge.
        cost += 4;
        const pass = predicate(vm, e.code, e.caps[0..e.code.ncaps], item, &cost) orelse return null;
        if (!pass) {
            charge.* += cost;
            return .false;
        }
        cost += 1;
    }
    charge.* += cost + 1;
    return .true;
}

const Math = struct {
    op: Op,
    right: f64,

    fn decode(vm: *Vm, c: *const heap.Code) ?Math {
        const b = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
        if (c.nparams == 0 or b.len < 7 or b[0] != @backingInt(Op.get_loc) or bc.readU16(b, 1) != 0) return null;
        if (b[3] != @backingInt(Op.push_i8) or b[6] != @backingInt(Op.ret)) return null;
        const op: Op = @fromBackingInt(b[5]);
        switch (op) {
            .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => {},
            else => return null,
        }
        return .{ .op = op, .right = @floatFromInt(@as(i8, @bitCast(b[4]))) };
    }

    fn apply(m: Math, x: f64) Value {
        if (m.op == .add) return Value.number(x + m.right);
        return Value.number(ops.numeric(m.op, x, m.right));
    }
};

/// The first ordinary iteration already ran the species constructor and validated the
/// callback. A changed length, a sparse source or an exotic destination stays in JS.
pub fn resumeLoop(vm: *Vm, frame: *const state.Frame, body: []const u8, locals: [*]Value) void {
    const c = vm.heap.code(frame.code);
    if (c.source != 0 or c.code >= vm.pinned or vm.heap.inject != 0 or vm.realm.converted != 0) return;
    if (vm.fp + 2 >= vm.frames.len or frame.base + 128 >= vm.stack.len) return;
    if (body.len < 8 or body[0] != @backingInt(Op.reg_pair) or body[7] != @backingInt(Op.jump_false)) return;
    const index = bc.readU16(body, 1);
    const end = bc.readU16(body, 4);
    if (c.text_start == start("(o, len, f, skipHoles) => {") and c.nslots == 11 and index == 6 and end == 1) {
        return copyItems(vm, locals);
    }
    if (c.text_start == start("reduce(f, ...init) {") and c.nslots == 8 and index == 6 and end == 5) {
        return fold(vm, locals);
    }
    const filter = c.text_start == start("filter(f, self = undefined) {");
    if (!filter and c.text_start != start("map(f, self = undefined) {")) return;
    if (end != 6 or index != @as(u16, if (filter) 9 else 8) or c.nslots != @as(u16, if (filter) 11 else 9)) return;
    const callback = ordinary(vm, locals[0]) orelse return;
    const math = Math.decode(vm, callback) orelse return;
    if (!callsDirectly(vm, locals[0], vm.heap.raw(Value, c.consts)[0].payload())) return;
    const src = locals[5];
    const dst = locals[7];
    if (!state.denseArray(vm, src) or !dst.isObject() or src == dst) return;
    const out = vm.objMut(dst);
    if (out.class != .array or out.lock != 0 or out.bits & (heap.indexed | heap.length_readonly) != 0) return;
    const items = vm.elements(src);
    if (locals[end] != Value.number(@floatFromInt(items.len))) return;
    const slots = vm.heap.rawMut(Value, out.a);
    var i: u32 = @intFromFloat(locals[index].asNumber());
    var to: u32 = @intFromFloat(locals[8].asNumber());
    while (i < items.len) : (i += 1) {
        const v = items[i];
        if (!v.isNumber()) break;
        const result = math.apply(v.asNumber());
        const write = !filter or (result.asNumber() != 0 and !std.math.isNan(result.asNumber()));
        // Map takes four polls and filter six. createData adds its two calls and branch.
        const cost: u64 = @as(u64, if (filter) 6 else 4) + @as(u64, if (write) 3 else 0);
        if (vm.fuel < cost) break;
        if (write) {
            if (to >= out.c or to > out.b) break;
            // No call can move the buffer. Only filling the last hole needs a density scan.
            const last_hole = to + 1 == out.b and slots[to] == .hole;
            slots[to] = if (filter) v else result;
            to += 1;
            out.b = @max(out.b, to);
            if (last_hole) state.settleHoles(vm, dst);
        }
        if (filter) locals[10] = v;
        vm.fuel -= cost;
    }
    locals[index] = Value.number(@floatFromInt(i));
    if (filter) locals[8] = Value.number(@floatFromInt(to));
}

fn copyItems(vm: *Vm, locals: [*]Value) void {
    if (!state.denseArray(vm, locals[0]) or !state.denseArray(vm, locals[4])) return;
    const items = vm.elements(locals[0]);
    if (locals[1] != Value.number(@floatFromInt(items.len))) return;
    const out = vm.objMut(locals[4]);
    var i: u32 = @intFromFloat(locals[6].asNumber());
    // Skip holes and undefined through the original loop. Each other item takes six
    // control transfers including the back edge, and three polls in createData.
    while (i < items.len and vm.fuel >= 9 and out.b < out.c) : (i += 1) {
        if (items[i] == .undefined) break;
        vm.heap.rawMut(Value, out.a)[out.b] = items[i];
        out.b += 1;
        locals[7] = items[i];
        vm.fuel -= 9;
    }
    locals[6] = Value.number(@floatFromInt(i));
}

fn fold(vm: *Vm, locals: [*]Value) void {
    const c = ordinary(vm, locals[0]) orelse return;
    if (c.nparams < 2 or !state.denseArray(vm, locals[4]) or !locals[7].isNumber()) return;
    const b = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
    if (b.len < 8 or b[0] != @backingInt(Op.reg_pair) or b[7] != @backingInt(Op.ret)) return;
    if (bc.readU16(b, 1) != 0 or bc.readU16(b, 4) != 1 or b[6] != @backingInt(Op.add)) return;
    const items = vm.elements(locals[4]);
    if (locals[5] != Value.number(@floatFromInt(items.len))) return;
    var i: u32 = @intFromFloat(locals[6].asNumber());
    var sum = locals[7].asNumber();
    while (i < items.len and vm.fuel >= 4 and items[i].isNumber()) : (i += 1) {
        sum += items[i].asNumber();
        vm.fuel -= 4;
    }
    locals[6] = Value.number(@floatFromInt(i));
    locals[7] = Value.number(sum);
}
