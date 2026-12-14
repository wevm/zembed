//! Validate register programs and resume points after gc.verify checks cell boundaries.
//! The window stream serves as a certificate: every edge must agree with its destination.
const std = @import("std");
const bc = @import("bytecode.zig");
const heap = @import("heap.zig");
const regs = @import("registers.zig");
const vm_mod = @import("vm.zig");
const invalid = std.math.maxInt(u32);

// The verifier visits every instruction, even in functions the turn never calls.
const effects = blk: {
    const names = @typeInfo(bc.Op).@"enum".field_names;
    const Entry = packed struct { pop: u3, push: u3, dynamic: bool };
    var table: [names.len]Entry = undefined;
    for (names) |name| {
        const op = @field(bc.Op, name);
        const effect = bc.effect(op);
        table[@backingInt(op)] = .{
            .pop = effect.pop,
            .push = effect.push,
            .dynamic = effect.dynamic,
        };
    }
    break :blk table;
};

// Bytecode's dispatch table requires dense tags. Reject unknown bytes before conversion.
fn decode(tag: u8) ?bc.Op {
    if (tag >= @typeInfo(bc.Op).@"enum".field_names.len) return null;
    return @fromBackingInt(tag);
}

fn raw(h: *heap.Heap, at: u32, kind: heap.RawKind) bool {
    if (at == 0) return false;
    const head = h.header(at);
    return head.kind == .raw and head.flags == @backingInt(kind);
}

