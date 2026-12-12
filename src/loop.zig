//! A register interpreter for hot loops over numeric locals. Like ibex's arithmetic dispatch
//! (expo/ibex d1f0cea, crates/ibex-vm/src/dispatch_arith.inc.c), each operation names both
//! inputs and the destination. Unlike ibex, only a back edge builds register code. It lasts
//! until the next exit or pause, so the stack bytecode and snapshots need no second format.

const std = @import("std");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const Value = @import("heap.zig").Value;
const ops = @import("ops.zig");

const Inst = struct { op: bc.Op, a: u8, b: u8, dst: u8 };
const limit = 96;
const first_temp = 128;
const Loop = struct {
    code: [limit]Inst = undefined,
    // The test and the back edge each spend one unit, as does each fall-through jump.
    cost: u32 = 2,
};

/// Executes only whole iterations. The caller dispatches the original loop test again on
/// return, including when the next iteration must pause in the body.
pub noinline fn run(bytes: []const u8, locals: [*]Value, consts: [*]const Value, fuel: *u64) void {
    if (bytes.len > limit) return;
    var regs: [256]f64 = undefined;
    var loop: Loop = .{};
    const n = decode(bytes, locals, consts, &regs, &loop) orelse return;
    assert(n > 1);
    assert(n <= bytes.len);
    const code = &loop.code;
    const guard = code[0];
    var left = fuel.*;
    while (left >= loop.cost) : (left -= loop.cost) {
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
        for (code[1..n]) |i| {
            const a = regs[i.a];
            const b = regs[i.b];
            regs[i.dst] = switch (i.op) {
                .inc => a + 1,
                .dec => a - 1,
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => a / b,
                .mod => ops.numeric(.mod, a, b),
                else => unreachable,
            };
        }
    }
    if (left == fuel.*) return;
    fuel.* = left;
    for (code[1..n]) |i| {
        if (i.dst < first_temp) locals[i.dst] = Value.number(regs[i.dst]);
    }
}

/// Propagate loads into their consumers. A store must empty the expression stack, so it
/// cannot overwrite a local that an earlier load still needs. No code runs until every
/// operand passes its number check and the only branches are the test and the back edge.
fn decode(
    bytes: []const u8,
    locals: [*]Value,
    consts: [*]const Value,
    regs: *[256]f64,
    loop: *Loop,
) ?u32 {
    assert(bytes.len <= limit);
    const code = &loop.code;
    var stack: [limit]u8 = undefined;
    var sp: u32 = 0;
    var n: u32 = 0;
    var pc: u32 = 0;
    while (pc < bytes.len) {
        const op: bc.Op = @fromBackingInt(bytes[pc]);
        const temp: u8 = @intCast(first_temp + pc);
        const arg = pc + 1;
        pc += bc.size(op);
        if (pc > bytes.len) return null;
        switch (op) {
            .jump => {
                if (bc.readI32(bytes, arg) != 0) return null;
                loop.cost += 1;
            },
            .get_loc, .push_const, .push_i8 => {
                const slot = if (op == .get_loc) bc.readU16(bytes, arg) else 0;
                if (slot >= first_temp) return null;
                const r = if (op == .get_loc) @as(u8, @intCast(slot)) else temp;
                const v = switch (op) {
                    .get_loc => locals[slot],
                    .push_const => consts[bc.readU16(bytes, arg)],
                    else => Value.number(@floatFromInt(@as(i8, @bitCast(bytes[arg])))),
                };
                if (!v.isNumber()) return null;
                regs[r] = v.asNumber();
                stack[sp] = r;
                sp += 1;
            },
            .lt, .le, .gt, .ge => {
                if (n != 0 or sp != 2 or pc >= bytes.len) return null;
                if (bytes[pc] != @backingInt(bc.Op.jump_false)) return null;
                pc += bc.size(.jump_false);
                code[0] = .{ .op = op, .a = stack[0], .b = stack[1], .dst = temp };
                n = 1;
                sp = 0;
            },
            .inc, .dec, .add, .sub, .mul, .div, .mod => {
                const count: u32 = if (op == .inc or op == .dec) 1 else 2;
                if (n == 0 or sp < count) return null;
                const b = stack[sp - 1];
                sp -= count;
                code[n] = .{ .op = op, .a = stack[sp], .b = b, .dst = temp };
                n += 1;
                stack[sp] = temp;
                sp += 1;
            },
            .set_loc => {
                if (sp != 1 or n < 2 or stack[0] != code[n - 1].dst) return null;
                const slot = bc.readU16(bytes, arg);
                if (slot >= first_temp or stack[0] < first_temp) return null;
                code[n - 1].dst = @intCast(slot);
                sp = 0;
            },
            else => return null,
        }
    }
    assert(sp <= bytes.len);
    return if (n > 1 and sp == 0) n else null;
}
