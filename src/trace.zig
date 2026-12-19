//! Guarded register blocks for loops that call pure closures. Each operation names its
//! operands. A block lives only until the next side exit. The heap never holds a trace.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const arrays = @import("array_loop.zig");
const bc = @import("bytecode.zig");
const Value = @import("heap.zig").Value;
const Vm = vm_mod.Vm;
const Op = bc.Op;

const slots = 16;
const limit = 512;
const Ref = u16;
const Node = struct { op: Op, a: Ref, b: Ref, key: u32 = 0 };
const Field = struct { key: u32, value: Ref };
const Record = struct { len: u8 = 0, fields: [8]Field = undefined };
const Frame = struct {
    closure: u32,
    bytes: []const u8,
    constants: [*]const Value,
    pc: u32 = 0,
    base: u32,
    stack: u32 = 0,
    locals: [slots]Ref = @splat(0),
};

/// Run whole iterations only. Keep one iteration in reserve: its ordinary instructions
/// reconstruct every virtual local before a guard miss, a fuel stop or a loop exit.
pub noinline fn run(vm: *Vm, bytes: []const u8, locals: [*]Value, constants: [*]const Value) void {
    if (bytes.len > 384 or vm.heap.inject != 0 or vm.gc_retry or vm.heap.inject_hold) return;
    if (vm.realm.converted != 0 or vm.fuel < 32) return;
    // Reserve the final ordinary pass: at most one 128-unit string per node and 32
    // records including both property table growths. No other accepted op allocates.
    if (vm.heap.limit -| vm.heap.top < limit * 272 + 32 * 512) return;
    const f = vm.frame();
    const count = vm.heap.code(f.code).nslots;
    if (count > slots) return;
    var t: Trace = .{ .vm = vm };
    // Scratch records cannot escape: only numeric locals cross a trace boundary.
    const top = vm.heap.top;
    defer vm.heap.top = top;
    t.frames[0] = .{ .closure = f.closure, .bytes = bytes, .constants = constants, .base = f.base };
    for (locals[0..count], 0..) |v, i| {
        if (!v.isNumber()) continue;
        const ref = t.put(.{ .op = .get_loc, .a = 0, .b = 0 }, v) orelse return;
        t.frames[0].locals[i] = ref;
        t.inputs[i] = ref;
    }
    t.record() orelse return;
    if (t.cost > vm.fuel / 2 or t.operations == 0 or (t.box != null and t.every == null)) return;
    const outputs = t.frames[0].locals;
    // Only numbers carry between iterations. A virtual record can be dead at the head,
    // but a later iteration cannot read it before its defining store.
    for (t.inputs, outputs) |input, output| {
        if (input != 0 and (output == 0 or !t.values[output].isNumber())) return;
    }
    var pending: [slots]Value = undefined;
    var left = @min(vm.fuel, t.cost * 65536);
    var pending_cost: u64 = 0;
    while (left >= t.cost and t.replay() and left >= t.charge) : (left -= t.charge) {
        for (t.inputs, outputs) |input, out| {
            if (input != 0 and !t.values[out].isNumber()) return;
        }
        if (pending_cost != 0) {
            for (t.inputs, 0..) |input, i| if (input != 0) {
                locals[i] = pending[i];
            };
            vm.fuel -= pending_cost;
        }
        pending_cost = t.charge;
        for (t.inputs, outputs, 0..) |input, out, i| if (input != 0) {
            pending[i] = t.values[out];
        };
        for (t.inputs, 0..) |input, i| if (input != 0) {
            t.values[input] = pending[i];
        };
    }
    assert(vm.fuel >= t.cost);
    assert(vm.fp > 0);
}

