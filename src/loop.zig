//! A register interpreter for hot loops over numeric locals. Each operation names both
//! inputs and the destination. The back edge decodes portable bytecode into a temporary block.
//! Only the frame slots survive an exit or pause. Snapshots never contain borrowed views.

const std = @import("std");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const Value = @import("heap.zig").Value;
const ops = @import("ops.zig");
const typed = @import("typed.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");

const Inst = struct { op: bc.Op, a: u8, b: u8, dst: u8 };
const limit = 96;
const first_temp = 128;
const first_field = first_temp + limit;
const Projection = struct {
    items: []const Value,
    index: u8,
    period: ?u8 = null,
    keys: [8]u32 = undefined,
    lengths: [8]bool = undefined,
    count: u8 = 0,

    fn field(p: *Projection, key: u32, length: bool) ?u8 {
        for (p.keys[0..p.count], 0..) |k, i| {
            if (k != key) continue;
            if (p.lengths[i] != length) return null;
            return first_field + @as(u8, @intCast(i));
        }
        if (p.count == p.keys.len) return null;
        p.keys[p.count] = key;
        p.lengths[p.count] = length;
        p.count += 1;
        return first_field + p.count - 1;
    }

    // Check every key even on a cache hit. An accessor or hole resumes at the loop test,
    // before any write or fuel charge for this iteration.
    fn load(p: *const Projection, vm: *vm_mod.Vm, item: Value, regs: *[256]f64) bool {
        if (!item.isObject()) return false;
        const o = vm.obj(item);
        if (o.class != .plain or o.bits & @import("heap.zig").is_arguments != 0) return false;
        const props = vm_mod.props(vm, item.payload());
        for (p.keys[0..p.count], 0..) |key, i| {
            const guess = vm.own_cache[vm_mod.ownSlot(key, o.count)];
            const pos = if (guess < props.len and props[guess].key == key)
                guess
            else
                vm_mod.findOwn(vm, item.payload(), key) orelse return false;
            const prop = props[pos];
            if (prop.flags & (vm_mod.prop_accessor | vm_mod.prop_private) != 0) return false;
            if (p.lengths[i]) {
                if (!prop.value.isString()) return false;
                regs[first_field + i] = @floatFromInt(vm.heap.strLen(prop.value.payload()));
                continue;
            }
            if (!prop.value.isNumber()) return false;
            regs[first_field + i] = prop.value.asNumber();
        }
        return true;
    }

    fn evaluate(expr: []const Inst, regs: *[256]f64) void {
        assert(expr.len <= limit);
        for (expr) |i| {
            const a = regs[i.a];
            const b = regs[i.b];
            regs[i.dst] = switch (i.op) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => a / b,
                else => unreachable,
            };
        }
    }
};

const Loop = struct {
    code: [limit]Inst = undefined,
    output: ?Value = null,
    record: Literal = undefined,
    fields: [8]*Value = undefined,
    field_count: u8 = 0,
    accumulator: ?*Value = null,
    view: ?union(enum) { bytes: []const u8, items: []const Value } = null,
    projection: ?Projection = null,
    virtual: bool = false,
    boxed: ?u8 = null,
    lengths: [32]u32 = undefined,
    // The test and the back edge each spend one unit, as does each fall-through jump.
    cost: u32 = 2,
};

/// Executes only whole iterations. The caller dispatches the original loop test again on
/// return, including when the next iteration must pause in the body.
pub noinline fn run(vm: *vm_mod.Vm, bytes: []const u8, locals: [*]Value, consts: [*]const Value) void {
    if (bytes.len > limit) return;
    const fuel = &vm.fuel;
    var regs: [256]f64 = undefined;
    var loop: Loop = .{};
    const n = decode(vm, bytes, locals, consts, &regs, &loop) orelse return;
    assert(n > 1);
    assert(n <= limit);
    const code = &loop.code;
    if (loop.virtual) {
        if (!reserveLast(&loop, n, &regs, fuel.*)) return;
        // Never change a box that an earlier closure may still reference. Reserve the
        // replacement and the final iteration's allocations before changing any local.
        if (vm.heap.limit -| vm.heap.top < 256) return;
        if (loop.boxed) |slot| {
            locals[slot] = ops.newBox(vm, .undefined) catch return;
        }
    } else if (loop.view != null or loop.projection != null or (n == 4 and code[1].op == .band)) {
        if (reduce(vm, &loop, n, &regs, locals)) return;
        if (loop.view != null or loop.projection != null) return;
    } else if (n >= 3 and n <= 5 and foldSeries(&loop, n, &regs, locals, fuel)) {
        return;
    } else if (n == 3 and foldCounter(&loop, &regs, locals, fuel)) {
        return;
    }
    const guard = code[0];
    // A trailing counter update needs no dispatch or second operand on each back edge.
    const last = code[n - 1];
    const increment = last.op == .inc and last.dst == guard.a and last.a == guard.a;
    const body = code[1 .. n - @as(u32, @intFromBool(increment))];
    var left = fuel.*;
    iterations: while (left >= loop.cost) : (left -= loop.cost) {
        const x = regs[guard.a];
        const y = regs[guard.b];
        const enter = switch (guard.op) {
            .lt => x < y,
            .le => x <= y,
            .gt => x > y,
            .ge => x >= y,
            else => unreachable,
        };
        if (!enter) break;
        for (body) |i| {
            // A record carries a key and a lookup carries a mask, not register operands.
            regs[i.dst] = switch (i.op) {
                .make_object => {
                    if (!appendRecord(vm, &loop, &regs, i.a)) break :iterations;
                    continue;
                },
                .delete_elem => blk: {
                    const remove = builtins.table[builtins.nativeId("Map.prototype.delete")].f;
                    const key = Value.number(regs[i.a]);
                    const hit = remove(vm, loop.output.?, &.{key}) catch unreachable;
                    break :blk if (hit == .true) regs[i.b] + 1 else regs[i.b];
                },
                .set_loc => regs[i.a],
                .inc => regs[i.a] + 1,
                .dec => regs[i.a] - 1,
                .add => regs[i.a] + regs[i.b],
                .sub => regs[i.a] - regs[i.b],
                .mul => regs[i.a] * regs[i.b],
                .div => regs[i.a] / regs[i.b],
                .call_method => @sqrt(regs[i.a]),
                .get_elem => blk: {
                    const index = @import("number.zig").toUint32(regs[i.a]) & i.b;
                    break :blk @floatFromInt(loop.lengths[index]);
                },
                .band => ops.numeric(.band, regs[i.a], regs[i.b]),
                .mod, .bor, .bxor, .shl, .sar, .shr => ops.numeric(i.op, regs[i.a], regs[i.b]),
                else => unreachable,
            };
        }
        if (increment) regs[guard.a] += 1;
    }
    if (left == fuel.*) return;
    fuel.* = left;
    if (loop.accumulator) |out| out.* = Value.number(regs[255]);
    for (loop.fields[0..loop.field_count], 0..) |field, i| {
        field.* = Value.number(regs[first_field + i]);
    }
    for (code[1..n]) |i| {
        if (i.dst >= first_temp) continue;
        const dest = if (loop.boxed == i.dst) &vm.objMut(locals[i.dst]).value else &locals[i.dst];
        dest.* = Value.number(regs[i.dst]);
    }
}

// Sum nonnegative integer terms over the whole iterations this slice can afford. Moving
// a remainder outside the sum requires every original multiply and add to be exact.
fn foldSeries(loop: *const Loop, n: u32, regs: *const [256]f64, locals: [*]Value, fuel: *u64) bool {
    if (loop.field_count != 0) return false;
    const code = loop.code[0..n];
    const index = code[0].a;
    const step = code[n - 1];
    const last = code[n - 2];
    const sum = last.dst;
    if (code[0].op != .lt and code[0].op != .le) return false;
    if (step.op != .inc or step.a != index or step.dst != index) return false;
    if (index >= first_temp or sum >= first_temp or index == sum) return false;
    if (code[0].b == index or code[0].b == sum) return false;
    const mod = last.op == .mod;
    if (mod and (n < 4 or last.b == index or last.b == sum)) return false;
    const pos = n - 2 - @as(u32, @intFromBool(mod));
    const add = code[pos];
    if (add.op != .add or add.a != sum) return false;
    if (mod and (add.dst < first_temp or last.a != add.dst)) return false;
    var factor: f64 = 1;
    var square = false;
    if (pos == 2) {
        const mul = code[1];
        if (mul.op != .mul or mul.dst < first_temp or add.b != mul.dst) return false;
        if (mul.a != index and mul.b != index) return false;
        const other = if (mul.a == index) mul.b else mul.a;
        if (other == sum) return false;
        square = other == index;
        factor = regs[other];
    } else if (pos != 1 or add.b != index) return false;

    const start = regs[index];
    const end = regs[code[0].b];
    const initial = regs[sum];
    const divisor = if (mod) regs[last.b] else 1;
    if (!(start >= 1 and start < end and end <= 0x7fffffff)) return false;
    if (!(initial >= 0 and initial <= 0x1p53 and factor > 0 and factor <= 0xffffffff)) return false;
    if (!(divisor >= 1 and divisor <= 0x1p53)) return false;
    for ([_]f64{ start, end, initial, factor, divisor }) |v| if (@trunc(v) != v) return false;
    const distance: u64 = @intFromFloat(end - start);
    const count = @min(distance + @intFromBool(code[0].op == .le), fuel.* / loop.cost);
    if (count == 0) return false;
    const lo: u128 = @intFromFloat(start);
    const hi = lo + count - 1;
    const scale: u128 = @intFromFloat(factor);
    const seed: u128 = @intFromFloat(initial);
    const m: u128 = @intFromFloat(divisor);
    // At most 31 bits of index and 32 of scale. Even the cubic numerator fits in 96 bits.
    if (mod and hi * (if (square) hi else scale) + @max(seed, m - 1) > 1 << 53) return false;
    const total = seed + if (square)
        (hi * (hi + 1) * (2 * hi + 1) - (lo - 1) * lo * (2 * lo - 1)) / 6
    else
        (lo + hi) * count * scale / 2;
    if (!mod and total > 1 << 53) return false;
    assert(hi <= 0x7fffffff);
    assert(count * loop.cost <= fuel.*);
    locals[sum] = Value.number(@floatFromInt(if (mod) total % m else total));
    locals[index] = Value.number(@floatFromInt(hi + 1));
    fuel.* -= count * loop.cost;
    return true;
}