const Program = struct {
    bytes: []const u8,
    map: []const u8,
    c: *const heap.Code,

    fn load(h: *heap.Heap, c: *const heap.Code) ?Program {
        if (!raw(h, c.code, .bytes) or !raw(h, c.consts, .values)) return null;
        if (!raw(h, c.caps, .bytes) or !raw(h, c.names, .values)) return null;
        if (!raw(h, c.lines, .bytes) or h.header(c.lines).len % 8 != 0) return null;
        if (c.nparams > c.nslots or c.stack > std.math.maxInt(u32) / 2) return null;
        if (c.nparams == 0 and c.flags & vm_mod.code_rest != 0) return null;
        if (c.name == 0 or h.header(c.name).kind != .string) return null;
        if (c.text != 0 and !raw(h, c.text, .bytes)) return null;
        if (h.header(c.caps).size - 16 < @as(u32, c.ncaps) * 4) return null;
        if (h.header(c.names).len / 8 < @as(u32, c.nslots) + c.ncaps) return null;
        const len = h.header(c.code).len;
        const buf = h.raw(u8, c.code);
        const wide = c.stack + c.nslots >= 255;
        if (len == 0 or len > buf.len / @as(u32, if (wide) 6 else 2)) return null;
        return .{ .bytes = buf[0..len], .map = buf[len..][0..regs.size(len, c.stack + c.nslots)], .c = c };
    }

    fn bound(p: Program, pc: u32) u32 {
        if (pc >= p.bytes.len) return invalid;
        if (p.map[pc] != 255) return p.map[pc];
        if (p.map.len == p.bytes.len) return invalid;
        const n = regs.window(p.map.ptr, pc, @intCast(p.bytes.len));
        return if (n >= 255) n else invalid;
    }

    fn check(p: Program, h: *heap.Heap) bool {
        if (p.bound(0) != p.c.nslots) return false;
        const constants = h.raw(heap.Value, p.c.consts)[0 .. h.header(p.c.consts).len / 8];
        var pc: u32 = 0;
        while (pc < p.bytes.len) {
            const op = decode(p.bytes[pc]) orelse return false;
            const next = pc + bc.size(op);
            if (next > p.bytes.len) return false;
            var i = pc + 1;
            while (i < next) : (i += 1) if (p.bound(i) != invalid) return false;
            const before = p.bound(pc);
            if (before != invalid) {
                if (before < p.c.nslots or before > p.c.stack + p.c.nslots) return false;
                if (!p.operands(pc, op, constants, h)) return false;
                if (!p.edges(pc, op, next, before)) return false;
            }
            pc = next;
        }
        return true;
    }

    fn edges(p: Program, pc: u32, op: bc.Op, next: u32, before: u32) bool {
        const effect = effects[@backingInt(op)];
        const count: u32 = if (!effect.dynamic) 0 else if (op == .make_array)
            bc.readU16(p.bytes, pc + 1)
        else
            p.bytes[pc + 1];
        const heritage = op == .make_class and p.bytes[pc + 3] != 0;
        const inputs = count + effect.pop + 2 * @as(u32, @intFromBool(heritage));
        const required = switch (op) {
            .iter_next, .iter_value, .iter_rest, .set_fields => 2,
            .set_home => 3,
            .object_rest => inputs + 1 + p.bytes[pc + 2],
            else => inputs,
        };
        if (before - p.c.nslots < required) return false;
        const after = before - inputs + effect.push;
        if (bc.format(op) == .i32) {
            const dst = @as(i64, next) + bc.readI32(p.bytes, pc + 1);
            if (dst < 0 or dst >= p.bytes.len) return false;
            const expected = switch (op) {
                .try_begin => before + 1,
                .try_finally => before + 2,
                .iter_next, .push_resume => before,
                else => after,
            };
            if (p.bound(@intCast(dst)) != expected) return false;
        }
        return switch (op) {
            .ret, .throw, .throw_const_assign, .jump => true,
            else => p.bound(next) == after,
        };
    }

    fn operands(p: Program, pc: u32, op: bc.Op, constants: []const heap.Value, h: *heap.Heap) bool {
        const b = p.bytes;
        const u: u32 = switch (bc.format(op)) {
            .u16, .u16_u8 => bc.readU16(b, pc + 1),
            else => 0,
        };
        return switch (op) {
            .get_loc, .set_loc, .get_box, .set_box, .init_box, .new_box, .copy_box, .box_slot, .hole_slot, .init_this, .init_new_target => u < p.c.nslots,
            // A linked module has one environment entry per declaration, not per capture.
            .env_box => u < p.c.nslots,
            .get_cap, .set_cap => u < p.c.ncaps,
            .push_const => u < constants.len and (!constants[u].isObject() or
                (h.header(constants[u].payload()).kind == .object and
                    h.obj(constants[u].payload()).class == .plain and
                    h.obj(constants[u].payload()).proto == 0)),
            .get_global, .set_global, .typeof_global, .get_field, .set_field, .get_method, .delete_field, .define_field, .init_field, .define_method, .throw_const_assign, .declare_global, .define_global, .define_member, .new_private => u < constants.len and constants[u].isString(),
            .check_var, .check_function, .check_lexical, .declare_let, .declare_const, .init_lexical, .has_global, .delete_global => u < constants.len and constants[u].isString(),
            .strict_eval, .make_closure, .make_class, .set_fields => u < constants.len and constants[u].isObject() and
                h.header(constants[u].payload()).kind == .code and p.captures(h, h.code(constants[u].payload())) and
                (op != .strict_eval or evalSite(h, h.code(constants[u].payload()))),
            .make_regexp => u + 2 < constants.len and constants[u].isObject() and
                raw(h, constants[u].payload(), .bytes) and constants[u + 1].isString() and constants[u + 2].isString(),
            .decorate => b[pc + 1] < 4,
            .reg_pair => u < p.c.nslots and pc + 7 < b.len and b[pc + 3] == @backingInt(bc.Op.get_loc) and math(b[pc + 6], false),
            .reg_math => b[pc + 1] < p.c.nslots and b[pc + 2] < p.c.nslots and math(b[pc + 3], true),
            .ref_get, .ref_set, .ref_init, .ref_entry, .ref_copy, .ref_param, .ref_this => false,
            else => true,
        };
    }

    fn evalSite(h: *heap.Heap, child: *const heap.Code) bool {
        if (child.nslots != 0 or load(h, child) == null) return false;
        if (h.header(child.consts).len / 8 != child.ncaps) return false;
        const flags = h.raw(heap.Value, child.consts);
        const names = h.raw(heap.Value, child.names);
        const descriptors = h.raw(u32, child.caps);
        for (0..child.ncaps) |i| {
            if (!names[i].isString() or descriptors[i] == invalid) return false;
            if (!flags[i].isNumber()) return false;
            const flag = flags[i].asNumber();
            if (!(flag >= 0 and flag <= 15 and @trunc(flag) == flag)) return false;
        }
        return true;
    }

    fn captures(p: Program, h: *heap.Heap, child: *const heap.Code) bool {
        if (!raw(h, child.caps, .bytes)) return false;
        const descriptors = h.raw(u32, child.caps);
        if (child.ncaps > descriptors.len) return false;
        for (descriptors[0..child.ncaps]) |d| {
            if (d == invalid) continue;
            const count = if (d & 1 == 0) p.c.nslots else p.c.ncaps;
            if (d >> 1 >= count) return false;
        }
        return true;
    }
};