const Trace = struct {
    vm: *Vm,
    frames: [12]Frame = undefined,
    depth: u32 = 0,
    inputs: [slots]Ref = @splat(0),
    stack: [128]Ref = undefined,
    sp: u32 = 0,
    nodes: [limit]Node = undefined,
    values: [limit]Value = undefined,
    order: [limit]Ref = undefined,
    operations: u32 = 0,
    next: Ref = 1,
    records: [32]Record = undefined,
    used: u16 = 0,
    cost: u64 = 1,
    charge: u64 = 0,
    box: ?u16 = null,
    row: ?Ref = null,
    every: ?arrays.Every = null,
    props: []@import("heap.zig").Prop = &.{},

    fn put(t: *Trace, node: Node, value: Value) ?Ref {
        if (t.next == limit) return null;
        const r = t.next;
        t.next += 1;
        t.nodes[r] = node;
        t.values[r] = value;
        return r;
    }

    fn constant(t: *Trace, value: Value) ?Ref {
        if (value == .hole) return null;
        return t.put(.{ .op = .push_const, .a = 0, .b = 0 }, value);
    }

    fn push(t: *Trace, ref: ?Ref) ?void {
        const r = ref orelse return null;
        if (r == 0 or t.sp == t.stack.len) return null;
        t.stack[t.sp] = r;
        t.sp += 1;
    }

    fn pop(t: *Trace) Ref {
        assert(t.sp > t.frames[t.depth].stack);
        t.sp -= 1;
        return t.stack[t.sp];
    }

    fn replay(t: *Trace) bool {
        t.charge = t.cost;
        for (t.order[0..t.operations]) |dst| {
            const n = t.nodes[dst];
            t.values[dst] = switch (n.op) {
                .call_method => blk: {
                    const rec = &t.records[n.a];
                    for (t.props, rec.fields[0..rec.len]) |*p, field_value| p.value = t.values[field_value.value];
                    break :blk arrays.every(t.vm, &t.every.?, &t.charge) orelse return false;
                },
                .jump => blk: {
                    const take = vm_mod.toBool(t.vm, t.values[n.a]);
                    t.charge += @intFromBool(take);
                    break :blk if (take) t.values[n.b] else t.values[n.key];
                },
                else => evaluate(t.vm, n, t.values[n.a], t.values[n.b]) orelse return false,
            };
        }
        return true;
    }

    fn dynamic(t: *Trace, n: Node, initial: Value) ?Ref {
        const dst = t.put(n, initial) orelse return null;
        t.order[t.operations] = dst;
        t.operations += 1;
        return dst;
    }

    fn emit(t: *Trace, n: Node) ?Ref {
        const a = t.values[n.a];
        const b = t.values[n.b];
        if (a == .hole or b == .hole) return null;
        const value = evaluate(t.vm, n, a, b) orelse return null;
        if (t.nodes[n.a].op == .push_const and t.nodes[n.b].op == .push_const) return t.constant(value);
        return t.dynamic(n, value);
    }

    fn binary(t: *Trace, op: Op, a: Ref, b: Ref) ?Ref {
        if (a == 0 or b == 0) return null;
        // A concatenation of known strings cannot call JS. Leave it virtual only if
        // no operation observes its contents, including on an untaken error path.
        if (op == .add and t.string(a) and t.string(b)) {
            const len = t.length(a) + t.length(b);
            if (len > 128) return null;
            return t.put(.{ .op = .to_string, .a = a, .b = b, .key = len }, .hole);
        }
        return t.emit(.{ .op = op, .a = a, .b = b });
    }

    fn string(t: *Trace, r: Ref) bool {
        return t.nodes[r].op == .to_string or (t.nodes[r].op == .push_const and t.values[r].isString());
    }

    fn length(t: *Trace, r: Ref) u32 {
        if (t.nodes[r].op == .to_string) return t.nodes[r].key;
        return t.vm.heap.strLen(t.values[r].payload());
    }

    fn object(t: *Trace) ?Ref {
        if (t.used == t.records.len) return null;
        const index = t.used;
        t.records[index] = .{};
        t.used += 1;
        return t.put(.{ .op = .make_object, .a = index, .b = 0 }, .hole);
    }

    fn store(t: *Trace, obj: Ref, k: Value, r: Ref, init: bool) ?void {
        if (t.nodes[obj].op != .make_object or !k.isString()) return null;
        const rec = &t.records[t.nodes[obj].a];
        if (rec.len == rec.fields.len) return null;
        const vm = t.vm;
        const key = k.payload();
        if (!init) {
            const proto = vm.heap.obj(vm.realm.object);
            if (proto.proto != 0 or proto.class != .plain) return null;
            if (vm_mod.findOwn(vm, vm.realm.object, key) != null) return null;
        }
        for (rec.fields[0..rec.len]) |p| if (vm.heap.strEql(p.key, key)) return null;
        rec.fields[rec.len] = .{ .key = key, .value = r };
        rec.len += 1;
    }

    fn field(t: *Trace, obj: Ref, k: Value) ?Ref {
        const vm = t.vm;
        if (!k.isString()) return null;
        const key = k.payload();
        if (t.nodes[obj].op == .make_object) {
            const rec = &t.records[t.nodes[obj].a];
            for (rec.fields[0..rec.len]) |p| if (vm.heap.strEql(p.key, key)) return p.value;
            return null;
        }
        const v = t.values[obj];
        if (v.isString() and vm.heap.strIs(key, "length")) return t.emit(.{ .op = .to_numeric, .a = obj, .b = obj });
        if (!v.isObject()) return null;
        if (vm.obj(v).class == .array and vm.heap.strIs(key, "length")) {
            if (t.nodes[obj].op != .push_const) return null;
            return t.constant(Value.number(@floatFromInt(vm.obj(v).b)));
        }
        if (vm.obj(v).class != .plain or vm.obj(v).bits != 0) return null;
        const index = vm_mod.findOwn(vm, v.payload(), key) orelse return null;
        const p = vm_mod.props(vm, v.payload())[index];
        if (p.flags != 0 or index >= 65536) return null;
        const slot = t.constant(Value.number(@floatFromInt(index))) orelse return null;
        return t.emit(.{ .op = .get_field, .a = obj, .b = slot, .key = p.key });
    }

    fn element(t: *Trace, method: bool) ?void {
        const key = t.pop();
        const obj = t.pop();
        if (method) t.push(obj) orelse return null;
        if (t.values[key].isNumber()) return t.push(t.emit(.{ .op = .get_elem, .a = obj, .b = key }));
        if (t.nodes[key].op != .push_const) return null;
        return t.push(t.field(obj, t.values[key]));
    }

    fn enter(t: *Trace, method: bool, argc: u8) ?void {
        const vm = t.vm;
        const parent = &t.frames[t.depth];
        if (t.depth + 1 == t.frames.len or vm.fp + t.depth >= vm.frames.len) return null;
        const args = t.sp - argc;
        const callee = t.stack[args - 1];
        const v = t.values[callee];
        if (t.nodes[callee].op != .push_const or !v.isObject() or vm.obj(v).class != .closure) return null;
        const c = vm.heap.code(vm.obj(v).a);
        if (c.flags & ~(vm_mod.code_arrow | vm_mod.code_named) != 0) return null;
        if (c.nslots > slots or c.nparams != argc) return null;
        const outer = vm.heap.code(if (t.depth == 0) vm.frame().code else vm.heap.obj(parent.closure).a);
        const base = parent.base + outer.nslots + args - parent.stack;
        if (base + c.nslots + c.stack + 16 >= vm.stack.len) return null;
        t.sp = args - 1 - @as(u32, @intFromBool(method));
        t.depth += 1;
        t.frames[t.depth] = .{
            .closure = v.payload(),
            .bytes = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len],
            .constants = vm.heap.raw(Value, c.consts).ptr,
            .base = base,
            .stack = t.sp,
        };
        @memcpy(t.frames[t.depth].locals[0..argc], t.stack[args..][0..argc]);
    }

    fn callback(t: *Trace, f: *Frame, slot: u16) ?void {
        if (t.depth != 0 or t.every != null or f.pc + 8 > f.bytes.len) return null;
        const b = f.bytes[f.pc..];
        if (b[0] != @backingInt(Op.get_method) or b[3] != @backingInt(Op.make_closure)) return null;
        if (b[6] != @backingInt(Op.call_method) or b[7] != 1) return null;
        const obj = t.row orelse return null;
        const r = t.nodes[obj].a;
        const rec = &t.records[r];
        if (rec.len == 0) return null;
        for (rec.fields[0..rec.len]) |p| if (t.values[p.value] == .hole) return null;
        const vm = t.vm;
        const row = vm.newPlainObject(vm.realm.object, rec.len) catch return null;
        vm.objMut(row).count = rec.len;
        t.props = vm_mod.propsMut(vm, row.payload());
        for (t.props, rec.fields[0..rec.len]) |*p, field_value| p.key = field_value.key;
        const box = @import("ops.zig").newBox(vm, row) catch return null;
        const array = vm.stack[f.base + slot];
        const key = f.constants[bc.readU16(b, 1)];
        const code = f.constants[bc.readU16(b, 4)];
        t.every = arrays.prepare(vm, array, key, code, t.box.?, box) orelse return null;
        f.pc += 8;
        return t.push(t.dynamic(.{ .op = .call_method, .a = r, .b = 0 }, .false));
    }

    // Select between two pure arms. Only the first arm jumps over the second one.
    fn select(t: *Trace, f: *Frame, condition: Ref, delta: i32) ?bool {
        const b = f.bytes[f.pc..];
        if (delta == 8 and b.len >= 11 and b[0] == @backingInt(Op.push_const) and
            b[3] == @backingInt(Op.jump) and bc.readI32(b, 4) == 3 and b[8] == @backingInt(Op.push_const))
        {
            const yes = t.constant(f.constants[bc.readU16(b, 1)]) orelse return null;
            const no = t.constant(f.constants[bc.readU16(b, 9)]) orelse return null;
            f.pc += 11;
            t.push(t.dynamic(.{ .op = .jump, .a = condition, .b = yes, .key = no }, t.values[yes])) orelse return null;
            return true;
        }
        if (delta > 12 and b.len >= 12 and b[0] == @backingInt(Op.reg_math) and b[3] == @backingInt(Op.inc) and
            b[4] == @backingInt(Op.set_loc) and bc.readU16(b, 5) == b[1] and b[7] == @backingInt(Op.jump) and
            @as(i64, bc.readI32(b, 8)) + 12 == delta and delta <= b.len)
        {
            const old = f.locals[b[1]];
            const inc = t.binary(.inc, old, old) orelse return null;
            f.locals[b[1]] = t.dynamic(.{ .op = .jump, .a = condition, .b = inc, .key = old }, t.values[old]) orelse return null;
            f.pc += @intCast(delta);
            return true;
        }
        return false;
    }

    fn jump(t: *Trace, op: Op, f: *Frame, at: u32) ?void {
        if (op != .jump) {
            const r = if (op == .jump_true_keep) t.stack[t.sp - 1] else t.pop();
            const v = t.values[r];
            if (v == .hole) return null;
            if (op == .jump_false and (t.select(f, r, bc.readI32(f.bytes, at)) orelse return null)) return;
            if (v != .true and v != .false) return null;
            const guard: Op = if (v == .true) .jump_true else .jump_false;
            _ = t.emit(.{ .op = guard, .a = r, .b = r }) orelse return null;
            if ((op == .jump_false) != (v == .false)) return;
        }
        const pc = @as(i64, f.pc) + bc.readI32(f.bytes, at);
        if (pc < 0 or pc > f.bytes.len) return null;
        f.pc = @intCast(pc);
    }

    fn record(t: *Trace) ?void {
        for (0..2048) |_| {
            const f = &t.frames[t.depth];
            if (f.pc == f.bytes.len) {
                if (t.depth != 0 or t.sp != 0) return null;
                return;
            }
            const op: Op = @fromBackingInt(f.bytes[f.pc]);
            const at = f.pc + 1;
            f.pc += bc.size(op);
            if (bc.polls(op)) t.cost += 1;
            const u = if (bc.size(op) >= 3) bc.readU16(f.bytes, at) else 0;
            switch (op) {
                .get_loc, .reg_pair => if (f.locals[u] == 0) {
                    t.callback(f, u) orelse return null;
                } else t.push(f.locals[u]) orelse return null,
                .new_box => {
                    if (t.depth != 0 or t.box != null or f.locals[u] != 0) return null;
                    t.box = u;
                },
                .init_box => {
                    if (t.depth != 0 or t.box != u or t.row != null) return null;
                    t.row = t.pop();
                    if (t.nodes[t.row.?].op != .make_object) return null;
                },
                .set_loc => {
                    if (t.depth == 0 and t.box != null and t.inputs[u] == 0) return null;
                    f.locals[u] = t.pop();
                },
                .get_cap => {
                    const box = t.vm.heap.raw(Value, t.vm.heap.obj(f.closure).b)[u];
                    t.push(t.constant(t.vm.obj(box).value)) orelse return null;
                },
                .push_const => t.push(t.constant(f.constants[u])) orelse return null,
                .push_i8 => t.push(t.constant(Value.number(@floatFromInt(@as(i8, @bitCast(f.bytes[at])))))) orelse return null,
                .push_true, .push_false => t.push(t.constant(Value.boolean(op == .push_true))) orelse return null,
                .push_null => t.push(t.constant(.null)) orelse return null,
                .pop => _ = t.pop(),
                .get_field => t.push(t.field(t.pop(), f.constants[u])) orelse return null,
                .get_elem, .get_method_elem => t.element(op == .get_method_elem) orelse return null,
                .make_object => t.push(t.object()) orelse return null,
                .init_field => {
                    const r = t.pop();
                    t.store(t.stack[t.sp - 1], f.constants[u], r, true) orelse return null;
                },
                .set_elem => {
                    const r = t.pop();
                    const key = t.pop();
                    if (t.nodes[key].op != .push_const) return null;
                    t.store(t.pop(), t.values[key], r, false) orelse return null;
                    t.push(r) orelse return null;
                },
                .call, .call_method => t.enter(op == .call_method, f.bytes[at]) orelse return null,
                .ret => {
                    if (t.depth == 0 or t.sp != f.stack + 1) return null;
                    t.depth -= 1;
                },
                .jump_false, .jump_true_keep, .jump => t.jump(op, f, at) orelse return null,
                else => t.arithmetic(f, op, at) orelse return null,
            }
        }
        return null;
    }

    fn arithmetic(t: *Trace, f: *Frame, op: Op, at: u32) ?void {
        switch (op) {
            .reg_math => {
                const a = f.locals[f.bytes[at]];
                const b = f.locals[f.bytes[at + 1]];
                return t.push(t.binary(@fromBackingInt(f.bytes[at + 2]), a, b));
            },
            .add, .sub, .mod, .lt, .gt, .seq, .sne => {
                const b = t.pop();
                return t.push(t.binary(op, t.pop(), b));
            },
            .not => {
                const r = t.pop();
                return t.push(t.binary(op, r, r));
            },
            .typeof => {
                if (at + 4 > f.bytes.len or f.bytes[at] != @backingInt(Op.push_const)) return null;
                const cmp: Op = @fromBackingInt(f.bytes[at + 3]);
                if (cmp != .seq and cmp != .sne) return null;
                const k = f.constants[bc.readU16(f.bytes, at + 1)];
                const r = t.pop();
                if (!k.isString() or t.values[r] == .hole) return null;
                const v = t.values[r];
                if (!t.vm.heap.strIs(k.payload(), vm_mod.typeOf(t.vm, v))) return null;
                f.pc += 4;
                const tag = @as(u32, @intCast(@backingInt(v) >> 32));
                _ = t.emit(.{ .op = .typeof, .a = r, .b = r, .key = if (v.isNumber()) 0 else tag }) orelse return null;
                return t.push(t.constant(Value.boolean(cmp == .seq)));
            },
            else => return null,
        }
    }
};