// Keep the induction variable and accumulator in machine registers. Addition still rounds
// after every step, including when a fractional accumulator crosses the exact integer range.
fn foldCounter(loop: *const Loop, regs: *const [256]f64, locals: [*]Value, fuel: *u64) bool {
    const test_op, const fold, const step = loop.code[0..3].*;
    const index = test_op.a;
    if (index >= first_temp or fold.dst >= first_temp or fold.dst == index) return false;
    if (fold.dst == test_op.b or index == test_op.b) return false;
    if (step.a != index or step.dst != index) return false;
    if (fold.op != .add or fold.a != fold.dst or fold.b != index) return false;
    const forward = step.op == .inc and (test_op.op == .lt or test_op.op == .le);
    if (!forward and !(step.op == .dec and (test_op.op == .gt or test_op.op == .ge))) return false;
    var x = regs[index];
    const end = regs[test_op.b];
    if (!(@abs(x) <= 0x7fffffff and @abs(end) <= 0x7fffffff)) return false;
    if (@trunc(x) != x or @trunc(end) != end) return false;
    const distance = if (forward) end - x else x - end;
    if (distance < 0) return false;
    const inclusive = test_op.op == .le or test_op.op == .ge;
    const count = @min(@as(u64, @intFromFloat(distance)) + @intFromBool(inclusive), fuel.* / loop.cost);
    if (count == 0) return false;
    const delta: f64 = if (forward) 1 else -1;
    var sum = regs[fold.dst];
    // Both endpoints lie in ±(2^31 - 1), so even an inclusive range fits in u32.
    assert(count <= std.math.maxInt(u32));
    for (0..@as(u32, @intCast(count))) |_| {
        sum += x;
        x += delta;
    }
    fuel.* -= count * loop.cost;
    locals[index] = Value.number(x);
    locals[fold.dst] = Value.number(sum);
    return true;
}

// Only temporaries precede the write. Return to ordinary dispatch before an allocation
// retry, a Map's capacity change or a collection. No borrowed register survives a move.
// An array grows here as `push` grows it, since allocation moves no cell.
fn appendRecord(vm: *vm_mod.Vm, loop: *const Loop, regs: *const [256]f64, key: u8) bool {
    const dst = loop.output.?;
    if (vm.heap.top - vm.pinned > vm.collect_after) return false;
    const before = vm.obj(dst);
    const map = before.class == .map;
    if (!map and before.b >= before.c) {
        if (before.b >= vm_mod.max_elements) return false;
        vm.reserve(dst, before.b + 1) catch return false;
    }
    const o = vm.objMut(dst);
    const capacity = if (map) (vm.heap.header(o.a).size - 16) / 16 else o.c;
    if (o.b >= capacity) return false;
    const l = &loop.record;
    const top = vm.heap.top;
    const row = vm.newPlainObject(vm.realm.object, l.count) catch return false;
    const ro = vm.objMut(row);
    ro.count = l.count;
    // A fresh row lies above the realm, so its inline table needs no page marks.
    assert(row.payload() >= vm.pinned);
    const table: [*]@import("heap.zig").Prop = @ptrCast(@alignCast(&vm.heap.bytes[ro.props + 16]));
    for (table[0..l.count], 0..) |*p, pos| {
        const x = regs[l.values[pos]];
        const value = if (l.prefix[pos] == 0)
            Value.number(x)
        else
            prefixed(vm, l.prefix[pos], x) orelse {
                // The row and all its strings remain private until the collection write.
                vm.heap.top = top;
                return false;
            };
        p.* = .{ .key = l.keys[pos], .flags = 0, .value = value };
    }
    if (map) {
        const set = builtins.table[builtins.nativeId("Map.prototype.set")].f;
        _ = set(vm, dst, &.{ Value.number(regs[key]), row }) catch unreachable;
    } else {
        vm.heap.rawMut(Value, o.a)[o.b] = row;
        o.b += 1;
        // Rows stay live through this loop. Allow one extra collection window for them,
        // even if a later loop discards the whole array and starts another.
        if (vm.collect_after < 2 * vm_mod.Vm.collection_window)
            vm.collect_after += vm.heap.top - top;
    }
    return true;
}

// Match the single allocation in ops.concatInt. Other numbers need ordinary conversion.
fn prefixed(vm: *vm_mod.Vm, prefix: u32, x: f64) ?Value {
    if (!(@abs(x) <= 9007199254740992.0) or @trunc(x) != x) return null;
    if (x >= 0 and x < 4294967296.0) return prefixedSmall(vm, prefix, @intFromFloat(x));
    const text = vm.heap.narrow(prefix);
    var buf: [40]u8 = undefined;
    const digits = @import("number.zig").toString(x, &buf);
    assert(digits.len <= 17);
    assert(text.len <= (1 << 30) - 32);
    const at = vm.heap.stringBuffer(@intCast(text.len + digits.len), false) catch return null;
    const out = vm.heap.narrowMut(at);
    @memcpy(out[0..text.len], text);
    @memcpy(out[text.len..], digits);
    return Value.string(at);
}

/// `prefixed` for an integer below 2^32, which includes -0: writes its digits into the string
/// in place, two at a time, and copies a short prefix without a call.
fn prefixedSmall(vm: *vm_mod.Vm, prefix: u32, x: u32) ?Value {
    var digits: u32 = 1;
    var rest = x;
    while (rest >= 10) : (rest /= 10) digits += 1;
    assert(digits <= 10);
    const text = vm.heap.narrow(prefix);
    assert(text.len <= (1 << 30) - 32);
    const len: u32 = @intCast(text.len);
    const at = vm.heap.stringBuffer(len + digits, false) catch return null;
    const out = vm.heap.narrowMut(at);
    assert(out.len == len + digits);
    // Unchecked: the writes below stay within `out`, whose length the assertion fixed.
    @setRuntimeSafety(false);
    if (len <= 16) {
        for (out[0..len], text) |*o, c| o.* = c;
    } else @memcpy(out[0..len], text);
    var m = x;
    var p = len + digits;
    while (m >= 100) : (m /= 100) {
        p -= 2;
        out[p] = @intCast('0' + m % 100 / 10);
        out[p + 1] = @intCast('0' + m % 10);
    }
    if (m >= 10) {
        out[p - 2] = @intCast('0' + m / 10);
        out[p - 1] = @intCast('0' + m % 10);
        p -= 2;
    } else {
        out[p - 1] = @intCast('0' + m);
        p -= 1;
    }
    assert(p == len);
    return Value.string(at);
}

/// Ordinary dispatch builds the last literal before any loop exit or fuel stop. Earlier
/// iterations only use its scalar fields or compare its fresh identity with an older value.
fn reserveLast(loop: *Loop, n: u32, regs: *[256]f64, fuel: u64) bool {
    const test_op = &loop.code[0];
    const index = test_op.a;
    const inc = loop.code[n - 1];
    if (test_op.op != .lt or index >= first_temp) return false;
    if (inc.op != .inc or inc.dst != index or inc.a != index) return false;
    for (loop.code[1 .. n - 1]) |i| {
        if (i.dst == index or i.dst == test_op.b) return false;
    }
    const start = regs[index];
    const end = regs[test_op.b];
    if (!(start >= 0 and start < end and end <= 2147483647)) return false;
    if (@trunc(start) != start or @trunc(end) != end) return false;
    const count = @min(@as(u64, @intFromFloat(end - start)), fuel / loop.cost);
    if (count < 2) return false;
    test_op.b = first_field;
    regs[first_field] = start + @as(f64, @floatFromInt(count - 1));
    return true;
}

