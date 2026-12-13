//! Rewrites a function's resolved bytecode before it moves into the heap: it threads jumps that
//! land on a `jump`, and drops instructions that change nothing. It drops `skip2` and `nop`, a
//! `jump` to the next instruction, the `dup` and `pop` around a store whose value an
//! expression statement discards, and a `to_numeric` before `inc` or `dec`.
//!
//! A dropped instruction never jumps. It never throws either, except a `to_numeric` whose
//! `inc` or `dec` throws the same error in the same expression, so no error position moves.
//! The pass drops a `dup`, `inc`, or `pop` only when no jump lands inside the pattern, so
//! every path into the rewritten code sees the stack it saw before. Each jump and each line
//! entry then maps to the next kept instruction.

const std = @import("std");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");

const Op = bc.Op;

const Insn = struct { pc: u32, op: Op, keep: bool = true, target: bool = false };

/// Rewrites `code` in place, and moves the pcs of `lines`, its `(pc, source)` pairs, to match.
pub fn optimize(
    gpa: std.mem.Allocator,
    code: *std.ArrayList(u8),
    lines: *std.ArrayList(u32),
) std.mem.Allocator.Error!void {
    const insns = try decode(gpa, code.items);
    defer gpa.free(insns);
    thread(code.items, insns);
    markTargets(code.items, insns);
    drop(code.items, insns);
    registers(code.items, insns, lines.items);
    const map = try gpa.alloc(u32, code.items.len + 1);
    defer gpa.free(map);
    const len = remap(insns, map, @intCast(code.items.len));
    const out = try gpa.alloc(u8, len);
    defer gpa.free(out);
    write(code.items, insns, map, out);
    @memcpy(code.items[0..len], out);
    code.shrinkRetainingCapacity(len);
    moveLines(lines, map);
    assert(code.items.len == len);
    assert(lines.items.len % 2 == 0);
}

fn decode(gpa: std.mem.Allocator, code: []const u8) std.mem.Allocator.Error![]Insn {
    var n: u32 = 0;
    var pc: u32 = 0;
    while (pc < code.len) : (n += 1) pc += bc.size(@fromBackingInt(code[pc]));
    assert(pc == code.len);
    const insns = try gpa.alloc(Insn, n);
    pc = 0;
    for (insns) |*insn| {
        insn.* = .{ .pc = pc, .op = @fromBackingInt(code[pc]) };
        pc += bc.size(insn.op);
    }
    assert(pc == code.len);
    return insns;
}

fn targetOf(code: []const u8, pc: u32) u32 {
    assert(bc.format(@fromBackingInt(code[pc])) == .i32);
    const rel = bc.readI32(code, pc + 1);
    const target: i64 = @as(i64, pc) + 5 + rel;
    assert(target >= 0);
    assert(target <= code.len);
    return @intCast(target);
}

fn setTarget(code: []u8, pc: u32, target: u32) void {
    assert(bc.format(@fromBackingInt(code[pc])) == .i32);
    assert(target <= code.len);
    const rel: i32 = @intCast(@as(i64, target) - @as(i64, pc) - 5);
    std.mem.writeInt(i32, code[pc + 1 ..][0..4], rel, .little);
}

/// Points each jump that lands on a `jump` at that jump's target. Each jump follows at most 16
/// links, so a cycle of jumps ends the walk.
fn thread(code: []u8, insns: []const Insn) void {
    for (insns) |insn| {
        if (bc.format(insn.op) != .i32) continue;
        var t = targetOf(code, insn.pc);
        var links: u32 = 0;
        while (links < 16 and t < code.len and code[t] == @backingInt(Op.jump)) : (links += 1) {
            const next = targetOf(code, t);
            if (next == t) break;
            t = next;
        }
        setTarget(code, insn.pc, t);
    }
    if (insns.len != 0) assert(insns[0].pc == 0);
}

fn markTargets(code: []const u8, insns: []Insn) void {
    for (insns) |insn| {
        if (bc.format(insn.op) != .i32) continue;
        const t = targetOf(code, insn.pc);
        if (find(insns, t)) |i| insns[i].target = true;
    }
    if (insns.len != 0) assert(insns[0].pc == 0);
}

fn find(insns: []const Insn, pc: u32) ?u32 {
    var lo: u32 = 0;
    var hi: u32 = @intCast(insns.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (insns[mid].pc < pc) lo = mid + 1 else hi = mid;
    }
    assert(lo <= insns.len);
    if (lo < insns.len and insns[lo].pc == pc) return lo;
    return null;
}

fn isStore(op: Op) bool {
    return switch (op) {
        .set_loc, .set_box, .set_cap, .set_global => true,
        else => false,
    };
}

/// The index of the next kept instruction after `i`, if any.
fn nextKept(insns: []const Insn, i: u32) ?u32 {
    var j = i + 1;
    while (j < insns.len) : (j += 1) if (insns[j].keep) return j;
    return null;
}