fn math(tag: u8, unary: bool) bool {
    return switch (decode(tag) orelse return false) {
        .inc, .dec => unary,
        .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr, .lt, .le, .gt, .ge => true,
        else => false,
    };
}

fn matches(h: *heap.Heap, at: u32, code: u32) bool {
    if (at == 0 or h.header(at).kind != .object) return false;
    const o = h.obj(at);
    return o.class == .closure and o.a == code;
}

fn handlerFits(p: Program, kind: vm_mod.HandlerKind, pc: u32, dst: u32, limit: u32) bool {
    if (dst < p.c.nslots or dst > limit) return false;
    return switch (kind) {
        .iter => pc == 0 and limit - dst >= 2,
        .catch_ => p.bound(pc) == dst + 1,
        .finally => p.bound(pc) == dst + 2,
    };
}

fn activation(h: *heap.Heap, o: *const heap.Object) bool {
    if (!raw(h, o.a, .values) or !raw(h, o.b, .bytes)) return false;
    const values = h.raw(heap.Value, o.a);
    const m = h.raw(u32, o.b);
    if (values.len < 5 or m.len < 4 or m[1] > values.len - 5 or m[2] > (m.len - 4) / 3) return false;
    if (!values[1].isObject() or h.header(values[1].payload()).kind != .code) return false;
    if (!values[0].isObject() or !matches(h, values[0].payload(), values[1].payload())) return false;
    const p = Program.load(h, h.code(values[1].payload())) orelse return false;
    const end = p.bound(m[0]);
    if (end == invalid or m[1] < p.c.nslots or (end != m[1] and end != m[1] + 1)) return false;
    for (0..m[2]) |i| {
        const kind = m[4 + i * 3];
        if (kind > @backingInt(vm_mod.HandlerKind.iter)) return false;
        if (!handlerFits(p, @fromBackingInt(@as(u8, @intCast(kind))), m[5 + i * 3], m[6 + i * 3], m[1])) return false;
    }
    return true;
}

pub fn valid(vm: *vm_mod.Vm, index: []const u32, rest: u32) bool {
    const h = &vm.heap;
    var cursor = rest;
    var pos: u32 = 0;
    while (pos < index.len or cursor < h.top) {
        const at = if (pos < index.len) index[pos] else cursor;
        if (pos < index.len) pos += 1 else cursor += h.header(at).size;
        switch (h.header(at).kind) {
            .code => {
                const p = Program.load(h, h.code(at)) orelse return false;
                if (p.c.source >= vm.sources.len or !p.check(h)) return false;
            },
            .object => {
                const o = h.obj(at);
                if (o.class == .activation and !activation(h, o)) return false;
                if (o.class == .closure) {
                    if (o.a == 0 or h.header(o.a).kind != .code or !raw(h, o.b, .values)) return false;
                    if (o.c < h.code(o.a).ncaps or o.c > h.raw(heap.Value, o.b).len) return false;
                }
            },
            else => {},
        }
    }
    var handlers = vm.nh;
    var i = vm.fp;
    while (i != 0) {
        i -= 1;
        const f = vm.frames[i];
        if (f.code == 0 or h.header(f.code).kind != .code or f.base > vm.sp or f.ret_sp > f.base) return false;
        if (!matches(h, f.closure, f.code)) return false;
        const p = Program.load(h, h.code(f.code)) orelse return false;
        if (p.c.nslots + p.c.stack + 16 >= vm.stack.len - f.base) return false;
        const end = p.bound(f.pc);
        if (end == invalid or p.c.nslots > vm.sp - f.base or f.handlers > handlers) return false;
        if (i + 1 == vm.fp and end != vm.sp - f.base) return false;
        for (vm.handlers[f.handlers..handlers]) |handler| {
            if (handler.sp < f.base) return false;
            if (!handlerFits(p, handler.kind, handler.pc, handler.sp - f.base, vm.sp - f.base)) return false;
        }
        handlers = f.handlers;
    }
    if (handlers != 0) return false;
    const stop = vm.paused;
    return switch (stop.kind) {
        .call => stop.floor < vm.fp and vm.frames[stop.floor].ret_sp == stop.base,
        .none, .jobs => stop.floor == 0 and stop.base == 0,
    };
}