/// Fuse a counted reduction when the induction variable alone selects each input. A whole
/// slice can borrow the view: no operation in this block calls JS, allocates or mutates it.
fn reduce(vm: *vm_mod.Vm, loop: *const Loop, n: u32, regs: *[256]f64, locals: [*]Value) bool {
    if (n == 3 and loop.projection != null) {
        const p = &loop.projection.?;
        const test_op, const fold, const step = loop.code[0..3].*;
        if (p.period != null or p.count != 1 or p.index != test_op.a) return false;
        if (fold.op != .add or fold.a != fold.dst or fold.b != first_field) return false;
        if (fold.dst >= first_temp or fold.dst == p.index or fold.dst == test_op.b) return false;
        if (step.a != p.index or step.dst != p.index) return false;
        const forward = step.op == .inc and test_op.op == .lt;
        if (!forward and !(step.op == .dec and test_op.op == .ge)) return false;
        var index = regs[p.index];
        if (@trunc(index) != index) return false;
        const end = regs[test_op.b];
        var sum = regs[fold.dst];
        const len: f64 = @floatFromInt(p.items.len);
        while (vm.fuel >= loop.cost and index >= 0 and index < len) {
            if (!(if (forward) index < end else index >= end)) break;
            if (!p.load(vm, p.items[@intFromFloat(index)], regs)) break;
            sum += regs[first_field];
            index += if (forward) @as(f64, 1) else -1;
            vm.fuel -= loop.cost;
        }
        locals[p.index] = Value.number(index);
        locals[fold.dst] = Value.number(sum);
        return true;
    }
    if (n < 4) return false;
    const fuel = &vm.fuel;
    const test_op = loop.code[0];
    const load, const fold, const inc = loop.code[n - 3 ..][0..3].*;
    const index = test_op.a;
    if (test_op.op != .lt or index >= first_temp) return false;
    if (inc.a != index or inc.dst != index) return false;
    if (fold.op != .add or fold.a != fold.dst or fold.b != load.dst) return false;
    if (fold.dst >= first_temp or fold.dst == index or fold.dst == test_op.b) return false;
    if (load.dst < first_temp) return false;
    if (loop.projection == null and (n != 4 or load.a != index)) return false;
    const start = regs[index];
    const end = regs[test_op.b];
    if (!(start >= 0 and start < end and end <= 2147483647)) return false;
    if (@trunc(start) != start or @trunc(end) != end) return false;
    const lo: u32 = @intFromFloat(start);
    const hi: u32 = @intFromFloat(end);
    if (inc.op != .inc) {
        if (inc.op != .add or inc.b == index or inc.b == fold.dst) return false;
        if (load.op != .get_elem or loop.view == null or loop.view.? != .bytes) return false;
        const bytes = loop.view.?.bytes;
        const stride = regs[inc.b];
        if (hi > bytes.len or !(stride >= 1 and stride <= 2147483647)) return false;
        if (@trunc(stride) != stride) return false;
        // Preserve the overshoot and round each addition even for sparse reads.
        var pos = lo;
        var total = regs[fold.dst];
        while (pos < hi and fuel.* >= loop.cost) : (pos += @intFromFloat(stride)) {
            total += @floatFromInt(bytes[pos]);
            fuel.* -= loop.cost;
        }
        if (pos == lo) return true;
        locals[index] = Value.number(@floatFromInt(pos));
        locals[fold.dst] = Value.number(total);
        return true;
    }
    const count: u32 = @intCast(@min(hi - lo, fuel.* / loop.cost));
    if (count == 0) return true;
    var stop = lo + count;
    var sum = regs[fold.dst];
    if (loop.projection) |*p| {
        if (p.index != index) return false;
        const width = if (p.period) |slot| blk: {
            if (slot == index or slot == fold.dst) return false;
            const period = regs[slot];
            if (!(period >= 1 and period <= 32 and period == @trunc(period))) return false;
            break :blk @as(u32, @intFromFloat(period));
        } else stop;
        if (width > p.items.len) return false;
        const expr = loop.code[1 .. n - 2];
        for (expr) |i| {
            if (i.dst < first_field or i.a < first_field or i.b < first_field) return false;
        }
        // No call or store can change a data property during this reduction. Cache the
        // projection, not the sum: additions must still round in iteration order.
        var table: [32]f64 = undefined;
        const first = if (p.period != null) 0 else lo;
        for (p.items[first..width], first..) |item, pos| {
            if (!p.load(vm, item, regs)) {
                if (p.period != null or pos == lo) return true;
                stop = @intCast(pos);
                break;
            }
            Projection.evaluate(expr, regs);
            if (p.period != null) table[pos] = regs[load.dst] else sum += regs[load.dst];
        }
        if (p.period != null) {
            var at = lo % width;
            for (lo..stop) |_| {
                sum += table[at];
                at += 1;
                if (at == width) at = 0;
            }
        }
    } else if (load.op == .get_elem) {
        switch (loop.view.?) {
            .bytes => |bytes| {
                if (stop > bytes.len) return false;
                sum = sumBytes(bytes[lo..stop], sum);
            },
            .items => |items| {
                if (stop > items.len) return false;
                // A hole, accessor or coercion belongs to the original loop test.
                for (items[lo..stop], lo..) |item, pos| {
                    if (!item.isNumber()) {
                        stop = @intCast(pos);
                        break;
                    }
                    sum += item.asNumber();
                }
            },
        }
    } else {
        if (load.op != .band or load.b == index or load.b == fold.dst) return false;
        const mask = @import("number.zig").toUint32(regs[load.b]);
        for (lo..stop) |i| sum += @floatFromInt(@as(u32, @intCast(i)) & mask);
    }
    assert(stop <= hi);
    assert(count <= fuel.* / loop.cost);
    locals[fold.dst] = Value.number(sum);
    locals[index] = Value.number(@floatFromInt(stop));
    fuel.* -= @as(u64, stop - lo) * loop.cost;
    return true;
}

fn sumBytes(bytes: []const u8, initial: f64) f64 {
    const width = std.simd.suggestVectorLength(u8) orelse 1;
    var sum = initial;
    var rest = bytes;
    // A 32-bit view contributes less than 2^40. Fractional or large sums still round
    // after each byte. Keep each lane below 256 * 255 before widening the reduction.
    if (width > 1 and @abs(initial) <= 0x1p52 and @trunc(initial) == initial) {
        assert(bytes.len <= 0xffffffff);
        while (rest.len >= width) {
            var lanes: @Vector(width, u16) = @splat(0);
            const blocks = @min(rest.len / width, 256);
            assert(blocks > 0);
            for (0..blocks) |_| {
                const chunk: @Vector(width, u8) = rest[0..width].*;
                lanes += chunk;
                rest = rest[width..];
            }
            sum += @floatFromInt(@reduce(.Add, @as(@Vector(width, u32), lanes)));
        }
    }
    for (rest) |v| sum += @floatFromInt(v);
    return sum;
}

/// Only the intrinsic getter can be hoisted. An own property, proxy or custom getter must
/// observe each lookup, including the final test after the last iteration.
pub fn viewLength(vm: *vm_mod.Vm, v: Value, key: Value) ?f64 {
    if (!key.isString() or !vm.heap.strIs(key.payload(), "length")) return null;
    var at = v.payload();
    for (0..3) |depth| {
        if (at == 0) return null;
        const o = vm.heap.obj(at);
        if (depth != 0 and o.class != .plain) return null;
        if (vm_mod.findOwn(vm, at, key.payload())) |i| {
            const p = vm_mod.props(vm, at)[i];
            if (p.flags & vm_mod.prop_accessor == 0) return null;
            const get = vm.obj(p.value).value;
            if (!get.isObject() or vm.obj(get).class != .native) return null;
            if (vm.obj(get).a != builtins.nativeId("TypedArray.prototype.get length")) return null;
            return @floatFromInt(typed.length(vm, v));
        }
        at = o.proto;
    }
    return null;
}

/// Only pure expressions can borrow loop inputs. Keep the original call's fuel and frame
/// limits even when it disappears.
const Leaf = struct {
    result: union(enum) { literal: f64, parameter: u16, fields: u32, sqrt, push, pop, insert, remove, factory: bc.Op, bound: struct { op: bc.Op, input: u8 } },
    depth: u32,
    method: bool,

    fn read(vm: *vm_mod.Vm, value: Value, depth: u32, method: bool) ?Leaf {
        if (method and value.isObject() and vm.obj(value).class == .native and
            vm.obj(value).a == builtins.nativeId("Math.sqrt"))
        {
            return .{ .depth = depth, .method = true, .result = .sqrt };
        }
        if (!value.isObject() or vm.obj(value).class != .closure) return null;
        const c = vm.heap.code(vm.obj(value).a);
        if (c.flags & ~(vm_mod.code_arrow | vm_mod.code_method | vm_mod.code_named) != 0) return null;
        if (vm.fp >= vm.frames.len) return null;
        const caller = vm.heap.code(vm.frame().code);
        const top = vm.frame().base + caller.nslots + caller.stack;
        if (top + c.nslots + c.stack + 16 >= vm.stack.len) return null;
        const b = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
        const op: bc.Op = @fromBackingInt(b[0]);
        var leaf = Leaf{ .depth = depth, .method = method, .result = undefined };
        if (b.len <= bc.size(op)) return null;
        // A factory returning a pure arithmetic closure cannot leak the box if its
        // only consumer is another call. Preserve both calls' polls and frame bounds.
        if (op == .box_slot and c.nparams == 1 and b.len >= 7 and bc.readU16(b, 1) == 0 and
            b[3] == @backingInt(bc.Op.make_closure) and b[6] == @backingInt(bc.Op.ret))
        {
            const child = vm.heap.code(vm.heap.raw(Value, c.consts)[bc.readU16(b, 4)].payload());
            if (child.nparams != 1 or child.ncaps != 1 or vm.heap.raw(u32, child.caps)[0] != 0) return null;
            if (child.flags & ~(vm_mod.code_arrow | vm_mod.code_named) != 0) return null;
            if (top + child.nslots + child.stack + 16 >= vm.stack.len) return null;
            const inner = vm.heap.raw(u8, child.code)[0..vm.heap.header(child.code).len];
            if (inner.len < 8 or inner[0] != @backingInt(bc.Op.get_cap) or inner[3] != @backingInt(bc.Op.get_loc)) return null;
            if (bc.readU16(inner, 4) != 0 or inner[7] != @backingInt(bc.Op.ret)) return null;
            const math: bc.Op = @fromBackingInt(inner[6]);
            switch (math) {
                .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => leaf.result = .{ .factory = math },
                else => return null,
            }
            return leaf;
        }
        if (b[bc.size(op)] != @backingInt(bc.Op.ret)) {
            if (op != .get_loc or c.nparams != 1 or b.len > limit) return null;
            leaf.result = .{ .fields = vm.obj(value).a };
            return leaf;
        }
        switch (op) {
            .push_i8 => leaf.result = .{ .literal = @floatFromInt(@as(i8, @bitCast(b[1]))) },
            .push_const => {
                const v = vm.heap.raw(Value, c.consts)[bc.readU16(b, 1)];
                if (!v.isNumber()) return null;
                leaf.result = .{ .literal = v.asNumber() };
            },
            .get_loc => {
                const slot = bc.readU16(b, 1);
                if (slot >= c.nparams) return null;
                leaf.result = .{ .parameter = slot };
            },
            else => return null,
        }
        return leaf;
    }
};

/// The receiver and its prototypes cannot change until the block exits. Accessors, proxies
/// and computed names must stay in ordinary dispatch.
fn methodValue(vm: *vm_mod.Vm, base: Value, key: Value) ?Value {
    if (!base.isObject()) return null;
    var at = base.payload();
    for (0..4) |_| {
        if (at == 0) return null;
        const link = vm.heap.obj(at);
        if (link.class != .plain and link.class != .generator) return null;
        if (link.bits != 0) return null;
        if (vm_mod.findOwn(vm, at, key.payload())) |i| {
            const p = vm_mod.props(vm, at)[i];
            if (p.flags & vm_mod.prop_accessor != 0) return null;
            return p.value;
        }
        at = vm.heap.obj(at).proto;
    }
    return null;
}

