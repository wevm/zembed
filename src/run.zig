//! The dispatch loop and the call, return, await, and throw paths of `src/vm.zig`. `run`
//! steps until the frame count falls back to its floor, the fuel runs out, or `exit()` runs.
//! Fuel counts what quickjs-ng counts toward its interrupt handler (`js_poll_interrupts` in
//! `quickjs.c`): each call and each jump, taken or not.
//! Each instruction reads its operands, allocates, and only then changes the stack and the pc,
//! so after `error.NeedGc` the loop collects and runs it again, and after `error.NeedJs` it
//! converts `Vm.need_value` in JavaScript and runs it again.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const ops = @import("ops.zig");
const promise = @import("promise.zig");
const gc = @import("gc.zig");
const members = @import("members.zig");
const protocol = @import("protocol.zig");
const generator = @import("generator.zig");

const Op = bc.Op;
const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Frame = vm_mod.Frame;
const Error = vm_mod.Error;
const Status = vm_mod.Status;

/// Steps until the frame count returns to `floor`. A frame flagged `host` leaves its result on
/// the stack.
pub fn run(vm: *Vm, floor: u32) Status {
    while (vm.fp > floor) {
        // `fast` may enter and leave frames, so the bytecode is read again after it.
        switch (fast(vm, code(vm), floor)) {
            .step => {},
            .out_of_fuel => return .out_of_fuel,
            .thrown => {
                if (unwind(vm, floor)) |status| return status;
                if (vm.realm.converted != 0) forget(vm, vm.fp, null);
                continue;
            },
        }
        if (vm.fp <= floor) break;
        const bytes = code(vm);
        const pc = vm.frame().pc;
        assert(pc < bytes.len);
        const polls = bc.polls(@fromBackingInt(bytes[pc]));
        // A step that needs a collection runs again after it, so it spends its fuel once: what
        // the poll and a match spent before the collection goes back.
        const fuel = vm.fuel;
        const overdraft = vm.fuel_overdraft;
        const charged = vm.fuel_charged;
        const depth = vm.fp;
        if (polls) {
            if (vm.fuel == 0) return .out_of_fuel;
            vm.fuel -= 1;
        }
        step(vm, bytes, pc) catch |err| switch (err) {
            error.NeedJs => {
                // The instruction runs again once JavaScript converted the value, and spends
                // its fuel then.
                vm.fuel = fuel;
                vm.fuel_overdraft = overdraft;
                vm.fuel_charged = charged;
                convert(vm, depth, pc) catch |e| switch (e) {
                    error.NeedGc => gc.collect(vm),
                    error.Throw => if (unwind(vm, floor)) |status| return status,
                    error.NeedJs => unreachable,
                };
                continue;
            },
            error.NeedGc => {
                if (vm.gc_retry) {
                    vm.gc_retry = false;
                    // quickjs-ng throws a fresh InternalError with a stack. When even that does
                    // not fit, the realm's preallocated one stands in.
                    vm.heap.limit = @intCast(vm.heap.bytes.len);
                    vm.exception = vm.newError(vm.realm.internal_error, "out of memory") catch
                        Value.object(vm.realm.oom);
                    vm.heap.limit = @intCast(vm.heap.bytes.len - heap_mod.reserve);
                    if (unwind(vm, floor)) |status| return status;
                    continue;
                }
                gc.collect(vm);
                vm.gc_retry = true;
                vm.fuel = fuel;
                vm.fuel_overdraft = overdraft;
                vm.fuel_charged = charged;
                continue;
            },
            error.Throw => {
                if (unwind(vm, floor)) |status| return status;
                if (vm.realm.converted != 0) forget(vm, vm.fp, null);
            },
        };
        if (vm.realm.converted != 0) forget(vm, depth, pc);
        if (vm.gc_retry) vm.gc_retry = false;
        if (vm.heap.inject_hold) vm.heap.inject_hold = false;
    }
    assert(vm.fp == floor);
    return .done;
}

/// Calls `builtins.js`'s `convertForRetry` on `Vm.need_value`, which converts it to a primitive
/// and records it for the instruction at `pc` of the frame at count `depth`. Its frame returns
/// to that instruction, which runs again and finds the primitive (`vm.convertedOr`).
fn convert(vm: *Vm, depth: u32, pc: u32) Error!void {
    const v = vm.need_value;
    const hint = Value.number(@floatFromInt(vm.need_hint));
    assert(v.isObject());
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("convertForRetry"));
    assert(vm_mod.isCallable(vm, f));
    const place = [_]Value{ Value.number(@floatFromInt(depth)), Value.number(@floatFromInt(pc)) };
    try invoke(vm, f, .undefined, &.{ v, hint, place[0], place[1] }, vm.sp, pc, vm_mod.flag_discard);
}

/// Drops the converted primitives of the instruction at `pc` of the frame at count `depth`,
/// which completed, or with a null `pc`, of every frame at `depth` or above, which a throw left.
fn forget(vm: *Vm, depth: u32, pc: ?u32) void {
    const list = Value.object(vm.realm.converted);
    const groups = vm.elements(list);
    var kept: u32 = 0;
    var i: u32 = 0;
    while (i + 4 <= groups.len) : (i += 4) {
        const at: u32 = @intFromFloat(groups[i].asNumber());
        const gone = if (pc) |x| at == depth and groups[i + 1].asNumber() == @as(f64, @floatFromInt(x)) else at >= depth;
        if (gone) continue;
        @memmove(groups[kept..][0..4], groups[i..][0..4]);
        kept += 4;
    }
    assert(kept <= groups.len);
    vm.obj(list).b = kept;
    if (kept == 0) vm.realm.converted = 0;
}

/// How `fast` stopped: at an instruction for `step`, out of fuel at a jump, or with a native's
/// exception pending, which `run` unwinds as it unwinds `step`'s.
const Exit = enum { step, out_of_fuel, thrown };