fn evaluate(vm: *Vm, n: Node, a: Value, b: Value) ?Value {
    switch (n.op) {
        .get_elem => {
            if (!a.isObject() or !b.isNumber()) return null;
            const o = vm.obj(a);
            const i = b.asNumber();
            if (o.class != .array or !(i >= 0 and i < @as(f64, @floatFromInt(o.buffered())) and @trunc(i) == i)) return null;
            const v = vm.heap.raw(Value, o.a)[@intFromFloat(i)];
            return if (v == .hole) null else v;
        },
        .get_field => {
            if (!a.isObject()) return null;
            const o = vm.obj(a);
            const i: u32 = @intFromFloat(b.asNumber());
            if (o.class != .plain or o.bits != 0 or i >= o.count) return null;
            const p = vm_mod.props(vm, a.payload())[i];
            return if (p.key == n.key and p.flags == 0) p.value else null;
        },
        .typeof => {
            if (n.key == 0) return if (a.isNumber()) .true else null;
            if (a.isNumber() or @backingInt(a) >> 32 != n.key) return null;
            if (a.isObject() and vm.obj(a).class != .plain) return null;
            return .true;
        },
        .to_numeric => return if (a.isString()) Value.number(@floatFromInt(vm.heap.strLen(a.payload()))) else null,
        .jump_true => return if (a == .true) .true else null,
        .jump_false => return if (a == .false) .false else null,
        .seq, .sne => return Value.boolean(vm_mod.strictEquals(vm, a, b) == (n.op == .seq)),
        .not => return Value.boolean(!vm_mod.toBool(vm, a)),
        else => {},
    }
    if (!a.isNumber() or !b.isNumber()) return null;
    const x = a.asNumber();
    const y = b.asNumber();
    return switch (n.op) {
        .add => Value.number(x + y),
        .sub => Value.number(x - y),
        .mod => Value.number(@import("ops.zig").numeric(.mod, x, y)),
        .inc => Value.number(x + 1),
        .dec => Value.number(x - 1),
        .lt => Value.boolean(x < y),
        .gt => Value.boolean(x > y),
        else => null,
    };
}