const Literal = struct {
    array: bool,
    closure: ?u32 = null,
    keys: [8]u32 = undefined,
    values: [8]u8 = undefined,
    prefix: [8]u32 = @splat(0),
    count: u8 = 0,
    slot: ?u16 = null,

    fn bind(l: *Literal, d: *Decoder) ?void {
        if (d.pc + 3 > d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.set_loc)) return null;
        const slot = bc.readU16(d.bytes, d.pc + 1);
        if (slot >= first_temp or !d.locals[slot].isObject()) return null;
        l.slot = slot;
        d.pc += 3;
    }

    fn read(l: *const Literal, d: *Decoder) ?void {
        if (d.pc + 3 > d.bytes.len) return null;
        const op: bc.Op = @fromBackingInt(d.bytes[d.pc]);
        const arg = bc.readU16(d.bytes, d.pc + 1);
        d.pc += 3;
        switch (op) {
            .call => {
                if (d.bytes[d.pc - 2] != 0) return null;
                d.pc -= 1;
                return d.inlineCapture(l.closure orelse return null);
            },
            .get_field => {
                if (l.array) return null;
                const key = d.consts[arg].payload();
                for (l.keys[0..l.count], 0..) |k, i| {
                    if (k == key) {
                        d.stack[d.sp] = l.values[i];
                        d.sp += 1;
                        return;
                    }
                }
                return null;
            },
            .push_i8 => {
                const i = d.bytes[d.pc - 2];
                if (!l.array or i >= l.count or d.bytes[d.pc - 1] != @backingInt(bc.Op.get_elem)) return null;
                d.stack[d.sp] = l.values[i];
                d.sp += 1;
            },
            .set_cap, .get_cap => {
                if (d.sp != 0 or d.vm.obj(ops.capBox(d.vm, arg)).value == .hole) return null;
                if (op == .set_cap) {
                    d.published = true;
                    return;
                }
                // No captured store may precede this comparison within an iteration.
                if (d.published or d.pc + 6 > d.bytes.len) return null;
                if (d.bytes[d.pc] != @backingInt(bc.Op.sne)) return null;
                if (d.bytes[d.pc + 1] != @backingInt(bc.Op.jump_false)) return null;
                d.pc += 6;
                d.loop.cost += 1;
            },
            else => return null,
        }
    }
};

