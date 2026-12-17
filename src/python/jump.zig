//! Jumps that a trace function makes by setting `frame.f_lineno`.
//!
//! A static pass over the code models each instruction's value stack, as CPython's
//! `mark_stacks` in `Objects/frameobject.c` does, and also its runtime handler blocks, which
//! CPython keeps in a static exception table. A jump is allowed when the target's stack is
//! compatible with the current one. The jump pops the values and blocks the target lacks and
//! pushes the target's handler blocks, so an exception after the jump unwinds as if control
//! had reached the target in order.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const compiler = @import("compiler.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const F = vm_mod.F;
const C = vm_mod.C;
const Op = code.Op;

/// The kind of a modeled stack entry, three bits each, as in CPython.
const iterator: u3 = 1;
const except: u3 = 2;
const object_kind: u3 = 3;
const bits: u6 = 3;
const max_entries: u32 = 21;
const uninitialized: i64 = -2;
const overflowed: i64 = -1;

fn push(stack: i64, kind: u3) i64 {
    if (stack < 0) return stack;
    if (depth(stack) >= max_entries) return overflowed;
    return (stack << bits) | kind;
}

fn pop(stack: i64) i64 {
    if (stack < 0) return stack;
    assert(stack > 0);
    return stack >> bits;
}

fn top(stack: i64) u3 {
    assert(stack >= 0);
    return @intCast(stack & 7);
}

fn depth(stack: i64) u32 {
    assert(stack >= 0);
    var n: u32 = 0;
    var s = stack;
    while (s != 0) : (n += 1) s >>= bits;
    assert(n <= max_entries);
    return n;
}

fn peek(stack: i64, n: u32) u3 {
    assert(n >= 1);
    assert(stack >= 0);
    return @intCast((stack >> @intCast(bits * (n - 1))) & 7);
}

fn swap(stack: i64, n: u32) i64 {
    if (stack < 0) return stack;
    assert(n >= 2);
    const shift: u6 = @intCast(bits * (n - 1));
    const deep: i64 = (stack >> shift) & 7;
    const t: i64 = stack & 7;
    const cleared = stack & ~((@as(i64, 7) << shift) | 7);
    return cleared | (t << shift) | deep;
}

fn compatibleKind(from: u3, to: u3) bool {
    if (to == object_kind) return true;
    return from == to;
}

fn compatible(from_stack: i64, to_stack: i64) bool {
    if (from_stack < 0 or to_stack < 0) return false;
    var from = from_stack;
    var to = to_stack;
    while (depth(from) > depth(to)) from = pop(from);
    while (from != 0) {
        if (to == 0 or !compatibleKind(top(from), top(to))) return false;
        from = pop(from);
        to = pop(to);
    }
    return to == 0;
}

fn explain(to: i64) []const u8 {
    if (to == overflowed) return "stack is too deep to analyze";
    if (to == uninitialized) return "can't jump into an exception handler, or code may be unreachable";
    return switch (top(to)) {
        except => "can't jump into an 'except' block as there's no exception",
        iterator => "can't jump into the body of a for loop",
        else => "incompatible stacks",
    };
}

/// A handler block of the model: its parent block, its handler (negative for a saved
/// exception), and the stack depth it restores.
const Block = struct { parent: u32, handler: i64, level: u32 };