fn drop(code: []const u8, insns: []Insn) void {
    for (insns) |*insn| {
        if (insn.op == .skip2 or insn.op == .nop) insn.keep = false;
    }
    // A `dup` before a store whose result a `pop` discards: `dup set pop` is `set`.
    for (insns, 0..) |*insn, i| {
        if (!insn.keep or insn.op != .dup) continue;
        const s = nextKept(insns, @intCast(i)) orelse continue;
        const p = nextKept(insns, s) orelse continue;
        if (!isStore(insns[s].op) or insns[p].op != .pop) continue;
        if (insns[s].target or insns[p].target) continue;
        insn.keep = false;
        insns[p].keep = false;
    }
    // A postfix update whose old value a `pop` discards: `dup inc set pop` is `inc set`.
    for (insns, 0..) |*insn, i| {
        if (!insn.keep or insn.op != .dup) continue;
        const u = nextKept(insns, @intCast(i)) orelse continue;
        const s = nextKept(insns, u) orelse continue;
        const p = nextKept(insns, s) orelse continue;
        if (insns[u].op != .inc and insns[u].op != .dec) continue;
        if (!isStore(insns[s].op) or insns[p].op != .pop) continue;
        if (insns[u].target or insns[s].target or insns[p].target) continue;
        insn.keep = false;
        insns[p].keep = false;
    }
    // A `to_numeric` right before `inc` or `dec`, which convert their operand the same way and
    // throw the same error: `to_numeric inc` is `inc`.
    for (insns, 0..) |*insn, i| {
        if (!insn.keep or insn.op != .to_numeric) continue;
        const u = nextKept(insns, @intCast(i)) orelse continue;
        if (insns[u].op != .inc and insns[u].op != .dec) continue;
        if (insns[u].target) continue;
        insn.keep = false;
    }
    // A `jump` that lands where it falls through.
    for (insns, 0..) |*insn, i| {
        if (!insn.keep or insn.op != .jump) continue;
        const t = targetOf(code, insn.pc);
        if (t <= insn.pc) continue;
        const end: u32 = find(insns, t) orelse @intCast(insns.len);
        var j: u32 = @intCast(i + 1);
        while (j < end and !insns[j].keep) j += 1;
        if (j == end) insn.keep = false;
    }
    if (insns.len != 0) assert(insns[0].pc == 0);
}

/// Fold adjacent register reads only within one source position and basic block. Retain the
/// store as a return address for coercions, which may suspend before the result exists.
fn registers(code: []u8, insns: []Insn, lines: []const u32) void {
    var line: u32 = 0;
    for (insns, 0..) |*first, i| {
        if (!first.keep or first.op != .get_loc) continue;
        const j = nextKept(insns, @intCast(i)) orelse break;
        const pair = insns[j].op == .get_loc;
        const k = if (pair) nextKept(insns, j) orelse break else j;
        const op = insns[k].op;
        switch (op) {
            .inc, .dec => if (pair) continue,
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .band,
            .bor,
            .bxor,
            .shl,
            .sar,
            .shr,
            .lt,
            .le,
            .gt,
            .ge,
            => if (!pair) continue,
            else => continue,
        }
        while (line < lines.len and lines[line] <= first.pc) line += 2;
        if (line < lines.len and lines[line] <= insns[k].pc) {
            if (pair and !insns[j].target and !insns[k].target) {
                first.op = .reg_pair;
                code[first.pc] = @backingInt(first.op);
            }
            continue;
        }
        const a = bc.readU16(code, first.pc + 1);
        const b = if (pair) bc.readU16(code, insns[j].pc + 1) else a;
        if (a > 255 or b > 255) continue;
        for (insns[i + 1 .. k + 1]) |part| {
            if (part.target) break;
        } else {
            assert(first.pc + 4 <= insns[k].pc + 1);
            first.op = .reg_math;
            code[first.pc..][0..4].* = .{
                @backingInt(first.op),
                @intCast(a),
                @intCast(b),
                @backingInt(op),
            };
            insns[j].keep = false;
            insns[k].keep = false;
        }
    }
    assert(line <= lines.len);
}

/// Fills `map` with each old instruction start's new offset, a dropped instruction taking the
/// next kept one's. Returns the new length.
fn remap(insns: []Insn, map: []u32, len: u32) u32 {
    assert(map.len == len + 1);
    var out: u32 = 0;
    for (insns) |insn| {
        map[insn.pc] = out;
        if (insn.keep) out += bc.size(insn.op);
    }
    map[len] = out;
    assert(out <= len);
    return out;
}

fn write(code: []const u8, insns: []const Insn, map: []const u32, out: []u8) void {
    for (insns) |insn| {
        if (!insn.keep) continue;
        const at = map[insn.pc];
        const n = bc.size(insn.op);
        @memcpy(out[at..][0..n], code[insn.pc..][0..n]);
        if (bc.format(insn.op) == .i32) setTarget(out, at, map[targetOf(code, insn.pc)]);
    }
    assert(out.len == map[code.len]);
}

/// Moves each line entry to its instruction's new pc. Entries that land on one pc keep the last
/// source, as `Compiler.mark` does.
fn moveLines(lines: *std.ArrayList(u32), map: []const u32) void {
    const items = lines.items;
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < items.len) : (i += 2) {
        const pc = map[items[i]];
        if (n >= 2 and items[n - 2] == pc) {
            items[n - 1] = items[i + 1];
            continue;
        }
        items[n] = pc;
        items[n + 1] = items[i + 1];
        n += 2;
    }
    lines.shrinkRetainingCapacity(n);
    assert(n <= items.len);
}