const Decoder = struct {
    vm: *vm_mod.Vm,
    bytes: []const u8,
    locals: [*]Value,
    consts: [*]const Value,
    regs: *[256]f64,
    loop: *Loop,
    leaf: ?Leaf = null,
    literal: ?Literal = null,
    map_key: u8 = 0,
    published: bool = false,
    numeric_only: bool = true,
    exchanged: bool = false,
    next_reg: u16 = first_field + 1,
    strings: ?Value = null,
    scratch_array: ?Value = null,
    pushed: [8]u8 = undefined,
    height: u8 = 0,
    table_depth: ?u32 = null,
    string_depth: ?u32 = null,
    stack: [limit]u8 = undefined,
    sp: u32 = 0,
    n: u32 = 0,
    pc: u32 = 0,
    updating: ?struct { key: u16, register: u8 } = null,

    // A built-in array iterator holds its source and next index just below the item.
    // Use the register map even in a nested loop, where outer iterators occupy slots.
    fn rows(d: *Decoder) void {
        const vm = d.vm;
        const b = d.bytes;
        if (b.len < 11 or b[5] != @backingInt(bc.Op.set_loc)) return;
        if (b[b.len - 3] != @backingInt(bc.Op.set_loc)) return;
        const row = bc.readU16(b, 6);
        const f = vm.frame();
        assert(f.epoch == vm.collections);
        const start = vm.heap.region(f.cached_code).ptr + f.cached_code;
        const pc: u32 = @intCast(@intFromPtr(b.ptr) - @intFromPtr(start));
        const end = @import("registers.zig").window(start + f.cached_len, pc, f.cached_len);
        const source = d.locals[end - 2];
        const index = &d.locals[end - 1];
        if (!vm_mod.denseArray(vm, source) or !index.isNumber()) return;
        const x = index.asNumber();
        if (!(x >= 0 and x < @as(f64, @floatFromInt(vm.obj(source).b))) or x != @trunc(x)) return;
        var p: Projection = .{ .items = vm.elements(source), .index = 0 };
        d.pc = 8;
        d.rowExpression(&p, row) orelse return;
        if (d.n == 0 or d.sp != 1 or p.count == 0) return;
        const out = bc.readU16(b, d.pc + 1);
        if (row == out or out >= first_temp or !d.locals[out].isNumber()) return;
        d.loop.code[d.n - 1].dst = @intCast(out);
        const first: u32 = @intFromFloat(x);
        const count = @min(vm.fuel, p.items.len - first);
        var pos = first;
        // Only the back edge polls. A failed projection leaves the entire item to dispatch.
        for (p.items[first..][0..count]) |item| {
            if (!p.load(vm, item, d.regs)) break;
            Projection.evaluate(d.loop.code[0..d.n], d.regs);
            pos += 1;
        }
        if (pos == first) return;
        assert(pos <= p.items.len);
        vm.fuel -= pos - first;
        index.* = Value.number(@floatFromInt(pos));
        d.locals[row] = p.items[pos - 1];
        d.locals[out] = Value.number(d.regs[out]);
    }

    fn rowExpression(d: *Decoder, p: *Projection, row: u16) ?void {
        assert(d.pc == 8);
        assert(d.n == 0);
        const b = d.bytes[0 .. d.bytes.len - 3];
        const field = @backingInt(bc.Op.get_field);
        while (d.pc < b.len) {
            const op: bc.Op = @fromBackingInt(b[d.pc]);
            const dst: u8 = @intCast(first_temp + d.pc);
            d.pc += bc.size(op);
            if (d.pc > b.len) return null;
            switch (op) {
                .get_loc => {
                    const slot = bc.readU16(b, d.pc - 2);
                    if (slot != row) {
                        if (slot >= first_temp or !d.locals[slot].isNumber()) return null;
                        d.regs[slot] = d.locals[slot].asNumber();
                        d.stack[d.sp] = @intCast(slot);
                    } else {
                        if (d.pc + 3 > b.len or b[d.pc] != field) return null;
                        const key = d.consts[bc.readU16(b, d.pc + 1)];
                        d.pc += 3;
                        const length = d.pc + 3 <= b.len and b[d.pc] == field;
                        if (length) {
                            const name = d.consts[bc.readU16(b, d.pc + 1)];
                            if (!name.isString()) return null;
                            if (!d.vm.heap.strIs(name.payload(), "length")) return null;
                            d.pc += 3;
                        }
                        d.stack[d.sp] = p.field(key.payload(), length) orelse return null;
                    }
                },
                .add, .sub, .mul, .div => {
                    if (d.sp < 2) return null;
                    d.sp -= 2;
                    d.loop.code[d.n] = .{
                        .op = op,
                        .a = d.stack[d.sp],
                        .b = d.stack[d.sp + 1],
                        .dst = dst,
                    };
                    d.n += 1;
                    d.stack[d.sp] = dst;
                },
                else => return null,
            }
            d.sp += 1;
        }
    }

    // Alias by address, not by receiver slot. No allocation or JS call can move the
    // field before we flush it, even when two locals name the same object.
    fn dataField(d: *Decoder, v: Value) ?u8 {
        const dup = d.bytes[d.pc] == @backingInt(bc.Op.dup);
        if (dup) {
            if (d.updating != null or d.sp != 0 or d.leaf != null) return null;
            d.pc += 1;
        }
        if (d.pc + 3 > d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.get_field)) return null;
        const o = d.vm.obj(v);
        if (o.class != .plain or o.lock != 0 or o.bits != 0) return null;
        const key = d.consts[bc.readU16(d.bytes, d.pc + 1)].payload();
        const pos = vm_mod.findOwn(d.vm, v.payload(), key) orelse return null;
        const p = &vm_mod.propsMut(d.vm, v.payload())[pos];
        if (p.flags != 0 or !p.value.isNumber()) return null;
        const l = d.loop;
        var i: u8 = 0;
        while (i < l.field_count and l.fields[i] != &p.value) i += 1;
        if (i == l.fields.len) return null;
        if (i == l.field_count) {
            l.fields[i] = &p.value;
            l.field_count += 1;
            d.regs[first_field + i] = p.value.asNumber();
        }
        if (dup) d.updating = .{ .key = bc.readU16(d.bytes, d.pc + 1), .register = first_field + i };
        d.pc += 3;
        return first_field + i;
    }

    // A balanced sequence never exposes its intermediate array length or elements.
    // Resolve both methods before entering the block and require spare capacity.
    fn collectionMethod(d: *Decoder, v: Value) ?void {
        if (d.leaf != null or d.n == 0 or d.pc + 3 > d.bytes.len) return null;
        const o = d.vm.obj(v);
        const map = o.class == .map;
        if (map) {
            if (o.a == 0 or o.proto != d.vm.realm.map) return null;
        } else if (!vm_mod.denseArray(d.vm, v) or o.proto != d.vm.realm.array) return null;
        if (o.lock != 0 or o.count != 0) return null;
        if (d.scratch_array != null and d.scratch_array != v) return null;
        const key = d.consts[bc.readU16(d.bytes, d.pc + 1)].payload();
        const i = vm_mod.findOwn(d.vm, o.proto, key) orelse return null;
        const p = vm_mod.props(d.vm, o.proto)[i];
        if (p.flags & vm_mod.prop_accessor != 0 or !p.value.isObject()) return null;
        const method = d.vm.obj(p.value);
        if (method.class != .native) return null;
        d.scratch_array = v;
        d.leaf = .{ .method = true, .depth = d.sp, .result = switch (method.a) {
            builtins.nativeId("Array.prototype.push") => if (!map and d.loop.output == null and
                vm_mod.plainAppend(d.vm)) .push else return null,
            builtins.nativeId("Array.prototype.pop") => if (!map) .pop else return null,
            builtins.nativeId("Map.prototype.set") => if (map and d.loop.output == null) .insert else return null,
            builtins.nativeId("Map.prototype.delete") => if (map and d.loop.output == v) .remove else return null,
            else => return null,
        } };
        d.pc += 3;
    }

    fn load(d: *Decoder, op: bc.Op, arg: u32, temp: u8) ?void {
        const slot = if (op == .get_loc or op == .get_cap) bc.readU16(d.bytes, arg) else 0;
        if (slot >= first_temp) return null;
        if (d.literal) |*l| {
            if (op == .get_loc and l.slot == slot) return l.read(d);
        }
        const v = switch (op) {
            .get_loc => d.locals[slot],
            .get_cap => d.vm.obj(ops.capBox(d.vm, slot)).value,
            .get_global => blk: {
                if (d.vm.realm.lexical != 0) return null;
                const global = d.vm.realm.global;
                const key = d.consts[bc.readU16(d.bytes, arg)].payload();
                const i = vm_mod.findOwn(d.vm, global, key) orelse return null;
                const p = vm_mod.props(d.vm, global)[i];
                if (p.flags & vm_mod.prop_accessor != 0) return null;
                break :blk p.value;
            },
            .push_const => d.consts[bc.readU16(d.bytes, arg)],
            else => Value.number(@floatFromInt(@as(i8, @bitCast(d.bytes[arg])))),
        };
        var r = temp;
        if (op == .push_const and v.isString() and d.literal != null and d.leaf != null) {
            return d.prefixField(v.payload());
        }
        // Non-numeric metadata may accompany a yield if the receiver never reads it.
        if (op == .push_const and v.isString() and d.literal != null and d.sp == 0 and
            d.pc < d.bytes.len and d.bytes[d.pc] == @backingInt(bc.Op.init_field))
        {
            d.stack[0] = 255;
            d.sp = 1;
            return;
        }
        if (op == .get_global and (!v.isObject() or d.pc >= d.bytes.len or
            d.bytes[d.pc] != @backingInt(bc.Op.get_method))) return null;
        if (op == .get_loc and v.isObject() and d.pc < d.bytes.len and d.bytes[d.pc] == @backingInt(bc.Op.get_method) and
            (d.vm.obj(v).class == .array or d.vm.obj(v).class == .map)) return d.collectionMethod(v);
        if (op == .get_cap or !v.isNumber()) {
            if (d.loop.virtual) return null;
            d.numeric_only = false;
        }
        if (v.isNumber()) {
            if (op == .get_loc) r = @intCast(slot);
            d.regs[r] = v.asNumber();
        } else if (v.isObject() and d.vm.obj(v).class == .array) {
            if (d.pc + 3 > d.bytes.len) return null;
            if (d.height != 0 or d.loop.output != null) return null;
            if (d.bytes[d.pc] == @backingInt(bc.Op.get_field)) {
                const key = d.consts[bc.readU16(d.bytes, d.pc + 1)];
                if (!key.isString() or !d.vm.heap.strIs(key.payload(), "length")) return null;
                d.regs[temp] = @floatFromInt(d.vm.obj(v).b);
                d.pc += 3;
            } else if (d.leaf != null) {
                return d.project(v);
            } else if (d.pc + 7 <= d.bytes.len and d.bytes[d.pc] == @backingInt(bc.Op.get_loc) and
                d.bytes[d.pc + 3] == @backingInt(bc.Op.get_elem) and d.bytes[d.pc + 4] == @backingInt(bc.Op.get_field))
            {
                const index = bc.readU16(d.bytes, d.pc + 1);
                if (d.n != 1 or d.loop.projection != null or d.loop.view != null) return null;
                if (index >= first_temp or !d.locals[index].isNumber()) return null;
                const key = d.consts[bc.readU16(d.bytes, d.pc + 5)];
                d.regs[index] = d.locals[index].asNumber();
                d.loop.projection = .{ .items = d.vm.elements(v), .index = @intCast(index) };
                r = d.loop.projection.?.field(key.payload(), false) orelse return null;
                d.pc += 7;
            } else if (d.bytes[d.pc] == @backingInt(bc.Op.get_loc) and
                d.pc + 3 < d.bytes.len and d.bytes[d.pc + 3] == @backingInt(bc.Op.get_elem))
            {
                d.view(v, temp) orelse return null;
            } else return d.stringTable(v);
        } else if (typed.isTyped(d.vm, v)) {
            d.view(v, temp) orelse return null;
        } else if (v.isObject() and d.pc < d.bytes.len and
            (d.bytes[d.pc] == @backingInt(bc.Op.dup) or d.bytes[d.pc] == @backingInt(bc.Op.get_field)))
        {
            r = d.dataField(v) orelse return null;
        } else {
            if (d.leaf != null or d.n == 0 or d.pc >= d.bytes.len) return null;
            const method = d.bytes[d.pc] == @backingInt(bc.Op.get_method);
            var callee = v;
            if (method) {
                if (d.pc + 3 > d.bytes.len) return null;
                const key = d.consts[bc.readU16(d.bytes, d.pc + 1)];
                callee = methodValue(d.vm, v, key) orelse return null;
                d.pc += 3;
            }
            d.leaf = Leaf.read(d.vm, callee, d.sp, method) orelse return null;
            return;
        }
        d.stack[d.sp] = r;
        d.sp += 1;
    }

    // A record field may concatenate a literal prefix and a numeric local. Keep the
    // destination private until appendRecord can allocate every field in source order.
    fn prefixField(d: *Decoder, prefix: u32) ?void {
        const l = &d.literal.?;
        assert(d.leaf != null);
        assert(l.count <= l.keys.len);
        if (d.vm.heap.inject_hold or d.vm.realm.converted != 0) return null;
        if (d.sp != 0 or l.count == l.keys.len or d.loop.virtual) return null;
        if (d.vm.heap.strWide(prefix) or d.vm.heap.strLen(prefix) > (1 << 30) - 32) return null;
        const tail = d.bytes[d.pc..];
        if (tail.len < 7 or tail[0] != @backingInt(bc.Op.get_loc)) return null;
        if (tail[3] != @backingInt(bc.Op.add)) return null;
        if (tail[4] != @backingInt(bc.Op.init_field)) return null;
        const slot = bc.readU16(tail, 1);
        if (slot >= first_temp or !d.locals[slot].isNumber()) return null;
        d.regs[slot] = d.locals[slot].asNumber();
        l.prefix[l.count] = prefix;
        d.stack[0] = @intCast(slot);
        d.sp = 1;
        d.pc += 4;
    }

    // A dense immutable input can supply UTF-16 lengths directly. Bail out on holes,
    // non-strings and large inputs before converting any element access to a length.
    fn stringTable(d: *Decoder, array: Value) ?void {
        if (d.n == 0 or d.table_depth != null or d.loop.view != null) return null;
        if (d.loop.projection != null or d.vm.heap.inject != 0 or d.vm.gc_retry) return null;
        if (d.strings) |prior| {
            if (array != prior) return null;
        } else {
            const n = d.vm.obj(array).b;
            if (n == 0 or n > d.loop.lengths.len or n > d.vm.obj(array).c) return null;
            for (d.vm.elements(array), 0..) |item, i| {
                if (!item.isString()) return null;
                const len = d.vm.heap.strLen(item.payload());
                if (len > (d.vm.heap.limit -| d.vm.heap.top -| 32) / 4) return null;
                d.loop.lengths[i] = len;
            }
            d.strings = array;
        }
        d.table_depth = d.sp;
    }

    fn stringIndex(d: *Decoder) ?void {
        const depth = d.table_depth orelse return null;
        if (d.sp != depth + 1 or d.n < 2 or d.pc + 3 > d.bytes.len) return null;
        const mask = &d.loop.code[d.n - 1];
        if (mask.op != .band or mask.dst != d.stack[depth] or mask.b < first_temp) return null;
        // The mask must come from a constant rather than an intermediate result.
        for (d.loop.code[1 .. d.n - 1]) |i| if (i.dst == mask.b) return null;
        const m = @import("number.zig").toUint32(d.regs[mask.b]);
        if (m >= d.vm.obj(d.strings.?).b) return null;
        mask.op = .get_elem;
        mask.b = @intCast(m);
        d.table_depth = null;
        if (d.string_depth) |first| {
            if (depth != first + 1 or d.bytes[d.pc] != @backingInt(bc.Op.add)) return null;
            if (d.pc + 4 > d.bytes.len or d.n >= limit) return null;
            const dst: u8 = @intCast(first_temp + d.pc);
            d.loop.code[d.n] = .{ .op = .add, .a = d.stack[first], .b = mask.dst, .dst = dst };
            d.n += 1;
            d.pc += 1;
            d.sp -= 1;
            d.stack[first] = dst;
            d.string_depth = null;
        } else if (d.bytes[d.pc] != @backingInt(bc.Op.get_field)) {
            d.string_depth = depth;
            return;
        }
        if (d.bytes[d.pc] != @backingInt(bc.Op.get_field)) return null;
        const key = d.consts[bc.readU16(d.bytes, d.pc + 1)];
        if (!key.isString() or !d.vm.heap.strIs(key.payload(), "length")) return null;
        d.pc += 3;
    }

    fn literalOp(d: *Decoder, op: bc.Op, arg: u32) ?void {
        if (d.exchanged or d.n == 0 or !d.numeric_only or d.vm.heap.inject != 0 or d.vm.gc_retry) return null;
        if (d.loop.output != null or d.height != 0) return null;
        if (op == .make_object and d.leaf != null) {
            const leaf = d.leaf.?;
            if (leaf.depth != 0 or d.literal != null or d.loop.virtual) return null;
            if (leaf.result == .insert and d.sp == 1) {
                d.map_key = d.stack[0];
                d.sp = 0;
            } else if (leaf.result != .push or d.sp != 0) return null;
            d.literal = .{ .array = false };
            return;
        }
        if (op == .init_field) {
            const l = &(d.literal orelse return null);
            if (l.slot != null or d.sp != 1 or l.count >= l.keys.len) return null;
            d.literal.?.keys[l.count] = d.consts[bc.readU16(d.bytes, arg)].payload();
            d.literal.?.values[l.count] = d.stack[0];
            d.literal.?.count += 1;
            d.sp = 0;
            if (d.pc < d.bytes.len and d.bytes[d.pc] == @backingInt(bc.Op.set_loc)) {
                for (d.literal.?.values[0..d.literal.?.count]) |r| if (r == 255) return null;
                return d.literal.?.bind(d);
            }
            return;
        }
        if (d.literal != null) return null;
        d.loop.virtual = true;
        d.literal = .{ .array = op == .make_array };
        if (op == .make_closure) {
            if (d.sp != 0 or d.loop.boxed == null) return null;
            d.literal.?.closure = d.consts[bc.readU16(d.bytes, arg)].payload();
            if (d.vm.heap.code(d.literal.?.closure.?).ncaps != 1) return null;
        } else if (op == .make_array) {
            const count = bc.readU16(d.bytes, arg);
            if (count > 8 or count != d.sp) return null;
            @memcpy(d.literal.?.values[0..count], d.stack[0..count]);
            d.literal.?.count = @intCast(count);
            d.sp = 0;
        } else {
            if (d.sp != 0) return null;
            if (d.bytes[arg] != 0) return;
        }
        return d.literal.?.bind(d);
    }

    // A yield and its matching next can form one numeric block. The caller must overwrite
    // both temporary bindings before reading them. reserveLast leaves one complete exchange
    // to dispatch, which materializes both objects before a pause or an exit.
    fn exchange(d: *Decoder) ?void {
        const vm = d.vm;
        const frame = vm.frame();
        if (vm.fp < 2 or frame.flags != vm_mod.flag_generator or frame.handlers != vm.nh) return null;
        const l = d.literal orelse return null;
        if (l.slot != null or l.array or l.closure != null or d.sp != 0 or d.loop.boxed != null) return null;
        const gen = Value.object(frame.derived);
        const act = vm.obj(gen).value;
        if (!act.isObject() or vm.realm.converted != 0) return null;
        const saved = vm.heap.raw(u32, vm.obj(act).b);
        const slots = vm.heap.code(frame.code).nslots;
        if (saved[1] != slots or saved[2] != 0 or frame.base + slots + 64 >= vm.stack.len) return null;
        const caller = &vm.frames[vm.fp - 2];
        if (caller.epoch != vm.collections) return null;
        const b = vm.heap.region(caller.cached_code)[caller.cached_code..][0..caller.cached_len];
        const keys = vm.heap.raw(Value, caller.cached_consts - 16);
        const start = caller.pc;
        const end = caller.base + vm.heap.code(caller.code).nslots;
        if (b[start] == @backingInt(bc.Op.iter_next)) {
            if (frame.base != end + 1 or frame.ret_sp != frame.base) return null;
            const record = vm.stack[end];
            if (!@import("protocol.zig").isUser(vm, record) or vm.obj(record).value != gen) return null;
            if (d.pc >= d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.pop)) return null;
            d.pc += 1;
            const at = start + bc.size(.iter_next);
            if (b[at] != @backingInt(bc.Op.set_loc)) return null;
            const row = bc.readU16(b, at + 1);
            _ = d.feedback(b, keys, caller, row, at + 3) orelse return null;
            d.exchanged = true;
            d.literal = null;
            return;
        }
        if (end != frame.base) return null;
        if (start + 14 > b.len or b[start] != @backingInt(bc.Op.set_loc)) return null;
        const result = bc.readU16(b, start + 1);
        if (b[start + 3] != @backingInt(bc.Op.get_loc) or bc.readU16(b, start + 4) != result) return null;
        if (b[start + 6] != @backingInt(bc.Op.get_field) or b[start + 9] != @backingInt(bc.Op.jump_false)) return null;
        if (!vm.heap.strEql(keys[bc.readU16(b, start + 7)].payload(), vm.realm.result_done)) return null;
        const resume_pc: u32 = @intCast(@as(i64, start) + 14 + bc.readI32(b, start + 10));
        d.loop.cost += 1;
        const r = d.feedback(b, keys, caller, result, resume_pc) orelse return null;
        if (d.pc + 3 > d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.set_loc)) return null;
        const dest = bc.readU16(d.bytes, d.pc + 1);
        if (dest >= first_temp or !d.locals[dest].isNumber() or d.n == limit) return null;
        d.pc += 3;
        d.loop.code[d.n] = .{ .op = .set_loc, .a = r, .b = r, .dst = @intCast(dest) };
        d.n += 1;
        d.exchanged = true;
        d.literal = null;
    }

    fn feedback(d: *Decoder, b: []const u8, keys: []const Value, caller: *vm_mod.Frame, result: u16, start: u32) ?u8 {
        var pc = start;
        var send: ?u16 = null;
        var arg: u8 = undefined;
        const vm = d.vm;
        const l = &d.literal.?;
        const iter = b[caller.pc] == @backingInt(bc.Op.iter_next);
        for (0..limit) |_| {
            if (pc >= b.len or d.n >= limit or d.sp >= limit or d.next_reg >= 255) return null;
            const op: bc.Op = @fromBackingInt(b[pc]);
            const at = pc + 1;
            pc += bc.size(op);
            const tmp: u8 = @intCast(d.next_reg);
            switch (op) {
                .jump => {
                    pc = @intCast(@as(i64, pc) + bc.readI32(b, at));
                    d.loop.cost += 1;
                    if (iter) {
                        if (pc != caller.pc or d.sp != 0 or send == null) return null;
                        return arg;
                    }
                },
                .push_true => {
                    if (pc >= b.len or b[pc] != @backingInt(bc.Op.jump_false)) return null;
                    pc += bc.size(.jump_false);
                    d.loop.cost += 1;
                },
                .get_loc => {
                    const slot = bc.readU16(b, at);
                    if (iter and slot != result) {
                        const out = &vm.stack[caller.base + slot];
                        if (!out.isNumber() or d.loop.accumulator != null or send != null) return null;
                        d.loop.accumulator = out;
                        d.regs[255] = out.asNumber();
                        d.stack[d.sp] = 255;
                        d.sp += 1;
                        continue;
                    }
                    if (slot != result) {
                        if (slot == send or d.sp != 0 or pc + 8 != caller.pc) return null;
                        if (b[pc] != @backingInt(bc.Op.get_method) or b[pc + 3] != @backingInt(bc.Op.get_loc)) return null;
                        if (bc.readU16(b, pc + 4) != send or b[pc + 6] != @backingInt(bc.Op.call_method) or b[pc + 7] != 1) return null;
                        const receiver = vm.stack[caller.base + slot];
                        if (receiver != Value.object(vm.frame().derived)) return null;
                        const method = methodValue(vm, receiver, keys[bc.readU16(b, pc + 1)]) orelse return null;
                        if (!method.isObject() or vm.obj(method).class != .native or vm.obj(method).a != @backingInt(builtins.Special.gen_next)) return null;
                        d.loop.cost += 1;
                        return arg;
                    }
                    if (!iter) {
                        if (b[pc] != @backingInt(bc.Op.get_field)) return null;
                        if (!vm.heap.strEql(keys[bc.readU16(b, pc + 1)].payload(), vm.realm.result_value)) return null;
                        pc += 3;
                    }
                    if (pc + 3 > b.len or b[pc] != @backingInt(bc.Op.get_field)) return null;
                    const key = keys[bc.readU16(b, pc + 1)].payload();
                    for (l.keys[0..l.count], 0..) |k, i| {
                        if (!vm.heap.strEql(key, k)) continue;
                        if (l.values[i] == 255) return null;
                        d.stack[d.sp] = l.values[i];
                        break;
                    } else return null;
                    d.sp += 1;
                    pc += 3;
                },
                .push_i8 => {
                    d.regs[tmp] = @floatFromInt(@as(i8, @bitCast(b[at])));
                    d.stack[d.sp] = tmp;
                    d.sp += 1;
                    d.next_reg += 1;
                },
                .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => {
                    if (d.sp < 2) return null;
                    d.sp -= 1;
                    d.loop.code[d.n] = .{ .op = op, .a = d.stack[d.sp - 1], .b = d.stack[d.sp], .dst = tmp };
                    d.n += 1;
                    d.stack[d.sp - 1] = tmp;
                    d.next_reg += 1;
                },
                .set_loc => {
                    if (d.sp != 1 or send != null) return null;
                    send = bc.readU16(b, at);
                    if (send == result) return null;
                    arg = d.stack[0];
                    if (iter) {
                        if (d.loop.accumulator != &vm.stack[caller.base + send.?]) return null;
                        d.loop.code[d.n] = .{ .op = .set_loc, .a = arg, .b = arg, .dst = 255 };
                        d.n += 1;
                    }
                    d.sp = 0;
                },
                else => return null,
            }
        }
        return null;
    }

    // A leaf that reads just the per-iteration binding needs neither a frame nor an
    // environment until it escapes. Other captures, stores and calls require dispatch.
    fn inlineCapture(d: *Decoder, at: u32) ?void {
        const c = d.vm.heap.code(at);
        if (c.flags & ~(vm_mod.code_arrow | vm_mod.code_named) != 0 or c.ncaps != 1) return null;
        const index = d.loop.boxed orelse return null;
        if (d.vm.heap.raw(u32, c.caps)[0] != @as(u32, index) * 2) return null;
        const caller = d.vm.heap.code(d.vm.frame().code);
        const top = d.vm.frame().base + caller.nslots + caller.stack;
        if (d.vm.fp >= d.vm.frames.len or top + c.nslots + c.stack + 16 >= d.vm.stack.len) return null;
        const b = d.vm.heap.raw(u8, c.code)[0..d.vm.heap.header(c.code).len];
        const depth = d.sp;
        var pc: u32 = 0;
        while (pc < b.len and pc < limit) {
            const op: bc.Op = @fromBackingInt(b[pc]);
            if (d.sp == limit or d.n == limit or d.next_reg >= 256) return null;
            const r: u8 = @intCast(d.next_reg);
            switch (op) {
                .get_cap => d.stack[d.sp] = index,
                .push_i8 => {
                    d.regs[r] = @floatFromInt(@as(i8, @bitCast(b[pc + 1])));
                    d.stack[d.sp] = r;
                    d.next_reg += 1;
                },
                .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => {
                    if (d.sp < depth + 2) return null;
                    d.sp -= 2;
                    d.loop.code[d.n] = .{ .op = op, .a = d.stack[d.sp], .b = d.stack[d.sp + 1], .dst = r };
                    d.n += 1;
                    d.stack[d.sp] = r;
                    d.next_reg += 1;
                },
                .ret => {
                    if (d.sp != depth + 1) return null;
                    d.loop.cost += 1;
                    return;
                },
                else => return null,
            }
            d.sp += 1;
            pc += bc.size(op);
        }
        return null;
    }

    fn box(d: *Decoder, op: bc.Op, slot: u16) ?void {
        if (slot >= first_temp or !d.locals[slot].isObject()) return null;
        if (d.n == 0) {
            if (op != .get_box or d.sp != 0 or d.loop.boxed != null) return null;
            const value = d.vm.obj(d.locals[slot]).value;
            if (!value.isNumber()) return null;
            d.loop.boxed = @intCast(slot);
            d.regs[slot] = value.asNumber();
            d.stack[0] = @intCast(slot);
            d.sp = 1;
            return;
        }
        if (d.loop.boxed != @as(u8, @intCast(slot)) or op != .copy_box or d.sp != 0) return null;
        if (d.pc + 7 != d.bytes.len or !d.loop.virtual) return null;
        const tail = d.bytes[d.pc..];
        if (tail[0] != @backingInt(bc.Op.get_box) or bc.readU16(tail, 1) != slot) return null;
        if (tail[3] != @backingInt(bc.Op.inc)) return null;
        if (tail[4] != @backingInt(bc.Op.set_box) or bc.readU16(tail, 5) != slot) return null;
        const r: u8 = @intCast(slot);
        d.loop.code[d.n] = .{ .op = .inc, .a = r, .b = r, .dst = r };
        d.n += 1;
        d.pc += 7;
    }

    // Inline a pure arithmetic expression over one array element. The guard reads all
    // fields before the first arithmetic instruction, so the array index must still be live.
    fn project(d: *Decoder, array: Value) ?void {
        const leaf = d.leaf orelse return null;
        if (leaf.result != .fields or d.n != 1 or d.sp != leaf.depth) return null;
        if (d.loop.projection != null or d.loop.view != null or d.pc + 6 > d.bytes.len) return null;
        const pair = d.bytes[d.pc] == @backingInt(bc.Op.reg_pair);
        if (!pair and d.bytes[d.pc] != @backingInt(bc.Op.get_loc)) return null;
        const index = bc.readU16(d.bytes, d.pc + 1);
        if (index >= first_temp or !d.locals[index].isNumber()) return null;
        var period: ?u8 = null;
        if (pair) {
            if (d.pc + 10 > d.bytes.len or d.bytes[d.pc + 6] != @backingInt(bc.Op.mod)) return null;
            const slot = bc.readU16(d.bytes, d.pc + 4);
            if (slot >= first_temp or !d.locals[slot].isNumber()) return null;
            period = @intCast(slot);
            d.regs[slot] = d.locals[slot].asNumber();
            d.pc += 4;
        }
        if (d.bytes[d.pc + 3] != @backingInt(bc.Op.get_elem)) return null;
        const call_op: bc.Op = if (leaf.method) .call_method else .call;
        if (d.bytes[d.pc + 4] != @backingInt(call_op) or d.bytes[d.pc + 5] != 1) return null;
        if (d.vm.obj(array).b == 0) return null;
        d.regs[index] = d.locals[index].asNumber();
        d.loop.projection = .{ .items = d.vm.elements(array), .index = @intCast(index), .period = period };
        const c = d.vm.heap.code(leaf.result.fields);
        const b = d.vm.heap.raw(u8, c.code)[0..d.vm.heap.header(c.code).len];
        var pc: u32 = 0;
        var dst: u32 = first_field + 8;
        while (pc < b.len) {
            const op: bc.Op = @fromBackingInt(b[pc]);
            switch (op) {
                .get_loc => {
                    if (bc.readU16(b, pc + 1) != 0 or pc + 6 > b.len) return null;
                    if (b[pc + 3] != @backingInt(bc.Op.get_field) or d.sp == limit) return null;
                    const key = d.vm.heap.raw(Value, c.consts)[bc.readU16(b, pc + 4)];
                    const p = &d.loop.projection.?;
                    d.stack[d.sp] = p.field(key.payload(), false) orelse return null;
                    d.sp += 1;
                    pc += 6;
                },
                .add, .sub, .mul, .div => {
                    if (d.sp < leaf.depth + 2 or dst == 256) return null;
                    d.sp -= 1;
                    d.loop.code[d.n] = .{ .op = op, .a = d.stack[d.sp - 1], .b = d.stack[d.sp], .dst = @intCast(dst) };
                    d.stack[d.sp - 1] = @intCast(dst);
                    dst += 1;
                    d.n += 1;
                    pc += 1;
                },
                .ret => {
                    if (d.sp != leaf.depth + 1) return null;
                    d.pc += 6;
                    d.loop.cost += 1;
                    d.leaf = null;
                    return;
                },
                else => return null,
            }
        }
        return null;
    }

    fn invariantNumber(d: *Decoder, index: u8) ?f64 {
        const b = d.bytes;
        if (d.pc + 2 > b.len) return null;
        const op: bc.Op = @fromBackingInt(b[d.pc]);
        const arg = d.pc + 1;
        d.pc += bc.size(op);
        if (d.pc > b.len) return null;
        const value = switch (op) {
            .push_i8 => return @floatFromInt(@as(i8, @bitCast(b[arg]))),
            .push_const => d.consts[bc.readU16(b, arg)],
            .get_loc => blk: {
                const slot = bc.readU16(b, arg);
                if (slot == index or slot >= first_temp) return null;
                break :blk d.locals[slot];
            },
            else => return null,
        };
        return if (value.isNumber()) value.asNumber() else null;
    }

    // A numeric assignment can repeat without dispatch only when the value and stride
    // stay constant. Match the entire remaining body before touching the view.
    fn fill(d: *Decoder, v: Value, index: u8) void {
        const guard = d.loop.code[0];
        if (guard.op != .lt or guard.a != index or d.sp != 0 or d.leaf != null) return;
        if (d.loop.field_count != 0 or d.literal != null or d.loop.boxed != null) return;
        if (typed.kindOf(d.vm, v) != .uint8 or typed.isImmutable(d.vm, v)) return;
        const bytes = (typed.span(d.vm, v) orelse return).bytes;
        const b = d.bytes;
        d.pc += 3;
        var x = d.invariantNumber(index) orelse return;
        if (d.pc >= b.len) return;
        if (b[d.pc] != @backingInt(bc.Op.set_elem)) {
            x += d.invariantNumber(index) orelse return;
            if (d.pc >= b.len or b[d.pc] != @backingInt(bc.Op.add)) return;
            d.pc += 1;
        }
        if (d.pc + 9 > b.len or b[d.pc] != @backingInt(bc.Op.set_elem)) return;
        if (b[d.pc + 1] != @backingInt(bc.Op.pop)) return;
        const read: bc.Op = @fromBackingInt(b[d.pc + 2]);
        if (read != .get_loc and read != .reg_pair) return;
        if (bc.readU16(b, d.pc + 3) != index) return;
        d.pc += 5;
        const inc = b[d.pc] == @backingInt(bc.Op.inc);
        const stride: f64 = if (inc) 1 else d.invariantNumber(index) orelse return;
        if (d.pc + 4 != b.len or (!inc and b[d.pc] != @backingInt(bc.Op.add))) return;
        if (b[d.pc + 1] != @backingInt(bc.Op.set_loc) or bc.readU16(b, d.pc + 2) != index) return;
        const start = d.regs[index];
        const end = d.regs[guard.b];
        if (!(start >= 0 and start < end and end <= 2147483647)) return;
        if (@trunc(start) != start or @trunc(end) != end) return;
        if (!(stride >= 1 and stride <= 2147483647 and @trunc(stride) == stride)) return;
        const hi: u32 = @intFromFloat(end);
        if (hi > bytes.len or d.vm.fuel < d.loop.cost) return;
        const byte: u8 = @truncate(@import("number.zig").toUint32(x));
        const lo: u32 = @intFromFloat(start);
        const step: u32 = @intFromFloat(stride);
        const count: u32 = @intCast(@min(1 + (hi - lo - 1) / step, d.vm.fuel / d.loop.cost));
        const stop = lo + count * step;
        assert(stop > lo);
        assert(stop - step < hi);
        if (step == 1) {
            @memset(bytes[lo..stop], byte);
        } else {
            var pos = lo;
            while (pos < stop) : (pos += step) bytes[pos] = byte;
        }
        d.vm.fuel -= @as(u64, count) * d.loop.cost;
        d.locals[index] = Value.number(@floatFromInt(stop));
    }

    fn view(d: *Decoder, v: Value, temp: u8) ?void {
        if (d.pc + 3 > d.bytes.len) return null;
        const operand = bc.readU16(d.bytes, d.pc + 1);
        if (d.bytes[d.pc] == @backingInt(bc.Op.get_field)) {
            d.regs[temp] = viewLength(d.vm, v, d.consts[operand]) orelse return null;
            d.pc += 3;
            return;
        }
        if (d.bytes[d.pc] != @backingInt(bc.Op.get_loc) or operand >= first_temp) return null;
        if (d.loop.projection != null or d.n != 1 or !d.locals[operand].isNumber()) return null;
        if (d.pc + 3 >= d.bytes.len) return null;
        if (d.bytes[d.pc + 3] != @backingInt(bc.Op.get_elem)) {
            d.fill(v, @intCast(operand));
            return null;
        }
        if (d.vm.obj(v).class == .array) {
            if (d.vm.obj(v).b == 0) return null;
            d.loop.view = .{ .items = d.vm.elements(v) };
        } else {
            const kind = typed.kindOf(d.vm, v);
            if (kind != .uint8 and kind != .uint8c) return null;
            d.loop.view = .{ .bytes = (typed.span(d.vm, v) orelse return null).bytes };
        }
        d.loop.code[d.n] = .{ .op = .get_elem, .a = @intCast(operand), .b = 0, .dst = temp };
        d.n += 1;
        d.pc += 4;
    }

    fn call(d: *Decoder, op: bc.Op, argc: u8, temp: u8) ?void {
        const leaf = d.leaf orelse return null;
        if (d.literal) |l| {
            if (op != .call_method or d.loop.virtual or l.count == 0 or d.sp != 0) return null;
            if (leaf.result != .insert and leaf.result != .push) return null;
            if (argc != @as(u8, if (leaf.result == .insert) 2 else 1)) return null;
            if (d.pc >= d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.pop)) return null;
            for (l.values[0..l.count]) |r| if (r == 255) return null;
            for (d.loop.code[1..d.n]) |i| if (i.dst < first_temp) return null;
            d.loop.record = l;
            d.loop.output = d.scratch_array.?;
            const key = if (leaf.result == .insert) d.map_key else 0;
            d.loop.code[d.n] = .{ .op = .make_object, .a = key, .b = key, .dst = temp };
            d.n += 1;
            d.pc += 1;
            d.loop.cost += 1;
            d.leaf = null;
            d.literal = null;
            return;
        }
        if (leaf.method != (op == .call_method) or d.sp != leaf.depth + argc) return null;
        d.sp = leaf.depth;
        switch (leaf.result) {
            .fields => return null,
            .insert => return null,
            .remove => {
                if (argc != 1 or d.sp != 0 or d.pc + 12 > d.bytes.len) return null;
                const b = d.bytes[d.pc..];
                if (b[0] != @backingInt(bc.Op.jump_false) or bc.readI32(b, 1) != 7) return null;
                if (b[5] != @backingInt(bc.Op.reg_math) or b[8] != @backingInt(bc.Op.inc)) return null;
                const slot = b[6];
                if (b[9] != @backingInt(bc.Op.set_loc) or bc.readU16(b, 10) != slot) return null;
                if (slot >= first_temp or !d.locals[slot].isNumber()) return null;
                d.regs[slot] = d.locals[slot].asNumber();
                d.loop.code[d.n] = .{ .op = .delete_elem, .a = d.stack[0], .b = slot, .dst = slot };
                d.n += 1;
                d.pc += 12;
                d.loop.cost += 2;
                d.leaf = null;
                return;
            },
            .push => {
                const array = d.vm.obj(d.scratch_array.?);
                if (d.pc >= d.bytes.len or d.bytes[d.pc] != @backingInt(bc.Op.pop)) return null;
                if (argc > d.pushed.len - d.height or d.height + argc > array.c - array.b) return null;
                @memcpy(d.pushed[d.height..][0..argc], d.stack[d.sp..][0..argc]);
                d.height += argc;
                d.pc += 1;
                d.loop.cost += 1;
                d.leaf = null;
                return;
            },
            .pop => {
                if (argc != 0 or d.height == 0) return null;
                d.height -= 1;
                d.stack[d.sp] = d.pushed[d.height];
            },
            .factory => |math| {
                if (argc != 1 or d.vm.heap.inject != 0 or d.vm.heap.limit -| d.vm.heap.top < 256) return null;
                d.leaf = .{ .depth = d.sp, .method = false, .result = .{ .bound = .{ .op = math, .input = d.stack[d.sp] } } };
                d.loop.cost += 1;
                return;
            },
            .bound => |bound| {
                if (argc != 1) return null;
                d.loop.code[d.n] = .{ .op = bound.op, .a = bound.input, .b = d.stack[d.sp], .dst = temp };
                d.n += 1;
                d.stack[d.sp] = temp;
            },
            .sqrt => {
                if (argc != 1) return null;
                const a = d.stack[d.sp];
                d.loop.code[d.n] = .{ .op = .call_method, .a = a, .b = a, .dst = temp };
                d.n += 1;
                d.stack[d.sp] = temp;
            },
            .literal => |x| {
                d.regs[temp] = x;
                d.stack[d.sp] = temp;
            },
            .parameter => |i| {
                if (i >= argc) return null;
                d.stack[d.sp] = d.stack[d.sp + i];
            },
        }
        d.sp += 1;
        d.loop.cost += 1;
        d.leaf = null;
    }
};