const Model = struct {
    stacks: []i64,
    blocks: []u32,
    nodes: std.ArrayList(Block),
    work: std.ArrayList(u32),
    gpa: std.mem.Allocator,

    fn set(m: *Model, pc: u32, stack: i64, block: u32) Err!void {
        assert(pc < m.stacks.len);
        if (m.stacks[pc] != uninitialized) return;
        m.stacks[pc] = stack;
        m.blocks[pc] = block;
        m.work.append(m.gpa, pc) catch return error.NeedGc;
    }

    fn node(m: *Model, parent: u32, handler: i64, level: u32) Err!u32 {
        m.nodes.append(m.gpa, .{ .parent = parent, .handler = handler, .level = level }) catch return error.NeedGc;
        return @intCast(m.nodes.items.len - 1);
    }

    /// Models every instruction reachable from the start of `bytes`.
    fn run(m: *Model, bytes: []const u8) Err!void {
        try m.set(0, 0, 0);
        var steps: u64 = 0;
        while (m.work.pop()) |pc| : (steps += 1) {
            assert(steps <= bytes.len);
            try m.step(bytes, pc);
        }
    }

    fn step(m: *Model, bytes: []const u8, pc: u32) Err!void {
        const op: Op = @fromBackingInt(bytes[pc]);
        const arg: u32 = if (op.hasArg()) code.readArg(bytes, pc) else 0;
        const next = pc + op.size();
        const st = m.stacks[pc];
        const bl = m.blocks[pc];
        switch (op) {
            .jump => try m.set(arg, st, bl),
            .pop_jump_if_false, .pop_jump_if_true, .pop_jump_if_none, .pop_jump_if_not_none => {
                try m.set(arg, pop(st), bl);
                try m.set(next, pop(st), bl);
            },
            .for_iter => {
                try m.set(next, push(st, object_kind), bl);
                try m.set(arg, pop(st), bl);
            },
            .send => {
                try m.set(next, st, bl);
                try m.set(arg, pop(st), bl);
            },
            .get_iter, .get_aiter => try m.set(next, push(pop(st), iterator), bl),
            .setup_finally => {
                const level = if (st < 0) 0 else depth(st);
                try m.set(next, st, try m.node(bl, arg, level));
                try m.set(arg, push(st, except), bl);
            },
            .pop_block, .pop_except => {
                assert(bl != 0);
                try m.set(next, if (op == .pop_except) pop(st) else st, m.nodes.items[bl].parent);
            },
            .push_exc_info => {
                const level = if (st <= 0) 0 else depth(st) - 1;
                try m.set(next, push(st, except), try m.node(bl, -1, level));
            },
            .return_value, .return_const, .raise, .reraise => {},
            .copy => try m.set(next, if (st < 0) st else push(st, peek(st, arg)), bl),
            .swap => try m.set(next, swap(st, arg), bl),
            else => {
                var s = st;
                var delta = compiler.stackEffect(op, arg, false);
                while (delta < 0) : (delta += 1) s = pop(s);
                while (delta > 0) : (delta -= 1) s = push(s, object_kind);
                try m.set(next, s, bl);
            },
        }
    }
};

/// The start of each line in the code's table, or null where `pc` continues a line.
fn lineStarts(vm: *const Vm, c: u32, out: []?u32) void {
    @memset(out, null);
    const table = vm.heap.data(vm.heap.field(c, C.lines).asRef());
    var last: ?u32 = null;
    var i: u32 = 0;
    while (i + 8 <= table.len) : (i += 8) {
        const at = std.mem.readInt(u32, table[i..][0..4], .little);
        const line = std.mem.readInt(u32, table[i + 4 ..][0..4], .little);
        if (at < out.len and line != last) out[at] = line;
        last = line;
    }
}

/// The checked target of a jump: the instruction to resume at, and its line.
pub const Target = struct { pc: u32, line: u32, stack: i64, block: u32 };