/// Runs instructions that cannot throw, allocate, or change frames, with pc and stack in
/// locals, until one that can. A call of a plain native (`builtins.plainNative`) runs here as
/// `step` runs it, and a collection or a conversion it needs sends it back to `step`. Returns false when the fuel runs out at a jump. A number operator
/// whose operands are not numbers stops the loop without changing state, so `step` runs it.
fn fast(vm: *Vm, entry: []const u8, floor: u32) Exit {
    var bytes = entry;
    var f = vm.frame();
    // The verifier bounds each instruction's operands and stack depth, and a frame starts only
    // with room for its depth, so the loop reads both without bounds checks.
    const stack: [*]Value = vm.stack.ptr;
    var base = f.base;
    var pc = f.pc;
    var back_edges: u6 = 0;
    // A collection always leaves this loop. Until then the last plain closure's code and
    // frame requirements stay fixed, even if a call mutates its captured variables.
    var last: Value = .undefined;
    var last_code: u32 = 0;
    var shape: *const heap_mod.Code = undefined;
    var guard: ?EntryGuard = null;
    var sp = vm.sp;
    if (f.epoch != vm.collections) cacheCode(vm, f);
    var consts = cachedConsts(vm, f);
    defer {
        f.pc = pc;
        vm.sp = sp;
    }
    assert(pc < bytes.len);
    // In a speed build each instruction dispatches the next from its own branch, which predicts
    // better than one shared dispatch. A size build shares one, since each dispatch is a jump
    // table as long as the opcode list.
    var next: Op = @fromBackingInt(bytes.ptr[pc]);
    loop: while (true) sw: switch (next) {
        .get_loc => |op| {
            const v = stack[base + u16At(bytes, pc + 1)];
            if (v == .hole) return .step;
            // A local and a small immediate can feed one operation without two pushes.
            const at = pc + bc.size(.get_loc);
            if (threaded and bytes.ptr[at] == @backingInt(Op.push_i8) and v.isNumber()) {
                const end = at + bc.size(.push_i8);
                const y: f64 = @floatFromInt(@as(i8, @bitCast(bytes.ptr[at + 1])));
                const bin: Op = @fromBackingInt(bytes.ptr[end]);
                if (simple(bin, v.asNumber(), y)) |r| {
                    pc = end + 1;
                    // Leave the condition on the stack if the jump itself must pause.
                    if (bytes.ptr[pc] == @backingInt(Op.jump_false) and vm.fuel != 0 and
                        (r == .true or r == .false))
                    {
                        vm.fuel -= 1;
                        const by = if (r == .false) i32At(bytes, pc + 1) else 0;
                        pc = @intCast(@as(i64, pc) + 5 + by);
                    } else {
                        stack[sp] = r;
                        sp += 1;
                    }
                    next = @fromBackingInt(bytes.ptr[pc]);
                    continue :sw next;
                }
            }
            stack[sp] = v;
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .set_loc => |op| {
            sp -= 1;
            stack[base + u16At(bytes, pc + 1)] = stack[sp];
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .push_i8 => |op| {
            const i: i8 = @bitCast(bytes.ptr[pc + 1]);
            stack[sp] = Value.number(@floatFromInt(i));
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .push_const => |op| {
            stack[sp] = consts[u16At(bytes, pc + 1)];
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .push_undefined, .push_null, .push_true, .push_false => |op| {
            stack[sp] = switch (op) {
                .push_undefined => .undefined,
                .push_null => .null,
                .push_true => .true,
                else => .false,
            };
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .get_box, .get_cap => |op| {
            const u = u16At(bytes, pc + 1);
            const cell = if (op == .get_box) stack[base + u] else ops.capBox(vm, u);
            const v = vm.obj(cell).value;
            if (v == .hole) return .step;
            stack[sp] = v;
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .set_box, .set_cap => |op| {
            const u = u16At(bytes, pc + 1);
            const cell = if (op == .set_box) stack[base + u] else ops.capBox(vm, u);
            const b = vm.obj(cell);
            if (b.value == .hole) return .step;
            sp -= 1;
            b.value = stack[sp];
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .not => |op| {
            stack[sp - 1] = Value.boolean(!vm_mod.toBool(vm, stack[sp - 1]));
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .seq, .sne => |op| {
            const eq = vm_mod.strictEquals(vm, stack[sp - 2], stack[sp - 1]);
            stack[sp - 2] = Value.boolean(eq == (op == .seq));
            sp -= 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .typeof => {
            // `typeof v === 'name'` compares the type's name with the literal, so it allocates
            // no string for the name.
            const at = pc + bc.size(.typeof);
            const cmp = at + bc.size(.push_const);
            if (cmp >= bytes.len or bytes.ptr[at] != @backingInt(Op.push_const)) return .step;
            const test_op: Op = @fromBackingInt(bytes.ptr[cmp]);
            if (test_op != .seq and test_op != .sne) return .step;
            const lit = consts[u16At(bytes, at + 1)];
            if (!lit.isString()) return .step;
            const is = vm.heap.strIs(lit.payload(), vm_mod.typeOf(vm, stack[sp - 1]));
            stack[sp - 1] = Value.boolean(is == (test_op == .seq));
            pc = cmp;
            next = advance(bytes, &pc, test_op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .dup => |op| {
            stack[sp] = stack[sp - 1];
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .pop => |op| {
            sp -= 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .add, .sub, .lt, .le, .gt, .ge => |op| {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (!a.isNumber() or !b.isNumber()) return .step;
            stack[sp - 2] = simple(op, a.asNumber(), b.asNumber()).?;
            sp -= 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => |op| {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (!a.isNumber() or !b.isNumber()) return .step;
            stack[sp - 2] = Value.number(ops.numeric(op, a.asNumber(), b.asNumber()));
            sp -= 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .inc, .dec, .to_numeric => |op| {
            const v = stack[sp - 1];
            if (!v.isNumber()) return .step;
            const x = v.asNumber();
            if (op == .inc) stack[sp - 1] = Value.number(x + 1);
            if (op == .dec) stack[sp - 1] = Value.number(x - 1);
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .get_field => |op| {
            const b = stack[sp - 1];
            const k = consts[u16At(bytes, pc + 1)];
            const own = if (b.isObject()) ownData(vm, b, k) else inherited(vm, f, bytes, pc, b);
            stack[sp - 1] = own orelse return .step;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .get_global => |op| {
            stack[sp] = globalData(vm, consts[u16At(bytes, pc + 1)]) orelse return .step;
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .get_method => |op| {
            stack[sp] = inherited(vm, f, bytes, pc, stack[sp - 1]) orelse return .step;
            sp += 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .iter_next, .iter_value => |op| {
            // A dense array uses the same source and index as get_elem. Only advance
            // after a hit. Holes, the end and user iterators still need builtinStep or userStep.
            if (!threaded) return .step;
            const index = stack[sp - 1];
            const v = element(vm, stack[sp - 2], index) orelse return .step;
            assert(!bc.polls(op));
            assert(index.isNumber());
            stack[sp - 1] = Value.number(index.asNumber() + 1);
            stack[sp] = v;
            sp += 1;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_elem => |op| {
            const v = element(vm, stack[sp - 2], stack[sp - 1]) orelse return .step;
            stack[sp - 2] = v;
            sp -= 1;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .set_elem => |op| {
            const v = stack[sp - 1];
            const s = writableElement(vm, stack[sp - 3], stack[sp - 2]) orelse return .step;
            s.* = v;
            stack[sp - 3] = v;
            sp -= 2;
            next = advance(bytes, &pc, op);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .call, .call_method => |op| {
            // A call of a plain closure pushes its frame here: one with no `arguments`, rest
            // parameter, or `this` to box, so entering allocates nothing and cannot fail.
            const argc: u32 = bytes.ptr[pc + 1];
            const fn_at = sp - argc - 1;
            const callee = stack[fn_at];
            if (!callee.isObject()) return .step;
            if (!threaded or callee != last) {
                const o = vm.obj(callee);
                if (o.class == .native) {
                    const r = nativeCall(vm, f, callee, op, pc, sp);
                    pc = r.pc;
                    sp = r.sp;
                    if (r.exit) |e| {
                        f = vm.frame();
                        return e;
                    }
                    next = @fromBackingInt(bytes.ptr[pc]);
                    if (threaded) continue :sw next;
                    continue :loop;
                }
                if (o.class != .closure) return .step;
                shape = vm.heap.code(o.a);
                if (shape.flags & inline_call_excluded != 0) return .step;
                last = callee;
                last_code = o.a;
                if (threaded) guard = EntryGuard.decode(vm, shape);
            }
            const c = shape;
            if (vm.fp >= vm.frames.len) return .step;
            if (fn_at + 1 + c.nslots + c.stack + 16 >= vm.stack.len) return .step;
            if (vm.fuel == 0) return .out_of_fuel;
            vm.fuel -= 1;
            const ret_sp = if (op == .call_method) fn_at - 1 else fn_at;
            const this: Value = if (op == .call_method) stack[ret_sp] else .undefined;
            const args = fn_at + 1;
            var i: u32 = argc;
            while (i < c.nslots) : (i += 1) {
                stack[args + i] = if (i < c.nparams) .undefined else .hole;
            }
            var start: u32 = 0;
            if (threaded) if (guard) |g| {
                const v = stack[args + g.slot];
                if (v.isNumber() and vm.fuel >= g.cost) {
                    if (simple(g.op, v.asNumber(), g.limit).? == .true) {
                        vm.fuel -= g.cost;
                        stack[ret_sp] = stack[args + g.result];
                        sp = ret_sp + 1;
                        next = advance(bytes, &pc, op);
                        continue :sw next;
                    }
                    vm.fuel -= 1;
                    start = g.body;
                }
            };
            f.pc = pc + bc.size(op);
            vm.frames[vm.fp] = .{
                .closure = callee.payload(),
                .code = last_code,
                .pc = 0,
                .base = args,
                .ret_sp = ret_sp,
                .this = this,
                .rest = .undefined,
                .promise = 0,
                .derived = 0,
                .handlers = vm.nh,
                .via = vm.via,
                .flags = 0,
                .cached_code = c.code + 16,
                .cached_len = vm.heap.header(c.code).len,
                .cached_consts = c.consts + 16,
                .epoch = vm.collections,
            };
            vm.fp += 1;
            f = vm.frame();
            bytes = cachedCode(vm, f);
            consts = cachedConsts(vm, f);
            base = args;
            sp = args + c.nslots;
            pc = start;
            next = @fromBackingInt(bytes.ptr[pc]);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .ret => {
            // A plain frame returns here: no handler, flag, or async result to settle, and a
            // caller above `floor` to resume.
            if (f.flags != 0 or vm.nh != f.handlers or vm.fp - 1 <= floor) return .step;
            const suspends = vm_mod.code_async | vm_mod.code_generator | vm_mod.code_async_gen;
            if ((!threaded or last_code != f.code) and
                vm.heap.code(f.code).flags & suspends != 0) return .step;
            const value = stack[sp - 1];
            sp = f.ret_sp;
            vm.fp -= 1;
            stack[sp] = value;
            sp += 1;
            f = vm.frame();
            if (f.epoch != vm.collections) cacheCode(vm, f);
            bytes = cachedCode(vm, f);
            consts = cachedConsts(vm, f);
            base = f.base;
            pc = f.pc;
            assert(pc < bytes.len);
            next = @fromBackingInt(bytes.ptr[pc]);
            if (threaded) continue :sw next;
            continue :loop;
        },
        .jump, .jump_false, .jump_true, .jump_false_keep, .jump_true_keep => |op| {
            const take = switch (op) {
                .jump => true,
                .jump_false, .jump_true => blk: {
                    sp -= 1;
                    break :blk truthy(vm, stack[sp]) == (op == .jump_true);
                },
                else => truthy(vm, stack[sp - 1]) == (op == .jump_true_keep),
            };
            if (vm.fuel == 0) {
                if (op == .jump_false or op == .jump_true) sp += 1;
                return .out_of_fuel;
            }
            vm.fuel -= 1;
            const by = if (take) i32At(bytes, pc + 1) else 0;
            const dest: u32 = @intCast(@as(i64, pc) + 5 + by);
            if (threaded and op == .jump and dest < pc) {
                back_edges +%= 1;
                if (back_edges == 0) {
                    @import("loop.zig").run(bytes[dest..pc], stack + base, consts, &vm.fuel);
                }
            }
            pc = dest;
            assert(pc < bytes.len);
            next = @fromBackingInt(bytes.ptr[pc]);
            if (threaded) continue :sw next;
            continue :loop;
        },
        else => return .step,
    };
}

/// Whether `fast` dispatches from each instruction's own branch.
const threaded = builtin.mode != .small;

/// A leading comparison that returns an argument can run before frame setup. The slow
/// arm enters at the branch target with an empty operand stack. On a type miss or a short
/// slice the original instructions run, so a pause still records a complete frame.
const EntryGuard = struct {
    slot: u16,
    op: Op,
    limit: f64,
    result: u16,
    body: u32,
    cost: u32,

    fn decode(vm: *Vm, c: *const heap_mod.Code) ?EntryGuard {
        const b = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
        assert(b.len > 0);
        if (b[0] != @backingInt(Op.get_loc)) return null;
        const imm = bc.size(.get_loc);
        if (b[imm] != @backingInt(Op.push_i8)) return null;
        const cmp = imm + bc.size(.push_i8);
        const op: Op = @fromBackingInt(b[cmp]);
        switch (op) {
            .lt, .le, .gt, .ge => {},
            else => return null,
        }
        const branch = cmp + 1;
        if (b[branch] != @backingInt(Op.jump_false)) return null;
        const yes = branch + bc.size(.jump_false);
        if (b[yes] != @backingInt(Op.get_loc)) return null;
        const input = u16At(b, 1);
        const result = u16At(b, yes + 1);
        if (input >= c.nparams or result >= c.nparams) return null;
        var end = yes + bc.size(.get_loc);
        const jump = b[end] == @backingInt(Op.jump);
        if (jump) end = @intCast(@as(i64, end) + bc.size(.jump) + i32At(b, end + 1));
        if (b[end] != @backingInt(Op.ret)) return null;
        const body: u32 = @intCast(@as(i64, yes) + i32At(b, branch + 1));
        assert(body < b.len);
        return .{
            .slot = input,
            .op = op,
            .limit = @floatFromInt(@as(i8, @bitCast(b[imm + 1]))),
            .result = result,
            .body = body,
            .cost = if (jump) 2 else 1,
        };
    }
};

/// Binary numeric operations that can take an immediate in place of a stack operand.
inline fn simple(op: Op, x: f64, y: f64) ?Value {
    return switch (op) {
        .add => Value.number(x + y),
        .sub => Value.number(x - y),
        .lt => Value.boolean(x < y),
        .le => Value.boolean(x <= y),
        .gt => Value.boolean(x > y),
        .ge => Value.boolean(x >= y),
        else => null,
    };
}

/// Moves `pc` past instruction `op` and returns the next one. Straight-line code ends within
/// the code, and every jump and call spends fuel, so `fast` needs no count of its own.
inline fn advance(bytes: []const u8, pc: *u32, op: Op) Op {
    pc.* += bc.size(op);
    assert(pc.* < bytes.len);
    return @fromBackingInt(bytes.ptr[pc.*]);
}

/// The u16 operand at `at`, which the verifier placed inside `bytes`.
inline fn u16At(bytes: []const u8, at: u32) u16 {
    assert(at + 2 <= bytes.len);
    return std.mem.readInt(u16, bytes.ptr[at..][0..2], .little);
}

/// The i32 operand at `at`, which the verifier placed inside `bytes`.
inline fn i32At(bytes: []const u8, at: u32) i32 {
    assert(at + 4 <= bytes.len);
    return std.mem.readInt(i32, bytes.ptr[at..][0..4], .little);
}

/// The code flags of a closure whose call `fast` leaves to `step`: its frame allocates, binds
/// `this`, or throws on entry.
const inline_call_excluded: u16 = vm_mod.code_async | vm_mod.code_rest | vm_mod.code_class |
    vm_mod.code_generator | vm_mod.code_async_gen | vm_mod.code_arguments |
    vm_mod.code_sloppy_this;

/// `toBool`, with the booleans a comparison leaves tested before the call.
inline fn truthy(vm: *Vm, v: Value) bool {
    if (v == .true) return true;
    if (v == .false) return false;
    return vm_mod.toBool(vm, v);
}

/// Fills frame `f`'s code cache from its code cell, for the heap as it is until the next
/// collection.
fn cacheCode(vm: *Vm, f: *vm_mod.Frame) void {
    const c = vm.heap.code(f.code);
    assert(c.consts != 0);
    // The bytecode and the constants are raw cells, whose payload starts after the header.
    assert(vm.heap.header(c.code).kind == .raw);
    f.cached_code = c.code + 16;
    f.cached_len = vm.heap.header(c.code).len;
    f.cached_consts = c.consts + 16;
    f.epoch = vm.collections;
    assert(f.cached_len > 0);
}

/// The bytecode of frame `f`, from the cache `cacheCode` filled.
fn cachedCode(vm: *Vm, f: *const vm_mod.Frame) []const u8 {
    assert(f.epoch == vm.collections);
    return vm.heap.bytes[f.cached_code..][0..f.cached_len];
}

/// The constants of frame `f`, from the cache `cacheCode` filled.
fn cachedConsts(vm: *Vm, f: *const vm_mod.Frame) [*]const Value {
    assert(f.epoch == vm.collections);
    return @ptrCast(@alignCast(vm.heap.bytes.ptr + f.cached_consts));
}

/// The current frame's bytecode. The VM keeps the last lookup until the frame's code or a
/// collection changes it, since dispatch asks once per instruction.
pub fn code(vm: *Vm) []const u8 {
    const f = vm.frame();
    if (f.code == vm.code_cache.code and vm.collections == vm.code_cache.collections) {
        return vm.code_cache.bytes;
    }
    const c = vm.heap.code(f.code);
    const bytes = vm.heap.raw(u8, c.code)[0..vm.heap.header(c.code).len];
    vm.code_cache = .{ .code = f.code, .collections = vm.collections, .bytes = bytes };
    return bytes;
}

fn constant(vm: *Vm, k: u16) Value {
    const c = vm.heap.code(vm.frame().code);
    return vm.heap.raw(Value, c.consts)[k];
}

fn slot(vm: *Vm, i: u16) *Value {
    const f = vm.frame();
    assert(f.base + i < vm.sp + 1 or true);
    return &vm.stack[f.base + i];
}

fn box(vm: *Vm, v: Value) *heap_mod.Object {
    return vm.obj(v);
}

/// Runs the instruction at `pc` of `bytes`, the current frame's code.
fn step(vm: *Vm, bytes: []const u8, pc: u32) Error!void {
    const f = vm.frame();
    assert(pc == f.pc);
    assert(pc < bytes.len);
    const op: Op = @fromBackingInt(bytes[pc]);
    const next = pc + bc.size(op);
    const u: u16 = switch (bc.format(op)) {
        .u16, .u16_u8 => bc.readU16(bytes, pc + 1),
        .u8 => bytes[pc + 1],
        else => 0,
    };
    const extra: u8 = switch (bc.format(op)) {
        .u8 => bytes[pc + 1],
        .u16_u8 => bytes[pc + 3],
        else => 0,
    };
    const rel: i32 = if (bc.format(op) == .i32) bc.readI32(bytes, pc + 1) else 0;
    const target: u32 = @intCast(@as(i64, next) + rel);
    switch (op) {
        .nop, .skip2, .debugger, .this_check => {},
        .push_undefined => vm.push(.undefined),
        .push_hole => vm.push(.hole),
        .push_null => vm.push(.null),
        .push_true => vm.push(.true),
        .push_false => vm.push(.false),
        .push_i8 => vm.push(Value.number(@floatFromInt(@as(i8, @bitCast(@as(u8, @intCast(u))))))),
        .push_const => vm.push(constant(vm, u)),
        .push_resume => vm.push(Value.number(@floatFromInt(target))),
        .pop => _ = vm.pop(),
        .dup => vm.push(vm.peek(0)),
        .dup2 => {
            const a = vm.peek(1);
            const b = vm.peek(0);
            vm.push(a);
            vm.push(b);
        },
        .swap => {
            const a = vm.pop();
            const b = vm.pop();
            vm.push(a);
            vm.push(b);
        },
        .rot3 => rotate(vm, 3),
        .rot4 => rotate(vm, 4),
        .jump => return jumpTo(vm, target),
        .jump_false, .jump_true => {
            const v = vm.pop();
            if (vm_mod.toBool(vm, v) == (op == .jump_true)) return jumpTo(vm, target);
        },
        .jump_false_keep, .jump_true_keep => {
            if (vm_mod.toBool(vm, vm.peek(0)) == (op == .jump_true_keep)) return jumpTo(vm, target);
        },
        .jump_nullish_keep => if (vm.peek(0).isNullish()) return jumpTo(vm, target),
        .jump_not_nullish_keep => if (!vm.peek(0).isNullish()) return jumpTo(vm, target),
        .jump_not_undefined => if (vm.peek(0) != .undefined) return jumpTo(vm, target),
        .jump_nullish_undefined => if (vm.peek(0).isNullish()) {
            vm.stack[vm.sp - 1] = .undefined;
            return jumpTo(vm, target);
        },
        .ret => return doReturn(vm, vm.peek(0)),
        .call, .call_method, .new => return call(vm, @intCast(u), op == .call_method, op == .new, next),
        .call_spread, .new_spread => return callSpread(vm, op == .new_spread, next),
        .await => return doAwait(vm, next),
        .gen_start => return generator.start(vm, next),
        .yield => return generator.yieldValue(vm, next),
        .throw => return vm.throwValue(vm.peek(0)),
        .try_begin, .try_finally => {
            if (vm.nh >= vm.handlers.len) return vm.throwError(vm.realm.range_error, "too many nested try blocks");
            vm.handlers[vm.nh] = .{ .kind = if (op == .try_finally) .finally else .catch_, .pc = target, .sp = vm.sp };
            vm.nh += 1;
        },
        .try_end => {
            assert(vm.nh > f.handlers);
            vm.nh -= 1;
        },
        .finally_end => return finallyEnd(vm, next),
        .make_class, .define_member, .define_member_elem, .set_fields, .super_call => {
            if (try members.op(vm, op, u, extra, next)) return;
        },
        .super_call_spread, .super_done, .get_super, .get_private, .set_private => {
            if (try members.op(vm, op, u, extra, next)) return;
        },
        .define_private, .has_private, .define_private_accessor, .new_private, .set_home => {
            if (try members.op(vm, op, u, extra, next)) return;
        },
        // Numbers take these paths without leaving the loop. Other operands go to `ops`.
        .get_loc => {
            const v = vm.stack[f.base + u];
            if (v == .hole) return ops.uninitialized(vm, u);
            vm.push(v);
        },
        .set_loc => vm.stack[f.base + u] = vm.pop(),
        .add, .sub, .lt, .le, .gt, .ge, .to_numeric, .inc, .dec => if (!numeric(vm, op)) {
            if (try ops.op(vm, op, u, target, next)) return;
        },
        .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => if (!numeric(vm, op)) {
            if (try ops.op(vm, op, u, target, next)) return;
        },
        else => if (try ops.op(vm, op, u, target, next)) return,
    }
    vm.frame().pc = next;
}

/// Runs `op` when its operands are numbers, and returns false otherwise.
fn numeric(vm: *Vm, op: Op) bool {
    const b = vm.peek(0);
    if (!b.isNumber()) return false;
    const y = b.asNumber();
    switch (op) {
        .to_numeric => return true,
        .inc => vm.stack[vm.sp - 1] = Value.number(y + 1),
        .dec => vm.stack[vm.sp - 1] = Value.number(y - 1),
        else => {
            const a = vm.peek(1);
            if (!a.isNumber()) return false;
            const x = a.asNumber();
            vm.sp -= 1;
            vm.stack[vm.sp - 1] = simple(op, x, y) orelse Value.number(ops.numeric(op, x, y));
        },
    }
    assert(vm.sp > 0);
    return true;
}

/// The own data property `key` of plain object `base`, which `fast` reads without the
/// prototype chain, or null when `step` must run the full lookup. It first tries the index
/// where `findOwn` last found the key, which objects of one shape share.
fn ownData(vm: *Vm, base: Value, key: Value) callconv(heap_mod.hot) ?Value {
    if (!base.isObject()) return null;
    const at = base.payload();
    const o = vm.heap.obj(at);
    if (o.class != .plain) {
        if (o.class != .array or !vm.heap.strIs(key.payload(), "length")) return null;
        return Value.number(@floatFromInt(o.b));
    }
    if (o.bits & heap_mod.is_arguments != 0) return null;
    assert(key.isString() or key.isSymbol());
    const guess = vm.own_cache[vm_mod.ownSlot(key.payload())];
    if (o.props != 0 and guess < o.count) {
        const all: [*]const heap_mod.Prop = @ptrCast(@alignCast(&vm.heap.bytes[o.props + 16]));
        const p = all[guess];
        const plain = p.flags & (vm_mod.prop_accessor | vm_mod.prop_private) == 0;
        if (p.key == key.payload() and plain) return p.value;
    }
    return ownDataScan(vm, at, key);
}

/// Data property `key` of `base` through a prototype chain of plain objects, arrays, and
/// String objects, as `lookup` finds it, or null when `step` must run the full lookup. A primitive
/// string starts at String.prototype. The keys those classes answer outside their property
/// tables, `length` and array indices, and every key that starts with a digit, take `step`.
/// `protoData` for the key constant of the instruction at `pc`. When the key matches a property
/// key held in another cell, a constant of code above the realm takes that cell, so later
/// lookups match by offset. Strings are immutable, so the two cells are interchangeable.
fn inherited(vm: *Vm, f: *vm_mod.Frame, bytes: []const u8, pc: u32, base: Value) ?Value {
    assert(f.epoch == vm.collections);
    const consts: [*]Value = @ptrCast(@alignCast(vm.heap.bytes.ptr + f.cached_consts));
    const entry = &consts[u16At(bytes, pc + 1)];
    const site = &vm.sites[(f.cached_code *% 0x9E3779B1 +% pc *% 0x85EBCA6B) >> 24];
    const start: u32 = if (base.isObject()) base.payload() else vm.realm.string;
    const same = site.code == f.cached_code and site.pc == pc and site.epoch == vm.collections;
    if (same and site.start == start and (base.isObject() or base.isString())) {
        if (siteValue(vm, site)) |v| return v;
    }
    var found: Found = .{};
    const v = protoData(vm, base, entry.*, &found) orelse return null;
    const key = found.key;
    assert(key == 0 or vm.heap.strEql(key, entry.payload()));
    const moved = key != 0 and key != entry.payload();
    if (moved and f.cached_consts >= vm.pinned) entry.* = Value.string(key);
    // A key found on the start object, or on its prototype when the start has no own key that
    // could shadow it, stays found until those two objects change (`siteValue`).
    const near = found.holder == start or
        (found.holder == vm.heap.obj(start).proto and vm.heap.obj(start).count == 0);
    if (key != 0 and near) site.* = .{
        .code = f.cached_code,
        .pc = pc,
        .start = start,
        .holder = found.holder,
        .index = found.index,
        .key = key,
        .epoch = vm.collections,
    };
    return v;
}

/// The value a site's entry names, or null when the holder's entry at its index no longer has
/// its key as a data property, or the start object took an own key or another prototype.
fn siteValue(vm: *Vm, site: *const vm_mod.Site) ?Value {
    const h = vm.heap.obj(site.holder);
    if (site.index >= h.count) return null;
    const p = vm_mod.props(vm, site.holder)[site.index];
    if (p.key != site.key or p.flags & vm_mod.prop_accessor != 0 or p.value == .hole) return null;
    if (site.holder != site.start) {
        const s = vm.heap.obj(site.start);
        if (s.count != 0 or s.proto != site.holder) return null;
    }
    return p.value;
}

/// Where `protoData` found its key: the key cell, the object that holds it, and its index.
const Found = struct { key: u32 = 0, holder: u32 = 0, index: u32 = 0 };

fn protoData(vm: *Vm, base: Value, key: Value, found: *Found) ?Value {
    assert(key.isString() or key.isSymbol());
    const k = key.payload();
    if (!base.isObject() and !base.isString()) return null;
    var at: u32 = if (base.isObject()) base.payload() else vm.realm.string;
    if (key.isString()) {
        const n = vm.heap.strLen(k);
        if (n == 0) return null;
        const c = vm.heap.unit(k, 0);
        if (c >= '0' and c <= '9') return null;
        if (vm.heap.strIs(k, "length")) return null;
    }
    var depth: u32 = 0;
    while (at != 0) : (depth += 1) {
        if (depth == 64) return null;
        const o = vm.heap.obj(at);
        switch (o.class) {
            .plain => if (o.bits & heap_mod.is_arguments != 0) return null,
            .array => {},
            .box => if (!o.value.isString()) return null,
            else => return null,
        }
        if (vm_mod.findOwn(vm, at, k)) |i| {
            const p = vm_mod.props(vm, at)[i];
            if (p.flags & vm_mod.prop_accessor != 0) return null;
            assert(p.value != .hole);
            found.* = .{ .key = p.key, .holder = at, .index = i };
            return p.value;
        }
        at = o.proto;
    }
    assert(depth <= 64);
    return .undefined;
}

/// The global data property `key` when `findOwn`'s cached slot already holds it, as `getGlobal`
/// reads it, or null when `step` must run the full lookup. An accessor also takes `step`.
fn globalData(vm: *Vm, key: Value) callconv(heap_mod.hot) ?Value {
    assert(key.isString());
    assert(vm.realm.global != 0);
    const all = vm_mod.props(vm, vm.realm.global);
    const guess = vm.own_cache[vm_mod.ownSlot(key.payload())];
    if (guess >= all.len) return null;
    const p = all[guess];
    if (p.flags & (vm_mod.prop_accessor | vm_mod.prop_private) != 0) return null;
    if (!vm.heap.strEql(p.key, key.payload())) return null;
    return p.value;
}

fn ownDataScan(vm: *Vm, at: u32, key: Value) ?Value {
    const i = vm_mod.findOwn(vm, at, key.payload()) orelse return null;
    const p = vm_mod.props(vm, at)[i];
    if (p.flags & vm_mod.prop_accessor != 0) return null;
    assert(p.value != .hole);
    return p.value;
}

/// The slot of the element number `k` names in array `base`'s buffer, when one is present, or
/// null when `step` must run the full read or write.
fn elementSlot(vm: *Vm, base: Value, k: Value) callconv(heap_mod.hot) ?*Value {
    if (!base.isObject() or !k.isNumber()) return null;
    const o = vm.obj(base);
    if (o.class != .array) return null;
    const x = k.asNumber();
    if (!(x >= 0 and x < @as(f64, @floatFromInt(o.b)))) return null;
    const i: u32 = @intFromFloat(x);
    if (@as(f64, @floatFromInt(i)) != x) return null;
    assert(i < o.c);
    // The element buffer holds `o.c` values, and `i` is below the length `o.b`, at most `o.c`.
    const elems: [*]Value = @ptrCast(@alignCast(&vm.heap.bytes[o.a + 16]));
    const s = &elems[i];
    if (s.* == .hole) return null;
    return s;
}

/// Where `nativeCall` leaves `fast`: its pc and stack top, and how it stops, or null to go on.
const NativeOut = struct { pc: u32, sp: u32, exit: ?Exit };

/// A `call` or `call_method` of native `callee` at `pc`, as `step` runs it (`builtins.callNative`).
/// A special or a proxy path, a collection, or a conversion goes back to `step`, and a throw to
/// `run`'s unwind. It is its own function so the call stays out of `fast`'s registers.
noinline fn nativeCall(vm: *Vm, f: *vm_mod.Frame, callee: Value, op: Op, pc: u32, sp: u32) NativeOut {
    const stay: NativeOut = .{ .pc = pc, .sp = sp, .exit = .step };
    if (!builtins.plainNative(vm.obj(callee).a)) return stay;
    if (vm.fuel == 0) return .{ .pc = pc, .sp = sp, .exit = .out_of_fuel };
    const bytes = cachedCode(vm, f);
    const argc: u32 = bytes.ptr[pc + 1];
    const fn_at = sp - argc - 1;
    assert(vm.stack[fn_at] == callee);
    const ret_sp = if (op == .call_method) fn_at - 1 else fn_at;
    const this: Value = if (op == .call_method) vm.stack[ret_sp] else .undefined;
    // `step` would meet the call with its pc and the arguments on the stack.
    f.pc = pc;
    vm.sp = sp;
    const depth = vm.fp;
    const fuel = .{ vm.fuel, vm.fuel_overdraft, vm.fuel_charged };
    vm.fuel -= 1;
    const next = pc + bc.size(op);
    builtins.invoke(vm, callee, this, ret_sp, fn_at + 1, argc, false, next, threaded) catch |err| {
        if (err == error.Throw) return .{ .pc = pc, .sp = sp, .exit = .thrown };
        // A collection or a conversion runs the call again through `step`, which spends the
        // fuel then, as `run` puts it back for a step of its own.
        vm.fuel, vm.fuel_overdraft, vm.fuel_charged = fuel;
        return stay;
    };
    // What `run` clears after a step that completes.
    if (vm.realm.converted != 0) forget(vm, depth, pc);
    vm.gc_retry = false;
    vm.heap.inject_hold = false;
    // A native that redirected to JavaScript entered its frame, which `step` runs.
    if (vm.fp != depth) return .{ .pc = vm.frame().pc, .sp = vm.sp, .exit = .step };
    return .{ .pc = f.pc, .sp = vm.sp, .exit = null };
}

/// Element `k` of array `base`, read from its buffer, or null.
fn element(vm: *Vm, base: Value, k: Value) callconv(heap_mod.hot) ?Value {
    const s = elementSlot(vm, base, k) orelse return null;
    return s.*;
}

/// The slot `base[k] = v` replaces in an unlocked array, or null. A locked array's elements may
/// be read-only, so its writes take `step`.
fn writableElement(vm: *Vm, base: Value, k: Value) callconv(heap_mod.hot) ?*Value {
    const s = elementSlot(vm, base, k) orelse return null;
    if (vm.obj(base).lock != 0) return null;
    return s;
}

fn jumpTo(vm: *Vm, target: u32) void {
    vm.frame().pc = target;
}

/// Moves the top value under the `n - 1` values below it.
fn rotate(vm: *Vm, n: u32) void {
    assert(vm.sp >= n);
    const top = vm.stack[vm.sp - 1];
    var i: u32 = vm.sp - 1;
    while (i > vm.sp - n) : (i -= 1) vm.stack[i] = vm.stack[i - 1];
    vm.stack[vm.sp - n] = top;
}

/// Calls the function on the stack with `argc` arguments: `[fn, args]`, or `[this, fn, args]`
/// for a method, and sets the caller's pc to `next` when the call returns.
pub fn call(vm: *Vm, argc: u32, has_this: bool, is_new: bool, next: u32) Error!void {
    const fn_at = vm.sp - argc - 1;
    const ret_sp = if (has_this) fn_at - 1 else fn_at;
    const callee = vm.stack[fn_at];
    const this: Value = if (has_this) vm.stack[ret_sp] else .undefined;
    if (!vm_mod.isCallable(vm, callee)) {
        // quickjs-ng names a constructor only when the callee is an object.
        if (is_new and callee.isObject()) return vm.throwType("not a constructor", .{});
        return vm.throwType("not a function", .{});
    }
    const o = vm.obj(callee);
    if (o.class == .native) {
        return builtins.callNative(vm, callee, this, ret_sp, fn_at + 1, argc, is_new, next);
    }
    if (o.class == .proxy) return callProxy(vm, callee, this, ret_sp, fn_at + 1, argc, is_new, next);
    if (is_new) return construct(vm, callee, callee, ret_sp, fn_at + 1, argc, next);
    try enter(vm, callee, this, ret_sp, fn_at + 1, argc, 0);
    // The caller resumes after the call once the callee returns.
    vm.frames[vm.fp - 2].pc = next;
    // quickjs-ng throws this inside the constructor's frame, so its stack names the class.
    if (vm.heap.code(o.a).flags & vm_mod.code_class != 0) {
        return vm.throwType("class constructors must be invoked with 'new'", .{});
    }
}

/// Calls or constructs proxy `p` through `builtins.js`'s `proxyCall` or `proxyConstruct`, with
/// its `argc` arguments, which start at stack index `args`, as an array.
fn callProxy(vm: *Vm, p: Value, this: Value, ret_sp: u32, args: u32, argc: u32, is_new: bool, next: u32) Error!void {
    assert(vm.obj(p).class == .proxy);
    const list = try vm.newArray(argc);
    @memcpy(vm.elements(list), vm.stack[args..][0..argc]);
    const name = if (is_new) "proxyConstruct" else "proxyCall";
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key(name));
    const call_args = if (is_new) [_]Value{ p, list, p } else [_]Value{ p, this, list };
    return invoke(vm, f, .undefined, &call_args, ret_sp, next, 0);
}

/// `new callee(args)` for a closure, with `new_target` naming the prototype of a base class's
/// object. The `argc` arguments start at stack index `args`, and the result lands at `ret_sp`.
/// It allocates before it pushes a frame, so a collection can run the instruction again.
pub fn construct(vm: *Vm, callee: Value, new_target: Value, ret_sp: u32, args: u32, argc: u32, next: u32) Error!void {
    const flags = vm.heap.code(vm.obj(callee).a).flags;
    if (!vm_mod.isConstructorCode(flags)) {
        if (flags & vm_mod.code_named == 0) return vm.throwType("not a constructor", .{});
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        vm.heap.writeUtf8(vm.heap.code(vm.obj(callee).a).name, &w) catch {};
        return vm.throwType("{s} is not a constructor", .{w.buffered()});
    }
    const derived = flags & vm_mod.code_derived != 0;
    var this: Value = .hole;
    if (!derived) {
        const proto = try vm_mod.getProp(vm, new_target, try vm.key("prototype"));
        const parent = if (proto.isObject()) proto.payload() else vm.realm.object;
        this = try vm.newObject(parent, .plain);
    }
    const init = vm.obj(callee).d;
    try enter(vm, callee, this, ret_sp, args, argc, vm_mod.flag_construct);
    vm.frame().new_target = new_target;
    vm.frames[vm.fp - 2].pc = next;
    if (derived or init == 0) return;
    try enter(vm, Value.object(init), this, vm.sp, vm.sp, 0, vm_mod.flag_discard);
}

/// Calls `f` on `this` with `args`, its result landing at stack index `ret_sp` unless `flags`
/// holds `flag_discard`, and the caller resuming at `next`. For getters and setters.
pub fn invoke(vm: *Vm, callee: Value, receiver: Value, list: []const Value, ret_sp: u32, next: u32, flags: u8) Error!void {
    assert(list.len <= 4);
    var f = callee;
    var this = receiver;
    var buf: [4]Value = undefined;
    var args = list;
    // A bound function calls its target with its own `this` and its arguments first.
    var depth: u32 = 0;
    while (vm.obj(f).class == .native and builtins.special(vm.obj(f).a) == .bound) : (depth += 1) {
        if (depth >= max_bound_depth) return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
        const data = vm.elements(vm.obj(f).value);
        const bound = data[2..];
        if (bound.len + args.len > buf.len) return vm.throwError(vm.realm.range_error, "too many arguments");
        var joined: [4]Value = undefined;
        @memcpy(joined[0..bound.len], bound);
        @memcpy(joined[bound.len..][0..args.len], args);
        const n = bound.len + args.len;
        @memcpy(buf[0..n], joined[0..n]);
        args = buf[0..n];
        f = data[0];
        this = data[1];
    }
    if (vm.obj(f).class == .native) {
        if (builtins.special(vm.obj(f).a)) |s| switch (s) {
            .gen_next, .gen_return, .gen_throw => {
                const x: Value = if (args.len > 0) args[0] else .undefined;
                const at: generator.Return = .{ .sp = ret_sp, .next = next, .listed = false };
                return generator.resumeGen(vm, this, builtins.genMode(s), x, at, flags);
            },
            else => {},
        };
        const r = try builtins.invokeNative(vm, f, this, args);
        // A native that asked for its slow path runs that JavaScript function in its place.
        if (vm.redirect == .undefined) {
            vm.sp = ret_sp;
            if (flags & vm_mod.flag_discard == 0) vm.push(r);
            vm.frame().pc = next;
            return;
        }
        f = vm.redirect;
        vm.redirect = .undefined;
        assert(vm.obj(f).class == .closure);
    }
    if (ret_sp + args.len + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    var scratch: [4]Value = undefined;
    @memcpy(scratch[0..args.len], args);
    var saved: [4]Value = undefined;
    @memcpy(saved[0..args.len], vm.stack[ret_sp..][0..args.len]);
    const sp = vm.sp;
    @memcpy(vm.stack[ret_sp..][0..args.len], scratch[0..args.len]);
    vm.sp = ret_sp + @as(u32, @intCast(args.len));
    // A frame that needs a collection runs the caller's instruction again, which reads the
    // slots the arguments took.
    enter(vm, f, this, ret_sp, ret_sp, @intCast(args.len), flags) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            @memcpy(vm.stack[ret_sp..][0..args.len], saved[0..args.len]);
            vm.sp = sp;
        }
        return err;
    };
    vm.frames[vm.fp - 2].pc = next;
}

/// The longest chain of bound functions an accessor or iterator call unwraps.
const max_bound_depth = 64;

/// Pushes a frame for closure `callee` whose `argc` arguments start at stack index `args`.
pub fn enter(vm: *Vm, callee: Value, this: Value, ret_sp: u32, args: u32, argc: u32, flags: u8) Error!void {
    if (vm.obj(callee).class == .proxy) return enterProxy(vm, callee, this, ret_sp, args, argc, flags);
    const o = vm.obj(callee);
    const c = vm.heap.code(o.a);
    const nslots: u32 = c.nslots;
    if (vm.fp >= vm.frames.len or args + nslots + c.stack + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    // A dynamic function in sloppy mode binds a nullish `this` to the global object and a
    // primitive one to its box (ECMA-262 10.2.1.2, OrdinaryCallBindThis).
    const sloppy = c.flags & vm_mod.code_sloppy_this != 0 and !this.isObject() and this != .hole;
    const bound_this: Value = if (!sloppy) this else if (this.isNullish())
        Value.object(vm.realm.global)
    else
        try vm_mod.box(vm, this);
    var rest: Value = .undefined;
    const has_rest = c.flags & 4 != 0;
    if (has_rest) {
        const first = c.nparams - 1;
        const n = if (argc > first) argc - first else 0;
        rest = try vm.newArray(n);
        @memcpy(vm.elements(rest), vm.stack[args + first ..][0..n]);
    }
    const args_obj: Value = if (c.flags & vm_mod.code_arguments != 0)
        try builtins.argumentsObject(vm, vm.stack[args..][0..argc])
    else
        .undefined;
    var promise_at: u32 = 0;
    if (c.flags & 1 != 0) promise_at = (try promise.create(vm)).payload();
    const derived: u32 = if (flags & (vm_mod.flag_job | vm_mod.flag_executor) != 0) vm.pending_derived else 0;
    var i: u32 = argc;
    while (i < nslots) : (i += 1) vm.stack[args + i] = if (i < c.nparams) .undefined else .hole;
    vm.sp = args + nslots;
    vm.frames[vm.fp] = .{
        .closure = callee.payload(),
        .code = o.a,
        .pc = 0,
        .base = args,
        .ret_sp = ret_sp,
        .this = bound_this,
        .rest = rest,
        .promise = promise_at,
        .derived = derived,
        .handlers = vm.nh,
        .via = vm.via,
        .args = args_obj,
        .flags = flags,
    };
    vm.fp += 1;
}

/// `enter` for a callable proxy, as a callback or a getter reaches one: rewrites its arguments
/// as `[p, this, list]` and enters `builtins.js`'s `proxyCall` in their place.
fn enterProxy(vm: *Vm, p: Value, this: Value, ret_sp: u32, args: u32, argc: u32, flags: u8) Error!void {
    assert(flags & vm_mod.flag_construct == 0);
    if (args + 3 >= vm.stack.len) return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    const list = try vm.newArray(argc);
    @memcpy(vm.elements(list), vm.stack[args..][0..argc]);
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("proxyCall"));
    vm.stack[args] = p;
    vm.stack[args + 1] = this;
    vm.stack[args + 2] = list;
    vm.sp = args + 3;
    return enter(vm, f, .undefined, ret_sp, args, 3, flags);
}

fn callSpread(vm: *Vm, is_new: bool, next: u32) Error!void {
    const list = vm.peek(0);
    assert(list.isObject());
    const n = vm.obj(list).b;
    if (vm.sp + n + 16 >= vm.stack.len) return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    _ = vm.pop();
    @memcpy(vm.stack[vm.sp..][0..n], vm.elements(list));
    vm.sp += n;
    // A call that needs a collection runs this instruction again, which reads the list.
    call(vm, n, !is_new, is_new, next) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.sp -= n;
            vm.push(list);
        }
        return err;
    };
}

/// Returns `value` from the current frame, through any `finally` blocks of the frame.
pub fn doReturn(vm: *Vm, value: Value) Error!void {
    const f = vm.frame();
    var guard: u32 = 0;
    while (findFinally(vm, f)) |h| : (guard += 1) {
        assert(guard < vm.handlers.len);
        const handler = vm.handlers[h];
        if (handler.kind == .iter) {
            if (try closeOnReturn(vm, h, value)) return;
            continue;
        }
        vm.nh = h;
        vm.sp = handler.sp;
        vm.push(value);
        vm.push(Value.number(2));
        f.pc = handler.pc;
        return;
    }
    const completion_value = if (f.flags & vm_mod.flag_generator != 0) try generator.complete(vm, value) else value;
    if (f.flags & vm_mod.flag_rethrow != 0) {
        // An iterator's `return` ran while an exception unwound: the exception goes on.
        finishFrame(vm, completion_value);
        return vm.throwValue(vm.pop());
    }
    if (f.flags & vm_mod.flag_generator != 0) return finishFrame(vm, completion_value);
    var completion = value;
    if (isAsync(vm, f.*)) {
        try promise.resolve(vm, Value.object(f.promise), value);
        completion = Value.object(f.promise);
    }
    if (f.derived != 0 and f.flags & vm_mod.flag_job != 0) {
        try promise.resolve(vm, Value.object(f.derived), completion);
    }
    // A constructor's result is the object it returned, or else its `this`.
    if (f.flags & vm_mod.flag_construct != 0 and !value.isObject()) {
        const derived = f.code != 0 and vm.heap.code(f.code).flags & vm_mod.code_derived != 0;
        if (derived and value != .undefined) {
            return vm.throwType("derived class constructor must return an object or undefined", .{});
        }
        if (f.this == .hole) return vm.throwError(vm.realm.reference_error, "this is not initialized");
        return finishFrame(vm, f.this);
    }
    finishFrame(vm, value);
}

pub fn isAsync(vm: *Vm, f: Frame) bool {
    return f.code != 0 and vm.heap.code(f.code).flags & 1 != 0;
}

/// The index of the frame's innermost handler that a `return` runs: a `finally`, or an
/// iterator to close.
fn findFinally(vm: *Vm, f: *const Frame) ?u32 {
    var h = vm.nh;
    while (h > f.handlers) {
        h -= 1;
        if (vm.handlers[h].kind != .catch_) return h;
    }
    return null;
}

/// Closes the iterator of `iter` handler `h` while the frame returns `value`. Returns true
/// when its `return` runs in a frame, after which the instruction that returned runs again.
fn closeOnReturn(vm: *Vm, h: u32, value: Value) Error!bool {
    const handler = vm.handlers[h];
    assert(handler.kind == .iter);
    const m = try protocol.returnMethod(vm, handler.sp);
    vm.nh = h;
    if (m == .undefined) return false;
    const f = vm.frame();
    const at_finally_end = code(vm)[f.pc] == @backingInt(Op.finally_end);
    assert(at_finally_end or code(vm)[f.pc] == @backingInt(Op.ret));
    // Keep the record and the slot, then what the instruction reads again.
    vm.sp = handler.sp + 2;
    vm.push(value);
    if (at_finally_end) vm.push(Value.number(2));
    protocol.closeForReturn(vm, handler.sp, m, f.pc) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) vm.nh = h + 1;
        return err;
    };
    return true;
}

/// Pops the current frame and delivers its completion `value` to whoever entered it.
pub fn finishFrame(vm: *Vm, value: Value) void {
    const f = vm.frame().*;
    vm.nh = f.handlers;
    vm.sp = f.ret_sp;
    vm.fp -= 1;
    const is_async = isAsync(vm, f);
    if (f.flags & (vm_mod.flag_job | vm_mod.flag_discard) != 0) return;
    if (f.flags & vm_mod.flag_executor != 0) return vm.push(Value.object(f.derived));
    if (is_async) {
        if (f.flags & vm_mod.flag_resumed != 0) return;
        return vm.push(Value.object(f.promise));
    }
    vm.push(value);
}

fn finallyEnd(vm: *Vm, next: u32) Error!void {
    const kind = vm.peek(0).asNumber();
    const value = vm.peek(1);
    if (kind == 0) {
        vm.sp -= 2;
        vm.frame().pc = next;
        return;
    }
    if (kind == 1) {
        vm.sp -= 2;
        vm.frame().pc = next;
        return vm.throwValue(value);
    }
    if (kind == 2) {
        vm.sp -= 2;
        // A return that needs a collection runs this instruction again, which reads the
        // completion from the two slots it dropped.
        doReturn(vm, value) catch |err| {
            if (err == error.NeedGc or err == error.NeedJs) vm.sp += 2;
            return err;
        };
        return;
    }
    vm.sp -= 2;
    vm.frame().pc = @intFromFloat(value.asNumber());
}

/// Suspends the async frame on the value on top of the stack.
fn doAwait(vm: *Vm, next: u32) Error!void {
    const f = vm.frame();
    if (settledNow(vm, f)) |v| {
        vm.stack[vm.sp - 1] = v;
        f.pc = next;
        return;
    }
    const awaited = try promise.toPromise(vm, vm.peek(0));
    const activation = try promise.suspendFrame(vm, f, next);
    try promise.addReaction(vm, awaited, .undefined, .undefined, activation, 1);
    const fresh = vm.frame();
    // A job's handler that awaits completes the job with its promise now.
    if (fresh.derived != 0 and fresh.flags & vm_mod.flag_job != 0) {
        try promise.resolve(vm, Value.object(fresh.derived), Value.object(fresh.promise));
    }
    finishFrame(vm, .undefined);
}

/// The value an `await` resumes with at once, or null when it must suspend. A frame that a job
/// resumed is the only frame on the stack, so its suspension returns to `runJobs`. With the
/// queue empty, the job that resumes it would be the next one to run, and no other code runs
/// between. A fulfilled promise or a primitive resumes with its value then, so the frame
/// continues without the activation, the reaction, and the job (ECMA-262 27.7.5.3 Await).
fn settledNow(vm: *Vm, f: *const vm_mod.Frame) ?Value {
    if (vm.fp != 1 or f.flags != vm_mod.flag_resumed or f.derived != 0) return null;
    if (vm.job_head != vm.job_len) return null;
    const v = vm.peek(0);
    if (!v.isObject()) return v;
    const o = vm.obj(v);
    if (o.class != .promise or o.b != 1) return null;
    assert(o.value != .hole);
    return o.value;
}

/// Unwinds to the innermost handler for `vm.exception`. Returns a status when the exception
/// leaves the floor's frames.
pub fn unwind(vm: *Vm, floor: u32) ?Status {
    var exception = vm.exception;
    if (exception.isObject() and exception.payload() == vm.realm.exit_mark) {
        vm.exited = true;
        while (vm.fp > floor) finishFrameQuiet(vm);
        return .exited;
    }
    while (vm.fp > floor) {
        const f = vm.frame();
        if (vm.nh > f.handlers) {
            vm.nh -= 1;
            const h = vm.handlers[vm.nh];
            if (h.kind == .iter) {
                if (protocol.closeForThrow(vm, h.sp, exception)) return null;
                continue;
            }
            vm.sp = h.sp;
            vm.push(exception);
            if (h.kind == .finally) vm.push(Value.number(1));
            f.pc = h.pc;
            return null;
        }
        if (f.flags & vm_mod.flag_generator != 0) generator.abandon(vm);
        if (f.flags & vm_mod.flag_rethrow != 0) {
            // The iterator's `return` threw: the exception it interrupted wins.
            finishFrameQuiet(vm);
            exception = vm.pop();
            vm.exception = exception;
            continue;
        }
        if (settleAbrupt(vm, f.*, exception)) return null;
        if (f.flags & vm_mod.flag_host != 0) {
            finishFrameQuiet(vm);
            return .threw;
        }
        finishFrameQuiet(vm);
    }
    return .threw;
}

/// Ends a frame that threw where a promise takes the exception: an async function, a job, or
/// a promise executor. Returns whether it did.
fn settleAbrupt(vm: *Vm, f: Frame, exception: Value) bool {
    const is_async = isAsync(vm, f);
    const settles = f.flags & (vm_mod.flag_job | vm_mod.flag_executor) != 0 and f.derived != 0;
    if (!is_async and !settles) return false;
    // A rejection that cannot allocate its jobs lets the exception keep unwinding.
    if (is_async) {
        promise.reject(vm, Value.object(f.promise), exception) catch return false;
        if (settles and f.flags & vm_mod.flag_job != 0) {
            promise.resolve(vm, Value.object(f.derived), Value.object(f.promise)) catch return false;
        }
    } else if (!promise.executorResolved(vm, Value.object(f.derived))) {
        promise.reject(vm, Value.object(f.derived), exception) catch return false;
    }
    finishFrame(vm, .undefined);
    return true;
}

fn finishFrameQuiet(vm: *Vm) void {
    const f = vm.frame().*;
    vm.nh = f.handlers;
    vm.sp = f.ret_sp;
    vm.fp -= 1;
}