/// Stores empty the expression stack. No store may overwrite a local still in use.
fn decode(vm: *vm_mod.Vm, bytes: []const u8, locals: [*]Value, consts: [*]const Value, regs: *[256]f64, loop: *Loop) ?u32 {
    assert(bytes.len <= limit);
    const code = &loop.code;
    var d: Decoder = .{ .vm = vm, .bytes = bytes, .locals = locals, .consts = consts, .regs = regs, .loop = loop };
    if (bytes.len != 0 and bytes[0] == @backingInt(bc.Op.iter_next)) {
        d.rows();
        return null;
    }
    while (d.pc < bytes.len) {
        if (d.n >= limit) return null;
        var op: bc.Op = @fromBackingInt(bytes[d.pc]);
        if (op == .reg_pair) op = .get_loc;
        const temp: u8 = @intCast(first_temp + d.pc);
        const arg = d.pc + 1;
        d.pc += bc.size(op);
        if (d.pc > bytes.len) return null;
        if (d.strings != null) switch (op) {
            .get_loc, .get_cap, .push_i8, .push_const, .get_elem, .reg_math, .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .sar, .shr, .mod, .inc, .dec => {},
            .set_loc => if (d.table_depth != null or d.string_depth != null) return null,
            else => return null,
        };
        if (op == .reg_math) {
            op = @fromBackingInt(bytes[arg + 2]);
            const count: u32 = if (op == .inc or op == .dec) 1 else 2;
            for (bytes[arg..][0..count]) |slot| {
                if (slot >= first_temp or !locals[slot].isNumber()) return null;
                regs[slot] = locals[slot].asNumber();
                d.stack[d.sp] = slot;
                d.sp += 1;
            }
        }
        switch (op) {
            .yield => d.exchange() orelse return null,
            .get_elem => d.stringIndex() orelse return null,
            .make_object, .make_array, .init_field, .make_closure => d.literalOp(op, arg) orelse return null,
            .get_box, .copy_box => d.box(op, bc.readU16(bytes, arg)) orelse return null,
            .jump => {
                if (bc.readI32(bytes, arg) != 0) return null;
                loop.cost += 1;
            },
            .get_loc, .get_cap, .get_global, .push_const, .push_i8 => d.load(op, arg, temp) orelse return null,
            .set_field => {
                const read = d.updating orelse return null;
                if (d.leaf != null or d.sp != 1 or d.n < 2 or d.pc >= bytes.len) return null;
                if (read.key != bc.readU16(bytes, arg)) return null;
                if (bytes[d.pc] != @backingInt(bc.Op.pop)) return null;
                const last = &code[d.n - 1];
                if (last.dst != d.stack[0] or last.dst < first_temp or last.dst >= first_field) return null;
                if (last.a != read.register) return null;
                last.dst = read.register;
                d.sp = 0;
                d.pc += 1;
                d.updating = null;
            },
            .call, .call_method => d.call(op, bytes[arg], temp) orelse return null,
            .lt, .le, .gt, .ge => {
                if (d.n != 0 or d.sp != 2 or d.pc >= bytes.len) return null;
                if (bytes[d.pc] != @backingInt(bc.Op.jump_false)) return null;
                d.pc += bc.size(.jump_false);
                code[0] = .{ .op = op, .a = d.stack[0], .b = d.stack[1], .dst = temp };
                d.n = 1;
                d.sp = 0;
            },
            .inc, .dec, .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => {
                const count: u32 = if (op == .inc or op == .dec) 1 else 2;
                if (d.n == 0 or d.sp < count) return null;
                const b = d.stack[d.sp - 1];
                d.sp -= count;
                if (d.table_depth) |depth| if (d.sp < depth) return null;
                if (d.string_depth) |depth| if (d.sp <= depth) return null;
                if (d.leaf) |l| if (d.sp < l.depth) return null;
                code[d.n] = .{ .op = op, .a = d.stack[d.sp], .b = b, .dst = temp };
                d.n += 1;
                d.stack[d.sp] = temp;
                d.sp += 1;
            },
            .set_loc => {
                if (d.height != 0) return null;
                if (d.literal) |l| {
                    if (l.slot == null) return null;
                    for (l.values[0..l.count]) |r| {
                        if (r == bc.readU16(bytes, arg) or r == code[d.n - 1].dst) return null;
                    }
                }
                if (d.leaf != null or d.sp != 1 or d.n < 2) return null;
                if (d.stack[0] != code[d.n - 1].dst or d.stack[0] < first_temp) return null;
                const slot = bc.readU16(bytes, arg);
                if (slot >= first_temp or !locals[slot].isNumber()) return null;
                code[d.n - 1].dst = @intCast(slot);
                d.sp = 0;
            },
            else => return null,
        }
    }
    assert(d.sp <= bytes.len);
    if (d.updating != null or d.height != 0) return null;
    if (d.scratch_array != null and loop.field_count != 0) return null;
    if (loop.output != null and (!d.numeric_only or loop.virtual or loop.boxed != null)) return null;
    if (loop.field_count > 0 and (loop.projection != null or loop.view != null or loop.virtual or d.strings != null)) return null;
    if (d.table_depth != null or d.string_depth != null) return null;
    if (d.strings != null and (loop.projection != null or loop.view != null)) return null;
    if (loop.boxed != null and !loop.virtual) return null;
    if (d.literal) |l| if (l.slot == null) return null;
    return if (d.n > 1 and d.sp == 0 and d.leaf == null) d.n else null;
}