/// Moves `frame` to the first instruction of line `line`, or the first line after it, as
/// `f_lineno = line` does in a 'line' event. With `commit` false it only checks the jump and
/// returns the count of unbound locals that the jump binds to None.
pub fn setLine(vm: *Vm, frame: u32, line: i64, commit: bool) Err!u32 {
    const c = vm.codeOf(frame);
    const first = vm.codeInt(c, C.first_line);
    if (line < first) return vm.raiseFmt(.ValueError, "line {d} comes before the current code block", .{line});
    const bytes = vm.heap.data(vm.heap.field(c, C.bytecode).asRef());
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const starts = gpa.alloc(?u32, bytes.len) catch return error.NeedGc;
    lineStarts(vm, c, starts);
    var best_line: ?u32 = null;
    for (starts) |s| {
        const l = s orelse continue;
        if (l >= line and (best_line == null or l < best_line.?)) best_line = l;
    }
    const new_line = best_line orelse return vm.raiseFmt(.ValueError, "line {d} comes after the current code block", .{line});
    var m: Model = .{
        .stacks = gpa.alloc(i64, bytes.len) catch return error.NeedGc,
        .blocks = gpa.alloc(u32, bytes.len) catch return error.NeedGc,
        .nodes = .empty,
        .work = .empty,
        .gpa = gpa,
    };
    @memset(m.stacks, uninitialized);
    @memset(m.blocks, 0);
    _ = try m.node(0, 0, 0);
    try m.run(bytes);
    const pc = vm.frameInt(frame, F.pc);
    const start = m.stacks[pc];
    var target: ?Target = null;
    var message: []const u8 = "cannot find bytecode for specified line";
    var refused = false;
    for (starts, 0..) |s, i| {
        if (s != new_line) continue;
        const to = m.stacks[i];
        if (compatible(start, to)) {
            if (target == null or to > target.?.stack) target = .{ .pc = @intCast(i), .line = new_line, .stack = to, .block = m.blocks[i] };
        } else if (!refused) {
            message = if (start == overflowed) "stack to deep to analyze" else if (start == uninitialized) "can't jump from unreachable code" else explain(to);
            refused = start >= 0;
        }
    }
    const t = target orelse return vm.raiseMsg(.ValueError, message);
    var buf: [64]u32 = undefined;
    if (chain(&m, m.blocks[pc], &buf).len != vm.frameInt(frame, F.bp)) return vm.raiseMsg(.ValueError, "can't jump from inside a block the analysis does not model");
    if (!commit) return unboundLocals(vm, frame, c, false);
    _ = unboundLocals(vm, frame, c, true);
    move(vm, frame, &m, m.blocks[pc], t);
    return 0;
}

/// Counts the frame's unbound locals, and binds them to None when `bind` is set.
fn unboundLocals(vm: *Vm, frame: u32, c: u32, bind: bool) u32 {
    const layout = vm.layoutOf(c);
    assert(layout.locals_base <= layout.cells_base);
    const locals = vm.frameValues(frame)[layout.locals_base..layout.cells_base];
    var n: u32 = 0;
    for (locals) |*v| {
        if (v.* != .empty) continue;
        n += 1;
        if (bind) v.* = .none;
    }
    return n;
}

/// Pops the runtime blocks and values the target lacks, pushes its blocks, and resumes the
/// frame at the target.
fn move(vm: *Vm, frame: u32, m: *const Model, from_block: u32, t: Target) void {
    const layout = vm.layoutOf(vm.codeOf(frame));
    var from_chain: [64]u32 = undefined;
    var to_chain: [64]u32 = undefined;
    const from = chain(m, from_block, &from_chain);
    const to = chain(m, t.block, &to_chain);
    var common: u32 = 0;
    while (common < from.len and common < to.len and from[common] == to[common]) common += 1;
    var bp = vm.frameInt(frame, F.bp);
    assert(bp == from.len);
    assert(to.len - common + common <= 64);
    while (bp > common) {
        bp -= 1;
        const handler = vm.heap.field(frame, F.head + 2 * bp).asSmall();
        const level: u32 = @intCast(vm.heap.field(frame, F.head + 2 * bp + 1).asSmall());
        if (handler < 0) vm.roots.handled = vm.frameValues(frame)[level];
    }
    for (to[common..]) |n| {
        const b = m.nodes.items[n];
        vm.heap.field(frame, F.head + 2 * bp).* = heap_mod.Value.small(b.handler).?;
        vm.heap.field(frame, F.head + 2 * bp + 1).* = heap_mod.Value.small(layout.stack_base + b.level).?;
        bp += 1;
    }
    vm.setFrameInt(frame, F.bp, bp);
    const sp = vm.frameInt(frame, F.sp);
    const target_sp = layout.stack_base + depth(t.stack);
    assert(target_sp <= sp);
    vm.setFrameInt(frame, F.sp, target_sp);
    vm.setFrameInt(frame, F.pc, t.pc);
    vm.setFrameInt(frame, F.tpc, t.pc);
    vm.setFrameInt(frame, F.tline, t.line);
    vm.heap.header(frame).flags &= ~heap_mod.traced_op;
}

/// The blocks from the outermost to `block`, in `buf`.
fn chain(m: *const Model, block: u32, buf: *[64]u32) []const u32 {
    var n: u32 = 0;
    var b = block;
    while (b != 0 and n < buf.len) : (n += 1) {
        buf[n] = b;
        b = m.nodes.items[b].parent;
    }
    std.mem.reverse(u32, buf[0..n]);
    return buf[0..n];
}
