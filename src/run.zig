//! The dispatch loop and the call, return, await, and throw paths of `src/vm.zig`. `run`
//! steps until the frame count falls back to its floor, the fuel runs out, or `exit()` runs.
//! Fuel counts each call and each jump, taken or not.
//! Each instruction reads its operands, allocates, and only then changes the stack and the pc,
//! so after `error.NeedGc` the loop collects and runs it again, and after `error.NeedJs` it
//! converts `Vm.need_value` in JavaScript and runs it again.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const regs = @import("registers.zig");
const heap_mod = @import("heap.zig");
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const ops = @import("ops.zig");
const promise = @import("promise.zig");
const frames = @import("activation.zig");
const gc = @import("gc.zig");
const members = @import("members.zig");
const protocol = @import("protocol.zig");
const generator = @import("generator.zig");
const array_loop = @import("array_loop.zig");
const typed = @import("typed.zig");

const Op = bc.Op;
const Value = heap_mod.Value;
const Vm = vm_mod.Vm;
const Frame = vm_mod.Frame;
const Error = vm_mod.Error;
const Status = vm_mod.Status;

/// Steps until the frame count returns to `floor`. A frame flagged `host` leaves its result on
/// the stack.
pub fn run(vm: *Vm, floor: u32) Status {
    defer if (vm.fp == 0) vm.selectRealm(0);
    // A resumed frame already spent a slice. Probe its first back edge rather than
    // warming up again at each fuel boundary. The decoder still checks all operands.
    var back_edges: u6 = if (vm.fp > floor and vm.frame().pc != 0) 60 else 0;
    // The collections for the interrupted instruction's retries.
    var retry: gc.Retry = .{};
    while (vm.fp > floor) {
        if (vm.realm.primary != 0) vm.selectRealm(vm.heap.obj(vm.frame().closure).pad2);
        // `fast` may enter and leave frames, so the bytecode is read again after it.
        // Retry the single interrupted instruction. Fast dispatch can otherwise run past
        // its completion and pause with a stale retry flag in the next frame.
        const portable = builtin.cpu.arch.isWasm();
        switch (if (portable or vm.gc_retry or vm.realm.primary != 0) Exit.step else fast(vm, code(vm), floor, &back_edges)) {
            .step => {},
            .collect => {
                gc.collect(vm);
                continue;
            },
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
        // Keep Wasm's common straight-line blocks separate from native threaded dispatch.
        if (portable and builtin.os.tag == .freestanding and builtin.mode == .fast and
            !vm.gc_retry and !vm.heap.inject_hold and vm.realm.primary == 0 and
            vm.realm.converted == 0 and compact_starts[bytes[pc]] and compact(vm, bytes, pc)) continue;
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
        step(vm, bytes, pc, &back_edges) catch |err| switch (err) {
            // The blocked call runs again on `proceed` and spends its fuel then. The host reads
            // the block from the cell's slots, apart from a pause on spent fuel.
            error.NeedHost => {
                vm.fuel = fuel;
                vm.fuel_overdraft = overdraft;
                vm.fuel_charged = charged;
                vm.gc_retry = false;
                assert(vm.fp == depth);
                return .out_of_fuel;
            },
            error.NeedJs => {
                // The instruction runs again once JavaScript converted the value, and spends
                // its fuel then.
                vm.fuel = fuel;
                vm.fuel_overdraft = overdraft;
                vm.fuel_charged = charged;
                // The conversion starts a separate frame with its own allocation attempts.
                vm.gc_retry = false;
                convert(vm, depth, pc) catch |e| switch (e) {
                    error.NeedGc => gc.collect(vm),
                    error.Throw => if (unwind(vm, floor)) |status| return status,
                    error.NeedJs, error.NeedHost => unreachable,
                };
                continue;
            },
            error.NeedGc => {
                if (vm.gc_retry and vm.heap.growth.grow == null) {
                    failAllocation(vm);
                    if (unwind(vm, floor)) |status| return status;
                    continue;
                }
                // One instruction can allocate more than once, so its retry on a growable heap
                // can run short again. It retries while the collection makes room.
                if (!vm.gc_retry) retry = .{};
                if (!retry.round(vm) and vm.gc_retry) {
                    failAllocation(vm);
                    if (unwind(vm, floor)) |status| return status;
                    continue;
                }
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

// Keep exception construction out of dispatch. Only allocator failures carry the tag,
// even if a guest throws an InternalError with exactly the same message.
noinline fn failAllocation(vm: *Vm) void {
    assert(vm.gc_retry);
    vm.gc_retry = false;
    const limit = vm.heap.limit;
    assert(limit <= vm.heap.bytes.len);
    vm.heap.limit = @intCast(vm.heap.bytes.len);
    defer vm.heap.limit = limit;
    vm.exception = vm.newError(vm.realm.internal_error, "out of memory") catch {
        vm.exception = Value.object(vm.realm.oom);
        return;
    };
    vm.objMut(vm.exception).a = 1;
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
    const groups = vm.elementsMut(list);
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
    vm.objMut(list).b = kept;
    if (kept == 0) vm.realm.converted = 0;
}

/// How `fast` stopped: at an instruction for `step`, out of fuel at a jump, or with a native's
/// exception pending, which `run` unwinds as it unwinds `step`'s.
const Exit = enum { step, collect, out_of_fuel, thrown };

/// Each native dispatch site reads its operands from the current instruction's window.
/// A miss leaves the PC and live register range for the portable instruction to retry.
fn fast(vm: *Vm, entry: []const u8, floor: u32, back_edges: *u6) Exit {
    var bytes = entry;
    var f = vm.frame();
    // The verifier bounds each instruction's operands and stack depth, and a frame starts only
    // with room for its depth, so the loop reads both without bounds checks.
    const stack: [*]Value = vm.stack.ptr;
    var base = f.base;
    var pc = f.pc;
    // A collection always leaves this loop. Until then the last plain closure's code and
    // frame requirements stay fixed, even if a call mutates its captured variables.
    var last: Value = .undefined;
    var last_code: u32 = 0;
    var shape: *const heap_mod.Code = undefined;
    var guard: ?EntryGuard = null;
    // Captures keep the same box until collection. Its value can change on every call.
    var owner: u32 = 0;
    var capture: u16 = 0;
    var captured: Value = .undefined;
    // Only a native or a slow instruction can change Object.prototype during dispatch.
    var absent: [32]u32 = @splat(0);
    // String cells are immutable. This table dies before a collection can reuse an offset.
    const Pair = struct { left: u32 = 0, right: u32 = 0, joined: u32 = 0 };
    var pairs: [32]Pair = @splat(.{});
    if (bytes[pc] == @backingInt(Op.ret) and f.flags != 0) return .step;
    var live: ?u32 = null;
    if (f.epoch != vm.collections) cacheCode(vm, f);
    var consts = cachedConsts(vm, f);
    defer {
        f.pc = pc;
        vm.sp = live orelse registerEnd(bytes, base, pc);
    }
    assert(pc < bytes.len);
    // A branch per instruction predicts better than one shared dispatch.
    var next: Op = @fromBackingInt(bytes.ptr[pc]);
    sw: switch (next) {
        .reg_math, .reg_pair => |form| {
            const sp = registerEnd(bytes, base, pc);
            const pair = form == .reg_pair;
            const a = stack[base + if (pair) u16At(bytes, pc + 1) else bytes.ptr[pc + 1]];
            const b = stack[base + if (pair) u16At(bytes, pc + 4) else bytes.ptr[pc + 2]];
            if (!a.isNumber() or !b.isNumber()) return .step;
            const end = pc + @as(u32, if (pair) 7 else bc.size(.reg_math));
            const op: Op = @fromBackingInt(bytes.ptr[end - 1]);
            const x = a.asNumber();
            const y = b.asNumber();
            const value = switch (op) {
                .inc => Value.number(x + 1),
                .dec => Value.number(x - 1),
                else => simple(op, x, y) orelse Value.number(ops.numeric(op, x, y)),
            };
            pc = end;
            if (bytes.ptr[pc] == @backingInt(Op.set_loc)) {
                stack[base + u16At(bytes, pc + 1)] = value;
                pc += bc.size(.set_loc);
            } else {
                stack[sp] = value;
            }
            next = @fromBackingInt(bytes.ptr[pc]);
            continue :sw next;
        },
        .get_loc => |op| {
            const sp = registerEnd(bytes, base, pc);
            const v = stack[base + u16At(bytes, pc + 1)];
            if (v == .hole) return .step;
            const at = pc + bc.size(.get_loc);
            // Keep the receiver in a register through a chain of plain data loads.
            // On a miss, materialize only the receiver of the first unresolved read.
            if (threaded and bytes.ptr[at] == @backingInt(Op.get_field)) {
                pc = at;
                var receiver = v;
                while (bytes.ptr[pc] == @backingInt(Op.get_field)) : (pc += bc.size(.get_field)) {
                    const k = &consts[u16At(bytes, pc + 1)];
                    receiver = ownData(vm, receiver, k.*, k) orelse break;
                }
                if (bytes.ptr[pc] == @backingInt(Op.set_loc)) {
                    stack[base + u16At(bytes, pc + 1)] = receiver;
                    pc += bc.size(.set_loc);
                } else {
                    stack[sp] = receiver;
                }
                next = @fromBackingInt(bytes.ptr[pc]);
                continue :sw next;
            }
            // A local and a small immediate can feed one operation without two pushes.
            const small = bytes.ptr[at] == @backingInt(Op.push_i8);
            if (threaded and (small or bytes.ptr[at] == @backingInt(Op.push_const)) and v.isNumber()) literal: {
                const end = at + @as(u32, if (small) 2 else 3);
                const y: f64 = if (small) @floatFromInt(@as(i8, @bitCast(bytes.ptr[at + 1]))) else blk: {
                    const k = consts[u16At(bytes, at + 1)];
                    if (!k.isNumber()) break :literal;
                    break :blk k.asNumber();
                };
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
                        if (bytes.ptr[pc] == @backingInt(Op.jump) and vm.fuel != 0 and i32At(bytes, pc + 1) == 0) {
                            vm.fuel -= 1;
                            pc += 5;
                        }
                    } else {
                        stack[sp] = r;
                    }
                    next = @fromBackingInt(bytes.ptr[pc]);
                    continue :sw next;
                }
            }
            stack[sp] = v;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .set_loc => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[base + u16At(bytes, pc + 1)] = stack[sp - 1];
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .push_i8 => |op| {
            const sp = registerEnd(bytes, base, pc);
            const i: i8 = @bitCast(bytes.ptr[pc + 1]);
            stack[sp] = Value.number(@floatFromInt(i));
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .push_const => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[sp] = consts[u16At(bytes, pc + 1)];
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .init_this => |op| {
            stack[base + u16At(bytes, pc + 1)] = f.this;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .push_undefined, .push_hole, .push_null, .push_true, .push_false => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[sp] = switch (op) {
                .push_undefined => .undefined,
                .push_hole => .hole,
                .push_null => .null,
                .push_true => .true,
                else => .false,
            };
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_box, .get_cap => |op| {
            const sp = registerEnd(bytes, base, pc);
            const u = u16At(bytes, pc + 1);
            const cell = if (op == .get_box) stack[base + u] else blk: {
                if (threaded and owner == f.closure and capture == u) break :blk captured;
                captured = ops.capBox(vm, u);
                owner = f.closure;
                capture = u;
                break :blk captured;
            };
            const v = vm.obj(cell).value;
            if (v == .hole) return .step;
            stack[sp] = v;
            next = advance(bytes, &pc, op);
            // A captured callee and a numeric argument share one register window. Leave
            // the call itself to dispatch, which can still pause before spending its fuel.
            if (threaded and next == .get_loc and bytes.ptr[pc + 3] == @backingInt(Op.push_i8)) {
                const input = stack[base + u16At(bytes, pc + 1)];
                if (input.isNumber()) {
                    const imm: i8 = @bitCast(bytes.ptr[pc + 4]);
                    const bin: Op = @fromBackingInt(bytes.ptr[pc + 5]);
                    if (simple(bin, input.asNumber(), @floatFromInt(imm))) |value| {
                        stack[sp + 1] = value;
                        pc += 6;
                        next = @fromBackingInt(bytes.ptr[pc]);
                    }
                }
            }
            continue :sw next;
        },
        .set_box, .set_cap, .init_box => |op| {
            const sp = registerEnd(bytes, base, pc);
            const u = u16At(bytes, pc + 1);
            const cell = if (op == .set_cap) ops.capBox(vm, u) else stack[base + u];
            const b = vm.objMut(cell);
            if (op != .init_box and b.value == .hole) return .step;
            b.value = stack[sp - 1];
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .not => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[sp - 1] = Value.boolean(!vm_mod.toBool(vm, stack[sp - 1]));
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .seq, .sne => |op| {
            const sp = registerEnd(bytes, base, pc);
            const eq = vm_mod.strictEquals(vm, stack[sp - 2], stack[sp - 1]);
            stack[sp - 2] = Value.boolean(eq == (op == .seq));
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .typeof => {
            const sp = registerEnd(bytes, base, pc);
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
            continue :sw next;
        },
        .dup => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[sp] = stack[sp - 1];
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .dup_ref => |op| {
            const sp = registerEnd(bytes, base, pc);
            if (stack[sp - 1].isObject()) return .step;
            stack[sp..][0..2].* = stack[sp - 2 ..][0..2].*;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .pop => |op| {
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .add, .sub, .lt, .le, .gt, .ge => |op| {
            const sp = registerEnd(bytes, base, pc);
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (a.isNumber() and b.isNumber()) {
                stack[sp - 2] = simple(op, a.asNumber(), b.asNumber()).?;
            } else if (threaded and op == .add and a.isString() and b.isString()) {
                if (vm.heap.inject != 0 or vm.gc_retry or vm.heap.inject_hold) return .step;
                const left = a.payload();
                const right = b.payload();
                const pair = &pairs[((left *% 0x9E3779B1) ^ (right *% 0x85EBCA6B)) >> 27];
                if (pair.left != left or pair.right != right) {
                    if (vm.heap.strLen(left) + vm.heap.strLen(right) >= 1 << 30) return .step;
                    const s = vm.heap.concat(left, right) catch return .step;
                    pair.* = .{ .left = left, .right = right, .joined = s };
                }
                stack[sp - 2] = Value.string(pair.joined);
            } else return .step;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => |op| {
            const sp = registerEnd(bytes, base, pc);
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (!a.isNumber() or !b.isNumber()) return .step;
            stack[sp - 2] = Value.number(ops.numeric(op, a.asNumber(), b.asNumber()));
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .inc, .dec, .to_numeric => |op| {
            const sp = registerEnd(bytes, base, pc);
            const v = stack[sp - 1];
            if (!v.isNumber()) return .step;
            const x = v.asNumber();
            if (op == .inc) stack[sp - 1] = Value.number(x + 1);
            if (op == .dec) stack[sp - 1] = Value.number(x - 1);
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .make_object, .make_array, .make_closure, .copy_box, .box_slot, .new_box => |op| {
            const sp = registerEnd(bytes, base, pc);
            // Leave all collection retries and injected failures to step. Neither allocation
            // can enter JS and the items stay live until the literal replaces them.
            if (!threaded or vm.heap.inject != 0 or vm.gc_retry or vm.heap.inject_hold) return .step;
            if (op == .copy_box or op == .box_slot or op == .new_box) {
                const dst = &stack[base + u16At(bytes, pc + 1)];
                const initial = switch (op) {
                    .copy_box => vm.obj(dst.*).value,
                    .box_slot => dst.*,
                    else => Value.hole,
                };
                dst.* = ops.newBox(vm, initial) catch return .step;
                next = advance(bytes, &pc, op);
                continue :sw next;
            } else if (op == .make_closure) {
                const top = vm.heap.top;
                stack[sp] = ops.makeClosure(vm, consts[u16At(bytes, pc + 1)]) catch {
                    vm.heap.top = top;
                    return .step;
                };
            } else if (op == .make_object) {
                const room = @min(bytes.ptr[pc + 1], heap_mod.max_inline);
                stack[sp] = vm.newPlainObject(vm.realm.object, room) catch return .step;
            } else {
                const start = sp - u16At(bytes, pc + 1);
                const top = vm.heap.top;
                const a = ops.literalArray(vm, stack[start..sp]) catch {
                    vm.heap.top = top;
                    return .step;
                };
                stack[start] = a;
            }
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .init_field => |op| {
            const sp = registerEnd(bytes, base, pc);
            if (!threaded) return .step;
            const object = stack[sp - 2];
            const o = vm.objMut(object);
            assert(o.props == object.payload() + heap_mod.inline_props);
            assert(o.count < vm.heap.capacity(object.payload()));
            const k = consts[u16At(bytes, pc + 1)];
            o.count += 1;
            vm_mod.propsMut(vm, object.payload())[o.count - 1] = .{
                .key = k.payload(),
                .flags = 0,
                .value = stack[sp - 1],
            };
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_field => |op| {
            const sp = registerEnd(bytes, base, pc);
            const b = stack[sp - 1];
            const k = consts[u16At(bytes, pc + 1)];
            const own = if (b.isObject()) ownData(vm, b, k, null) else if (b.isString() and vm.heap.strIs(k.payload(), "length"))
                Value.number(@floatFromInt(vm.heap.strLen(b.payload())))
            else
                inherited(vm, f, bytes, pc, b);
            stack[sp - 1] = own orelse return .step;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_global => |op| {
            const sp = registerEnd(bytes, base, pc);
            stack[sp] = globalData(vm, consts[u16At(bytes, pc + 1)]) orelse return .step;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_method => |op| {
            const sp = registerEnd(bytes, base, pc);
            const receiver = stack[sp - 1];
            if (toolMethod(vm, receiver, consts[u16At(bytes, pc + 1)])) |method| {
                stack[sp] = method;
                next = advance(bytes, &pc, op);
                continue :sw next;
            }
            const method = inherited(vm, f, bytes, pc, receiver) orelse return .step;
            const at = pc + bc.size(op);
            // A zero-argument call has no intervening evaluations. A fuel stop still
            // materializes the resolved method before the call instruction.
            if (bytes.ptr[at] == @backingInt(Op.call_method) and bytes.ptr[at + 1] == 0 and
                vm.fuel != 0 and vm.realm.converted == 0 and !vm.heap.inject_hold and
                !vm.in_native and vm.redirect == .undefined and vm_mod.denseArray(vm, receiver) and
                method.isObject() and vm.obj(method).class == .native and
                vm.obj(method).a == builtins.nativeId("Array.prototype.pop"))
            {
                const array = vm.objMut(receiver);
                if (array.lock == 0 and array.proto == vm.realm.array and array.b > 0) {
                    array.b -= 1;
                    stack[sp - 1] = vm.heap.raw(Value, array.a)[array.b];
                    vm.fuel -= 1;
                    pc = at;
                    next = advance(bytes, &pc, .call_method);
                    continue :sw next;
                }
            }
            stack[sp] = method;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .iter_next, .iter_value => |op| {
            const sp = registerEnd(bytes, base, pc);
            // A dense array uses the same source and index as get_elem. Only advance
            // after a hit. Holes, the end and user iterators still need builtinStep or userStep.
            if (!threaded) return .step;
            const index = stack[sp - 1];
            const v = element(vm, stack[sp - 2], index) orelse {
                if (vm.heap.inject != 0 or vm.realm.converted != 0) return .step;
                switch (protocol.advanceGenerator(vm, sp, pc) orelse return .step) {
                    .called => {
                        f = vm.frame();
                        cacheCode(vm, f);
                        bytes = cachedCode(vm, f);
                        consts = cachedConsts(vm, f);
                        base = f.base;
                        pc = f.pc;
                        next = @fromBackingInt(bytes.ptr[pc]);
                    },
                    .value => |item| {
                        stack[sp] = item;
                        next = advance(bytes, &pc, op);
                    },
                    .done => unreachable,
                }
                continue :sw next;
            };
            assert(!bc.polls(op));
            assert(index.isNumber());
            // A for-in list still matches a plain object's unchanged property order.
            const owner_value = vm.obj(stack[sp - 2]).value;
            if (owner_value.isObject()) {
                const i: u32 = @intFromFloat(index.asNumber());
                const props = vm_mod.props(vm, owner_value.payload());
                if (i >= props.len or !v.isString() or props[i].key != v.payload()) return .step;
            }
            stack[sp - 1] = Value.number(index.asNumber() + 1);
            stack[sp] = v;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .in => |op| {
            const sp = registerEnd(bytes, base, pc);
            _ = element(vm, stack[sp - 1], stack[sp - 2]) orelse return .step;
            stack[sp - 2] = .true;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .get_elem, .get_method_elem => |op| {
            const sp = registerEnd(bytes, base, pc);
            const receiver = stack[sp - 2];
            const key = stack[sp - 1];
            const v = if (key.isString())
                ownData(vm, receiver, key, null)
            else if (threaded and key.isNumber() and typed.isTyped(vm, receiver))
                numericElement(vm, receiver, key, null)
            else
                element(vm, receiver, key);
            const value = v orelse return .step;
            stack[sp - @as(u32, if (op == .get_elem) 2 else 1)] = value;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .set_elem => |op| {
            const sp = registerEnd(bytes, base, pc);
            const v = stack[sp - 1];
            const receiver = stack[sp - 3];
            const key = stack[sp - 2];
            if (threaded and key.isString()) {
                if (!storeData(vm, receiver, key.payload(), v, &absent)) return .step;
            } else if (threaded and key.isNumber() and typed.isTyped(vm, receiver)) {
                _ = numericElement(vm, receiver, key, v) orelse return .step;
            } else {
                const s = writableElement(vm, receiver, key) orelse return .step;
                s.* = v;
            }
            stack[sp - 3] = v;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .call, .call_method => |op| {
            const sp = registerEnd(bytes, base, pc);
            // A call of a plain closure pushes its frame here: one with no `arguments`, rest
            // parameter, or `this` to box, so entering allocates nothing and cannot fail.
            var argc: u32 = bytes.ptr[pc + 1];
            const fn_at = sp - argc - 1;
            const ret_sp = if (op == .call_method) fn_at - 1 else fn_at;
            var this: Value = if (op == .call_method) stack[ret_sp] else .undefined;
            const args = fn_at + 1;
            var callee = stack[fn_at];
            if (!callee.isObject()) return .step;
            if (op == .call_method and (toolCall(vm, ret_sp, argc) catch return .step)) {
                next = advance(bytes, &pc, op);
                continue :sw next;
            }
            // Builtin callbacks use Function.call without adding a visible native frame.
            // Borrow their argument registers without rewriting the caller on a miss.
            if (argc > 0 and op == .call_method and vm.obj(callee).class == .native and
                vm.obj(callee).a == @backingInt(builtins.Special.call) and vm.heap.code(f.code).source == 0 and
                this.isObject() and vm.obj(this).class == .closure)
            {
                callee = this;
                this = stack[args];
                argc -= 1;
            }
            if (!threaded or callee != last) {
                const o = vm.obj(callee);
                if (o.class == .native) {
                    // A primitive has no thenable lookup. Keep the promise allocation and fuel.
                    if (threaded and op == .call_method and o.a == builtins.nativeId("Promise.resolve") and
                        argc == 1 and !stack[args].isObject() and this.isObject() and
                        vm.obj(this).class == .native and vm.obj(this).a == builtins.nativeId("Promise") and
                        vm.fuel != 0 and vm.realm.converted == 0 and vm.heap.inject == 0 and
                        !vm.heap.inject_hold and !vm.in_native and vm.redirect == .undefined)
                    {
                        stack[ret_sp] = promise.toPromise(vm, stack[args]) catch return .step;
                        vm.fuel -= 1;
                        next = advance(bytes, &pc, op);
                        continue :sw next;
                    }
                    // CreateDataProperty ignores inherited setters. A hole in the destination
                    // may be filled, but an attributed index needs the full descriptor path.
                    if (o.a == builtins.nativeId("__intrinsics.createData") and argc == 3 and
                        vm.fuel != 0 and vm.realm.converted == 0 and !vm.heap.inject_hold and
                        vm.heap.inject == 0 and !vm.in_native and vm.redirect == .undefined and
                        stack[args].isObject() and
                        stack[args + 1].isNumber())
                    {
                        const array = vm.obj(stack[args]);
                        const x = stack[args + 1].asNumber();
                        if (array.class == .array and array.lock == 0 and
                            array.bits & (heap_mod.indexed | heap_mod.length_readonly) == 0 and
                            x >= 0 and x <= @as(f64, @floatFromInt(array.buffered())) and x == @trunc(x))
                        {
                            const i: u32 = @intFromFloat(x);
                            // Filling the last hole restores dense methods and their fuel cost.
                            vm_mod.setIndex(vm, stack[args], i, stack[args + 2]) catch return .step;
                            stack[ret_sp] = .true;
                            vm.fuel -= 1;
                            next = advance(bytes, &pc, op);
                            continue :sw next;
                        }
                    }
                    if (op == .call_method and vm.fuel != 0 and vm.realm.converted == 0 and
                        vm.heap.inject == 0 and !vm.heap.inject_hold and !vm.in_native and
                        vm.redirect == .undefined and this.isObject() and vm.obj(this).class == .map)
                    {
                        const result = switch (o.a) {
                            inline builtins.nativeId("Map.prototype.set"),
                            builtins.nativeId("Map.prototype.get"),
                            builtins.nativeId("Map.prototype.has"),
                            builtins.nativeId("Map.prototype.delete"),
                            => |id| builtins.table[id].f(vm, this, stack[args..sp]) catch return .step,
                            else => null,
                        };
                        if (result) |value| {
                            stack[ret_sp] = value;
                            vm.fuel -= 1;
                            next = advance(bytes, &pc, op);
                            continue :sw next;
                        }
                    }
                    if (threaded and op == .call_method and o.a == builtins.nativeId("Array.prototype.slice") and
                        vm.fuel != 0 and vm.realm.converted == 0 and vm.heap.inject == 0 and
                        !vm.heap.inject_hold and !vm.in_native and vm.redirect == .undefined)
                    {
                        for (stack[args..][0..@min(argc, 2)]) |v| {
                            if (!v.isNumber() and v != .undefined) return .step;
                        }
                        const result = @import("natives.zig").denseSlice(vm, this, stack[args..sp]) catch return .step;
                        stack[ret_sp] = result orelse return .step;
                        vm.fuel -= 1;
                        next = advance(bytes, &pc, op);
                        continue :sw next;
                    }
                    if (op == .call_method and vm.fuel != 0 and vm.realm.converted == 0 and
                        !vm.heap.inject_hold and !vm.in_native and vm.redirect == .undefined and
                        (o.a == builtins.nativeId("Array.prototype.push") or o.a == builtins.nativeId("Array.prototype.pop")))
                    {
                        const receiver = stack[fn_at - 1];
                        if (vm_mod.denseArray(vm, receiver)) {
                            const array = vm.objMut(receiver);
                            if (array.lock == 0 and array.proto == vm.realm.array) {
                                if (o.a == builtins.nativeId("Array.prototype.pop")) {
                                    if (array.b == 0) return .step;
                                    array.b -= 1;
                                    stack[fn_at - 1] = vm.heap.raw(Value, array.a)[array.b];
                                } else {
                                    if (argc == 0 or argc > array.c - array.b) return .step;
                                    if (!vm_mod.plainAppend(vm)) return .step;
                                    const items = vm.heap.rawMut(Value, array.a);
                                    if (argc == 1) {
                                        items[array.b] = stack[args];
                                    } else {
                                        @memcpy(items[array.b..][0..argc], stack[args..sp]);
                                    }
                                    array.b += argc;
                                    stack[fn_at - 1] = Value.number(@floatFromInt(array.b));
                                }
                                vm.fuel -= 1;
                                next = advance(bytes, &pc, op);
                                continue :sw next;
                            }
                        }
                    }
                    if (argc == 2 and this.isString() and stack[args].isNumber() and
                        stack[args + 1].isString() and stack[args].asNumber() <= (1 << 30) - 1 and
                        vm.fuel != 0 and vm.realm.converted == 0 and vm.heap.inject == 0 and
                        !vm.heap.inject_hold and !vm.in_native and vm.redirect == .undefined)
                    {
                        switch (o.a) {
                            inline builtins.nativeId("String.prototype.padStart"),
                            builtins.nativeId("String.prototype.padEnd"),
                            => |id| {
                                stack[ret_sp] = builtins.table[id].f(vm, this, stack[args..sp]) catch return .step;
                                vm.fuel -= 1;
                                next = advance(bytes, &pc, op);
                                continue :sw next;
                            },
                            else => {},
                        }
                    }
                    // Primitive conversions and searches cannot enter user code. Commit the
                    // destination and fuel together, after the last fallible operation.
                    if (argc == 1 and vm.fuel != 0 and vm.realm.converted == 0 and
                        !vm.heap.inject_hold and !vm.in_native and vm.redirect == .undefined)
                    {
                        const arg = stack[fn_at + 1];
                        const dst = fn_at - @as(u32, @intFromBool(op == .call_method));
                        if (o.a == builtins.nativeId("String") and arg.isNumber()) {
                            const at = pc + bc.size(op);
                            if (vm.fuel >= 2 and vm.heap.inject == 0 and bytes.ptr[at] == @backingInt(Op.get_method)) {
                                if (paddedNumber(vm, f, bytes, at, arg.asNumber())) |value| {
                                    stack[dst] = value;
                                    vm.fuel -= 2;
                                    pc = at + 10;
                                    next = @fromBackingInt(bytes.ptr[pc]);
                                    continue :sw next;
                                }
                            }
                            const str = vm_mod.numberString(vm, arg.asNumber()) catch return .step;
                            stack[dst] = Value.string(str);
                            vm.fuel -= 1;
                            next = advance(bytes, &pc, op);
                            continue :sw next;
                        }
                        if (o.a == builtins.nativeId("String.prototype.includes") and
                            arg.isString() and op == .call_method and stack[dst].isString())
                        {
                            const find = @import("strings.zig").find;
                            stack[dst] = Value.boolean(find(vm, stack[dst].payload(), arg.payload(), 0) != null);
                            vm.fuel -= 1;
                            next = advance(bytes, &pc, op);
                            continue :sw next;
                        }
                    }
                    if (threaded and op == .call_method and o.a == @backingInt(builtins.Special.gen_next) and
                        vm.fuel != 0 and !vm.in_native and vm.realm.converted == 0)
                    {
                        const at: generator.Return = .{ .sp = fn_at - 1, .next = pc + bc.size(op), .listed = true };
                        const x = if (argc == 0) Value.undefined else stack[fn_at + 1];
                        if (generator.nextFrame(vm, stack[at.sp], x, at)) {
                            vm.fuel -= 1;
                            f = vm.frame();
                            cacheCode(vm, f);
                            bytes = cachedCode(vm, f);
                            consts = cachedConsts(vm, f);
                            base = f.base;
                            pc = f.pc;
                            next = @fromBackingInt(bytes.ptr[pc]);
                            continue :sw next;
                        }
                    }
                    absent = @splat(0);
                    const r = nativeCall(vm, f, callee, op, pc, sp);
                    pc = r.pc;
                    if (r.exit) |e| {
                        live = r.sp;
                        f = vm.frame();
                        return e;
                    }
                    next = @fromBackingInt(bytes.ptr[pc]);
                    continue :sw next;
                }
                if (o.class != .closure) return .step;
                shape = vm.heap.code(o.a);
                if (shape.flags & inline_call_excluded != 0) return .step;
                last = callee;
                last_code = o.a;
                if (threaded) guard = EntryGuard.decode(vm, shape);
            }
            const c = shape;
            // Keep short traces intact. Deep calls share portable dispatch's frame reuse.
            if (vm.fp >= 32 and returnsCall(bytes, pc + bc.size(op))) return .step;
            if (vm.fp >= vm.frames.len) return .step;
            if (args + c.nslots + c.stack + 16 >= vm.stack.len) return .step;
            if (vm.fuel == 0) return .out_of_fuel;
            vm.fuel -= 1;
            // A guard that returns an argument needs neither locals nor a call frame.
            var start: u32 = 0;
            if (threaded) if (guard) |g| {
                const offset = args + @as(u32, @intFromBool(callee != stack[fn_at]));
                if (g.slot < argc and vm.fuel >= g.cost and stack[offset + g.slot].isNumber()) {
                    if (simple(g.op, stack[offset + g.slot].asNumber(), g.limit).? == .true) {
                        vm.fuel -= g.cost;
                        stack[ret_sp] = if (g.result < argc) stack[offset + g.result] else .undefined;
                        next = advance(bytes, &pc, op);
                        continue :sw next;
                    }
                    vm.fuel -= 1;
                    start = g.body;
                }
            };
            if (callee != stack[fn_at]) {
                @memmove(stack[args..][0..argc], stack[args + 1 .. sp]);
                stack[ret_sp] = this;
                stack[fn_at] = callee;
            }
            var i: u32 = argc;
            while (i < c.nslots) : (i += 1) {
                stack[args + i] = if (i < c.nparams) .undefined else .hole;
            }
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
            pc = start;
            next = @fromBackingInt(bytes.ptr[pc]);
            continue :sw next;
        },
        .await => |op| {
            const dst = registerEnd(bytes, base, pc) - 1;
            assert(!bc.polls(op));
            if (vm.realm.converted != 0 or vm.heap.inject_hold) return .step;
            stack[dst] = settledNow(vm, f, stack[dst]) orelse return .step;
            next = advance(bytes, &pc, op);
            continue :sw next;
        },
        .yield => {
            const sp = registerEnd(bytes, base, pc);
            if (!threaded or f.flags != vm_mod.flag_generator or vm.fp - 1 <= floor or
                vm.heap.inject != 0 or vm.realm.converted != 0) return .step;
            f.pc = pc;
            vm.sp = sp;
            const caller = &vm.frames[vm.fp - 2];
            if (caller.epoch != vm.collections) cacheCode(vm, caller);
            const parent = cachedCode(vm, caller);
            const pending: Op = @fromBackingInt(parent[caller.pc]);
            if ((pending == .iter_next or pending == .iter_value) and
                f.ret_sp + 1 == registerEnd(parent, caller.base, caller.pc) and
                (protocol.directYield(vm, pc + bc.size(.yield), sp - 1) catch return .step))
            {
                f = caller;
                bytes = parent;
                consts = cachedConsts(vm, f);
                base = f.base;
                pc = f.pc;
                next = advance(bytes, &pc, pending);
                continue :sw next;
            }
            generator.yieldValue(vm, pc + bc.size(.yield), sp - 1) catch |err| switch (err) {
                error.NeedGc => return .step,
                error.Throw, error.NeedJs, error.NeedHost => unreachable,
            };
            f = vm.frame();
            if (f.epoch != vm.collections) cacheCode(vm, f);
            bytes = cachedCode(vm, f);
            consts = cachedConsts(vm, f);
            base = f.base;
            pc = f.pc;
            next = @fromBackingInt(bytes.ptr[pc]);
            continue :sw next;
        },
        .ret => {
            const sp = registerEnd(bytes, base, pc);
            // A plain frame returns here: no handler, flag, or async result to settle, and a
            // caller above `floor` to resume.
            if (f.flags != 0 or vm.nh != f.handlers or vm.fp - 1 <= floor) return .step;
            const suspends = vm_mod.code_async | vm_mod.code_generator | vm_mod.code_async_gen;
            if ((!threaded or last_code != f.code) and
                vm.heap.code(f.code).flags & suspends != 0) return .step;
            const value = stack[sp - 1];
            stack[f.ret_sp] = value;
            vm.fp -= 1;
            f = vm.frame();
            if (f.epoch != vm.collections) cacheCode(vm, f);
            bytes = cachedCode(vm, f);
            consts = cachedConsts(vm, f);
            base = f.base;
            pc = f.pc;
            assert(pc < bytes.len);
            next = @fromBackingInt(bytes.ptr[pc]);
            continue :sw next;
        },
        .jump, .jump_false, .jump_true, .jump_false_keep, .jump_true_keep, .jump_not_undefined => |op| {
            const sp = registerEnd(bytes, base, pc);
            const take = switch (op) {
                .jump => true,
                .jump_not_undefined => stack[sp - 1] != .undefined,
                .jump_false, .jump_true => truthy(vm, stack[sp - 1]) == (op == .jump_true),
                else => truthy(vm, stack[sp - 1]) == (op == .jump_true_keep),
            };
            if (vm.fuel == 0) return .out_of_fuel;
            vm.fuel -= 1;
            const by = if (take) i32At(bytes, pc + 1) else 0;
            const dest: u32 = @intCast(@as(i64, pc) + 5 + by);
            if (threaded and op == .jump and dest < pc) {
                // The loop has consumed its temporaries. Leave dispatch before moving cells.
                if (vm.heap.top - vm.pinned > vm.collect_after) {
                    pc = dest;
                    return .collect;
                }
                if (hotEdge(back_edges, f.flags == vm_mod.flag_generator)) {
                    const before = vm.fuel;
                    if (f.code < vm.pinned) array_loop.resumeLoop(vm, f, bytes[dest..pc], stack + base);
                    @import("loop.zig").run(vm, bytes[dest..pc], stack + base, consts);
                    if (vm.fuel != before) back_edges.* = 60;
                    if (vm.fuel == before and (f.flags == 0 or f.flags == vm_mod.flag_host) and
                        sp == base + vm.heap.code(f.code).nslots)
                    {
                        @import("trace.zig").run(vm, bytes[dest..pc], stack + base, consts);
                    }
                }
            }
            pc = dest;
            assert(pc < bytes.len);
            next = @fromBackingInt(bytes.ptr[pc]);
            continue :sw next;
        },
        else => return .step,
    }
}

fn hotEdge(edges: *u6, is_generator: bool) bool {
    assert(edges.* < 61);
    edges.* += 1;
    if (edges.* == 61) edges.* = 0;
    return edges.* == 0 or (edges.* == 1 and is_generator);
}

inline fn registerEnd(bytes: []const u8, base: u32, pc: u32) u32 {
    return base + regs.window(bytes.ptr + bytes.len, pc, @intCast(bytes.len));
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
        .mul => Value.number(x * y),
        .mod => Value.number(ops.numeric(.mod, x, y)),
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
    vm_mod.code_sloppy_this | vm_mod.code_global_this;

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
    return vm.heap.region(f.cached_code)[f.cached_code..][0..f.cached_len];
}

/// The constants of frame `f`, from the cache `cacheCode` filled.
fn cachedConsts(vm: *Vm, f: *const vm_mod.Frame) [*]const Value {
    assert(f.epoch == vm.collections);
    return @ptrCast(@alignCast(vm.heap.region(f.cached_consts).ptr + f.cached_consts));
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

fn box(vm: *Vm, v: Value) *heap_mod.Object {
    return vm.obj(v);
}

/// Runs the instruction at `pc` of `bytes`, the current frame's code.
fn step(vm: *Vm, bytes: []const u8, pc: u32, back_edges: *u6) Error!void {
    const f = vm.frame();
    assert(pc == f.pc);
    assert(pc < bytes.len);
    const op: Op = @fromBackingInt(bytes[pc]);
    // An injected generator return carries its own completion, independent of the PC.
    if (op == .ret) return doReturn(vm, vm.stack[vm.sp - 1]);
    const end = registerEnd(bytes, f.base, pc);
    assert(end == vm.sp);
    vm.sp = end;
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
        .push_unit => {
            vm.stack[end] = Value.string(try vm.heap.utf16(&.{@intCast(u)}));
            vm.sp = end + 1;
        },
        .push_undefined, .push_hole, .push_null, .push_true, .push_false, .push_i8, .push_const, .push_resume, .dup => {
            vm.stack[end] = switch (op) {
                .push_undefined => .undefined,
                .push_hole => .hole,
                .push_null => .null,
                .push_true => .true,
                .push_false => .false,
                .push_i8 => Value.number(@floatFromInt(@as(i8, @bitCast(bytes[pc + 1])))),
                .push_const => constant(vm, u),
                .push_resume => Value.number(@floatFromInt(target)),
                .dup => vm.stack[end - 1],
                else => unreachable,
            };
            vm.sp = end + 1;
        },
        .pop => vm.sp = end - 1,
        .dup2, .dup_ref => {
            // Primitive indices keep the dense element path. GetValue rejects a nullish base
            // before any observable key conversion, and PutValue reuses the converted key.
            const key = vm.stack[end - 1];
            if (op == .dup_ref and key.isObject() and !vm.stack[end - 2].isNullish()) {
                vm.stack[end - 1] = vm_mod.keyValue(vm, try vm_mod.toKey(vm, key));
            }
            vm.stack[end..][0..2].* = vm.stack[end - 2 ..][0..2].*;
            vm.sp = end + 2;
        },
        .swap => std.mem.swap(Value, &vm.stack[end - 1], &vm.stack[end - 2]),
        .rot3 => rotate(vm.stack[end - 3 .. end]),
        .rot4 => rotate(vm.stack[end - 4 .. end]),
        .jump => {
            // The Rust Wasm host uses portable dispatch. Keep the register loop without
            // linking native dispatch or changing the size of the standalone WASI cell.
            if (builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding and target < pc and
                hotEdge(back_edges, f.flags == vm_mod.flag_generator))
            {
                // Array projections read the frame's register map, including after GC.
                if (f.epoch != vm.collections) cacheCode(vm, f);
                const before = vm.fuel;
                @import("loop.zig").run(vm, bytes[target..pc], vm.stack.ptr + f.base, cachedConsts(vm, f));
                if (vm.fuel != before) back_edges.* = 60;
            }
            return jumpTo(vm, target);
        },
        .jump_false, .jump_true => {
            const v = vm.stack[end - 1];
            vm.sp = end - 1;
            if (vm_mod.toBool(vm, v) == (op == .jump_true)) return jumpTo(vm, target);
        },
        .jump_false_keep, .jump_true_keep => {
            if (vm_mod.toBool(vm, vm.stack[end - 1]) == (op == .jump_true_keep)) return jumpTo(vm, target);
        },
        .jump_nullish_keep => if (vm.stack[end - 1].isNullish()) return jumpTo(vm, target),
        .jump_not_nullish_keep => if (!vm.stack[end - 1].isNullish()) return jumpTo(vm, target),
        .jump_not_undefined => if (vm.stack[end - 1] != .undefined) return jumpTo(vm, target),
        .jump_nullish_undefined => if (vm.stack[end - 1].isNullish()) {
            vm.stack[end - 1] = .undefined;
            return jumpTo(vm, target);
        },
        .call, .call_method, .new => return call(vm, end - u - 1, u, op == .call_method, op == .new, next),
        .call_spread, .new_spread => return callSpread(vm, end, op == .new_spread, next),
        .await => return doAwait(vm, end - 1, next),
        .gen_start => return generator.start(vm, next),
        .yield => return generator.yieldValue(vm, next, end - 1),
        .throw => return vm.throwValue(vm.stack[end - 1]),
        .try_begin, .try_finally => {
            if (vm.nh >= vm.handlers.len) return vm.throwError(vm.realm.range_error, "too many nested try blocks");
            vm.handlers[vm.nh] = .{ .kind = if (op == .try_finally) .finally else .catch_, .pc = target, .sp = end };
            vm.nh += 1;
        },
        .try_end => {
            assert(vm.nh > f.handlers);
            vm.nh -= 1;
        },
        .finally_end => return finallyEnd(vm, end, next),
        .make_class, .define_member, .define_member_elem, .set_fields, .super_call, .super_constructor => {
            if (try members.op(vm, end, op, u, extra, next)) return;
        },
        .heritage, .super_base, .set_super, .delete_super, .define_public, .name_property => {
            if (try members.op(vm, end, op, u, extra, next)) return;
        },
        .super_call_spread, .super_done, .get_super, .get_private, .set_private => {
            if (try members.op(vm, end, op, u, extra, next)) return;
        },
        .define_private, .has_private, .define_private_accessor, .new_private, .set_home => {
            if (try members.op(vm, end, op, u, extra, next)) return;
        },
        // Numbers take these paths without leaving the loop. Other operands go to `ops`.
        .reg_math => {
            const a = bytes[pc + 1];
            const b = bytes[pc + 2];
            const math: Op = @fromBackingInt(extra);
            if (vm.stack[f.base + a] == .hole) return ops.uninitialized(vm, a);
            if (vm.stack[f.base + b] == .hole) return ops.uninitialized(vm, b);
            // A retry reads the frame again. A JS conversion returns to the store at next.
            errdefer vm.sp = end;
            vm.stack[end] = vm.stack[f.base + a];
            vm.sp = end + 1;
            if (math != .inc and math != .dec) {
                vm.stack[end + 1] = vm.stack[f.base + b];
                vm.sp = end + 2;
            }
            if (try ops.op(vm, vm.sp, math, 0, next, next)) return;
        },
        .get_loc, .reg_pair => {
            const v = vm.stack[f.base + u];
            if (v == .hole) return ops.uninitialized(vm, u);
            vm.stack[end] = v;
            vm.sp = end + 1;
        },
        .set_loc => {
            vm.stack[f.base + u] = vm.stack[end - 1];
            vm.sp = end - 1;
        },
        .add, .sub, .lt, .le, .gt, .ge, .to_numeric, .inc, .dec => if (!numeric(vm, op, end)) {
            if (try ops.op(vm, end, op, u, target, next)) return;
        },
        .mul, .div, .mod, .band, .bor, .bxor, .shl, .sar, .shr => if (!numeric(vm, op, end)) {
            if (try ops.op(vm, end, op, u, target, next)) return;
        },
        else => if (try ops.op(vm, end, op, u, target, next)) return,
    }
    vm.frame().pc = next;
}

/// Runs `op` when its operands are numbers, and returns false otherwise.
fn numeric(vm: *Vm, op: Op, end: u32) bool {
    const b = vm.stack[end - 1];
    if (!b.isNumber()) return false;
    const y = b.asNumber();
    switch (op) {
        .to_numeric => return true,
        .inc => vm.stack[end - 1] = Value.number(y + 1),
        .dec => vm.stack[end - 1] = Value.number(y - 1),
        else => {
            const a = vm.stack[end - 2];
            if (!a.isNumber()) return false;
            const x = a.asNumber();
            vm.stack[end - 2] = simple(op, x, y) orelse Value.number(ops.numeric(op, x, y));
            vm.sp = end - 1;
        },
    }
    assert(vm.sp > 0);
    return true;
}

/// The own data property `key` of plain object `base`, which `fast` reads without the
/// prototype chain, or null when `step` must run the full lookup. It first tries the index
/// where `findOwn` last found the key, which objects of one shape share.
fn ownData(vm: *Vm, base: Value, key: Value, literal: ?*const Value) callconv(heap_mod.hot) ?Value {
    if (!base.isObject()) return null;
    const at = base.payload();
    const o = vm.heap.obj(at);
    if (o.class != .plain) {
        if (threaded and o.class == .typed) {
            return Value.number(@import("loop.zig").viewLength(vm, base, key) orelse return null);
        }
        if (o.class != .array or !vm.heap.strIs(key.payload(), "length")) return null;
        return Value.number(@floatFromInt(o.b));
    }
    if (o.bits & heap_mod.is_arguments != 0) return null;
    if (!key.isString()) assert(key.isSymbol());
    const guess = vm.own_cache[vm_mod.ownSlot(key.payload(), o.count)];
    if (o.props != 0 and guess < o.count) {
        const all: [*]const heap_mod.Prop = @ptrCast(@alignCast(&vm.heap.bytes[o.props + 16]));
        const p = all[guess];
        const plain = p.flags & (vm_mod.prop_accessor | vm_mod.prop_private) == 0;
        if (p.key == key.payload() and plain) return p.value;
    }
    return ownDataScan(vm, at, key, literal);
}

/// Ordinary assignment needs no setter search when the only prototype lacks the key.
fn storeData(vm: *Vm, base: Value, k: u32, v: Value, absent: *[32]u32) bool {
    if (!base.isObject() or vm.heap.inject != 0) return false;
    const o = vm.objMut(base);
    if (o.class != .plain or o.bits != 0 or o.lock != 0 or o.proto != vm.realm.object) return false;
    const proto = vm.heap.obj(o.proto);
    if (proto.proto != 0 or proto.class != .plain) return false;
    const cached = &absent[vm_mod.ownSlot(k, 0) % absent.len];
    if (cached.* != k) {
        if (vm_mod.findOwn(vm, o.proto, k) != null) return false;
        cached.* = k;
    }
    for (vm_mod.propsMut(vm, base.payload())) |*p| {
        if (!vm.heap.strEql(p.key, k)) continue;
        if (p.flags != 0) return false;
        p.value = v;
        return true;
    }
    if (o.count == vm.heap.capacity(base.payload())) {
        if (o.props != 0) return false;
        o.props = vm.heap.rawCell(.props, 4 * @sizeOf(heap_mod.Prop)) catch return false;
        o.cap = 4;
    }
    o.count += 1;
    vm_mod.propsMut(vm, base.payload())[o.count - 1] = .{ .key = k, .value = v, .flags = 0 };
    return true;
}

// The opcodes `compact` runs, so a step that starts elsewhere skips its call and setup.
const compact_starts = blk: {
    var table: [256]bool = @splat(false);
    for ([_]Op{
        .get_loc,        .get_box,     .get_cap,   .get_global, .get_field,
        .get_method,     .call_method, .set_loc,   .push_const, .push_i8,
        .push_undefined, .push_null,   .push_true, .push_false, .dup,
        .pop,
    }) |op| table[@backingInt(op)] = true;
    break :blk table;
};

// One small switch keeps the register window live across loads. Stop at every branch,
// call or effect other than a guarded tool invoke, which charges its own fuel.
noinline fn compact(vm: *Vm, bytes: []const u8, start: u32) bool {
    const f = vm.frame();
    if (f.epoch != vm.collections) cacheCode(vm, f);
    const consts = cachedConsts(vm, f);
    const stack = vm.stack;
    var pc = start;
    var sp = vm.sp;
    while (pc < bytes.len) {
        const op: Op = @fromBackingInt(bytes[pc]);
        switch (op) {
            .get_loc, .get_box, .get_cap => {
                const k = u16At(bytes, pc + 1);
                const v = if (op == .get_cap) ops.capBox(vm, k) else stack[f.base + k];
                const value = if (op == .get_loc) v else vm.obj(v).value;
                if (value == .hole) break;
                stack[sp] = value;
            },
            .get_global => stack[sp] = globalData(vm, consts[u16At(bytes, pc + 1)]) orelse break,
            .get_field => {
                const name = consts[u16At(bytes, pc + 1)];
                stack[sp - 1] = ownData(vm, stack[sp - 1], name, null) orelse break;
            },
            .get_method => {
                const name = consts[u16At(bytes, pc + 1)];
                stack[sp] = toolMethod(vm, stack[sp - 1], name) orelse break;
            },
            .call_method => {
                const argc = bytes[pc + 1];
                const dst = sp - argc - 2;
                if (!(toolCall(vm, dst, argc) catch false)) break;
            },
            .set_loc => stack[f.base + u16At(bytes, pc + 1)] = stack[sp - 1],
            .push_const => stack[sp] = consts[u16At(bytes, pc + 1)],
            .push_i8 => stack[sp] = Value.number(@floatFromInt(@as(i8, @bitCast(bytes[pc + 1])))),
            .push_undefined => stack[sp] = .undefined,
            .push_null => stack[sp] = .null,
            .push_true => stack[sp] = .true,
            .push_false => stack[sp] = .false,
            .dup => stack[sp] = stack[sp - 1],
            .pop => {},
            else => break,
        }
        pc += bc.size(op);
        sp = registerEnd(bytes, f.base, pc);
    }
    assert(pc < bytes.len);
    f.pc = pc;
    vm.sp = sp;
    return pc != start;
}

// Only a method call can reuse the last closure. A property read needs a fresh function.
inline fn toolMethod(vm: *Vm, receiver: Value, key: Value) ?Value {
    const slot = toolSlot(vm, receiver) orelse return null;
    return if (slot[9] == key) slot[10] else null;
}

// Charge the invoke closure's full success path, including the try block. An apply
// trap on the namespace's handler chain must still run through the ordinary call.
inline fn toolCall(vm: *Vm, dst: u32, argc: u32) Error!bool {
    const stack = vm.stack;
    const slot = toolSlot(vm, stack[dst]) orelse return false;
    if (vm.fuel < 5 or vm.heap.inject != 0 or vm.gc_retry or vm.heap.inject_hold) return false;
    const callee = stack[dst + 1];
    if (!callee.isObject() or slot[10] != callee) return false;
    if (vm.obj(callee).class == .proxy and untrapped(vm, callee) == callee) return false;
    const input = if (argc == 0) Value.undefined else stack[dst + 2];
    const call_host = builtins.table[builtins.nativeId("__intrinsics.cellCall")].f;
    const v = try call_host(vm, .undefined, &.{ slot[11], slot[9], input });
    if (v == .undefined) return false;
    slot[11] = Value.number(slot[11].asNumber() + 1);
    stack[dst] = v;
    vm.fuel -= 5;
    return true;
}

fn toolSlot(vm: *Vm, receiver: Value) ?[]Value {
    if (!receiver.isObject() or vm.obj(receiver).class != .proxy) return null;
    const root = vm.extra_roots[3];
    if (!root.isObject() or vm.obj(root).class != .array) return null;
    const slot = vm.elementsMut(root);
    if (slot.len != builtins.cell_slots or slot[8] != receiver) return null;
    const target = vm.obj(receiver).a;
    if (target == 0 or vm.heap.obj(target).count != 0) return null;
    return slot;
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
    const index = u16At(bytes, pc + 1);
    const entry = cachedConsts(vm, f)[index];
    const site = &vm.sites[(f.cached_code *% 0x9E3779B1 +% pc *% 0x85EBCA6B) >> 24];
    const start: u32 = if (base.isObject()) base.payload() else vm.realm.string;
    const same = site.code == f.cached_code and site.pc == pc and site.epoch == vm.collections;
    if (same and site.start == start and (base.isObject() or base.isString())) {
        if (siteValue(vm, site)) |v| return v;
    }
    var found: Found = .{};
    const v = protoData(vm, base, entry, &found) orelse return null;
    const key = found.key;
    if (key != 0) assert(vm.heap.strEql(key, entry.payload()));
    const moved = key != 0 and key != entry.payload();
    if (moved and f.cached_consts >= vm.pinned) {
        const private: [*]Value = @ptrCast(@alignCast(vm.heap.bytes.ptr + f.cached_consts));
        private[index] = Value.string(key);
    }
    // A generator's per-function prototype sits between the receiver and the methods.
    // Recheck both links and their empty property tables on every hit.
    const near = found.holder == start or vm.heap.obj(start).count == 0;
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
        if (s.count != 0) return null;
        if (s.proto != site.holder) {
            if (s.proto == 0) return null;
            const mid = vm.heap.obj(s.proto);
            if (mid.class != .plain or mid.bits != 0 or mid.count != 0 or mid.proto != site.holder) return null;
        }
    }
    return p.value;
}

/// A primitive string with literal padding arguments needs only the final allocation.
/// The filler is also a primitive string, so it resolves the same prototype method.
fn paddedNumber(vm: *Vm, f: *Frame, bytes: []const u8, pc: u32, x: f64) ?Value {
    const b = bytes[pc..];
    if (b.len <= 10 or b[3] != @backingInt(Op.push_i8) or b[5] != @backingInt(Op.push_const)) return null;
    if (b[8] != @backingInt(Op.call_method) or b[9] != 2 or b[4] > 127) return null;
    const fill = cachedConsts(vm, f)[bc.readU16(b, 6)];
    if (!fill.isString() or vm.heap.strWide(fill.payload()) or vm.heap.strLen(fill.payload()) != 1) return null;
    const method = inherited(vm, f, bytes, pc, fill) orelse return null;
    if (!method.isObject() or vm.obj(method).class != .native) return null;
    const id = vm.obj(method).a;
    const front = id == builtins.nativeId("String.prototype.padStart");
    if (!front and id != builtins.nativeId("String.prototype.padEnd")) return null;
    var buf: [40]u8 = undefined;
    const digits = @import("number.zig").toString(x, &buf);
    const n: u32 = @intCast(@max(digits.len, b[4]));
    const out = vm.heap.newString(n, false) catch return null;
    const s = vm.heap.narrowMut(out);
    const extra = n - digits.len;
    @memset(if (front) s[0..extra] else s[digits.len..], vm.heap.narrow(fill.payload())[0]);
    @memcpy(if (front) s[extra..] else s[0..digits.len], digits);
    return Value.string(out);
}

/// Where `protoData` found its key: the key cell, the object that holds it, and its index.
const Found = struct { key: u32 = 0, holder: u32 = 0, index: u32 = 0 };

fn protoData(vm: *Vm, base: Value, key: Value, found: *Found) ?Value {
    if (!key.isString()) assert(key.isSymbol());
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
            .array, .generator, .map, .set => {},
            .closure, .native => if (vm.heap.strIs(k, "name") or vm.heap.strIs(k, "prototype")) return null,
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
    if (vm.realm.lexical != 0) return null;
    const all = vm_mod.props(vm, vm.realm.global);
    const guess = vm.own_cache[vm_mod.ownSlot(key.payload(), @intCast(all.len))];
    if (guess >= all.len) return null;
    const p = all[guess];
    if (p.flags & (vm_mod.prop_accessor | vm_mod.prop_private) != 0) return null;
    if (!vm.heap.strEql(p.key, key.payload())) return null;
    return p.value;
}

fn ownDataScan(vm: *Vm, at: u32, key: Value, literal: ?*const Value) ?Value {
    const i = vm_mod.findOwn(vm, at, key.payload()) orelse return null;
    const p = vm_mod.props(vm, at)[i];
    if (p.flags & vm_mod.prop_accessor != 0) return null;
    assert(p.value != .hole);
    // Canonicalize a literal to an equal realm key, as inherited method loads do.
    if (literal) |entry| {
        if (p.key < vm.pinned and vm.frame().cached_consts >= vm.pinned and key.isString() and
            vm.heap.strWide(p.key) == vm.heap.strWide(key.payload()))
        {
            @constCast(entry).* = Value.string(p.key);
        }
    }
    return p.value;
}

/// The slot of the element number `k` names in array `base`'s buffer, when one is present, or
/// null when `step` must run the full read or write.
fn elementSlot(vm: *Vm, base: Value, k: Value) callconv(heap_mod.hot) ?*Value {
    if (!base.isObject() or !k.isNumber()) return null;
    const o = vm.obj(base);
    if (o.class != .array) return null;
    const x = k.asNumber();
    if (!(x >= 0 and x < @as(f64, @floatFromInt(o.buffered())))) return null;
    const i: u32 = @intFromFloat(x);
    if (@as(f64, @floatFromInt(i)) != x) return null;
    assert(i < o.c);
    // Both the logical length and the allocated capacity cover this slot.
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

/// BigInt loads can allocate. Coercions and failed writes need the full instruction.
fn numericElement(vm: *Vm, view: Value, key: Value, write: ?Value) ?Value {
    assert(key.isNumber());
    assert(typed.isTyped(vm, view));
    if (typed.kindOf(vm, view).isBig()) return null;
    // A numeric -0 names index 0, unlike the string "-0".
    const index = key.asNumber() + 0.0;
    if (write) |value| {
        if (!value.isNumber() or typed.isImmutable(vm, view)) return null;
        typed.setNumeric(vm, view, index, value) catch unreachable;
        return value;
    }
    return typed.getNumeric(vm, view, index) catch unreachable;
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
    vm.heap.mark(@intCast(@intFromPtr(s) - @intFromPtr(vm.heap.bytes.ptr)), @sizeOf(Value));
    return s;
}

fn jumpTo(vm: *Vm, target: u32) void {
    vm.frame().pc = target;
}

/// Rotate the last register into the first without clobbering the other inputs.
fn rotate(values: []Value) void {
    assert(values.len >= 3);
    assert(values.len <= 4);
    const last = values[values.len - 1];
    @memmove(values[1..], values[0 .. values.len - 1]);
    values[0] = last;
}

/// The arguments follow the callee register. The result replaces the receiver or callee.
pub fn call(vm: *Vm, fn_at: u32, argc: u32, has_this: bool, is_new: bool, next: u32) Error!void {
    assert(fn_at + 1 + argc == vm.sp);
    const ret_sp = if (has_this) fn_at - 1 else fn_at;
    var callee = vm.stack[fn_at];
    const this: Value = if (has_this) vm.stack[ret_sp] else .undefined;
    if (!vm_mod.isCallable(vm, callee)) {
        // The engine names a constructor only when the callee is an object.
        if (is_new and callee.isObject()) return vm.throwType("not a constructor", .{});
        return vm.throwType("not a function", .{});
    }
    if (!is_new and vm.obj(callee).class == .proxy) callee = untrapped(vm, callee);
    const o = vm.obj(callee);
    if (o.class == .native) {
        return builtins.callNative(vm, callee, this, ret_sp, fn_at + 1, argc, is_new, next);
    }
    if (o.class == .proxy) return callProxy(vm, callee, this, ret_sp, fn_at + 1, argc, is_new, next);
    if (is_new) return construct(vm, callee, callee, null, ret_sp, fn_at + 1, argc, next);
    const parent = vm.frame();
    const excluded = vm_mod.code_async | vm_mod.code_generator | vm_mod.code_async_gen |
        vm_mod.code_sloppy_this | vm_mod.code_sloppy | vm_mod.code_global_this;
    const tail = vm.fp >= 32 and parent.flags == 0 and parent.handlers == vm.nh and
        vm.heap.code(parent.code).flags & excluded == 0 and
        vm.heap.code(o.a).flags & vm_mod.code_class == 0 and returnsCall(code(vm), next);
    try enter(vm, callee, this, ret_sp, fn_at + 1, argc, 0);
    // Only move slots after entry succeeds. A collection retries the original call.
    if (tail) {
        const child = vm.frame();
        const n = vm.sp - child.base;
        assert(parent.base <= child.base);
        @memmove(vm.stack[parent.base..][0..n], vm.stack[child.base..][0..n]);
        child.base = parent.base;
        child.ret_sp = parent.ret_sp;
        parent.* = child.*;
        vm.sp = parent.base + n;
        vm.fp -= 1;
        return;
    }
    const caller = &vm.frames[vm.fp - 2];
    const pc = caller.pc;
    caller.pc = next;
    // The engine throws this inside the constructor's frame, so its stack names the class.
    if (vm.heap.code(o.a).flags & vm_mod.code_class != 0) {
        const previous = vm.realm.active;
        vm.selectRealm(o.pad2);
        defer vm.selectRealm(previous);
        const err = vm.throwType("class constructors must be invoked with 'new'", .{});
        if (err == error.NeedGc) {
            // Retry the call, never the constructor body. Entry left the arguments intact.
            vm.fp -= 1;
            vm.sp = fn_at + 1 + argc;
            caller.pc = pc;
        }
        return err;
    }
}

// Conditional expressions can end a tail call with a jump to the common return.
fn returnsCall(bytes: []const u8, next: u32) bool {
    var pc = next;
    while (pc < bytes.len) {
        if (bytes[pc] != @backingInt(Op.jump)) return bytes[pc] == @backingInt(Op.ret);
        const delta = i32At(bytes, pc + 1);
        if (delta < 0) return false;
        pc += 5 + @as(u32, @intCast(delta));
    }
    return false;
}

/// The closure a call of proxy `p` reaches through proxies whose handlers lack `apply`, as
/// [[Call]] calls the target when the trap is undefined (ECMA-262 10.5.12), or `p` itself.
/// A revoked proxy, a handler that `proxyCall` must read, or a native target keeps `p`, since
/// a native such as `eval` must not see a direct call. The check runs no JavaScript.
fn untrapped(vm: *Vm, p: Value) Value {
    assert(vm.obj(p).class == .proxy);
    var callee = p;
    var depth: u32 = 0;
    // A chain of more than 64 proxies takes `proxyCall`, whose nesting the stack bounds.
    while (depth <= 64) : (depth += 1) {
        const o = vm.obj(callee);
        if (o.class == .closure) return callee;
        if (depth == 64 or o.class != .proxy or o.a == 0 or !lacksApply(vm, o.b)) return p;
        callee = Value.object(o.a);
    }
    unreachable;
}

/// Whether `handler` and its prototypes are ordinary objects without an own `apply`. Any
/// `apply`, even one holding undefined, and any exotic object return false.
fn lacksApply(vm: *Vm, handler: u32) bool {
    assert(handler != 0);
    var at = handler;
    var depth: u32 = 0;
    while (at != 0) : (depth += 1) {
        if (depth == 10_000) return false;
        const o = vm.heap.obj(at);
        if (o.class != .plain) return false;
        for (vm_mod.props(vm, at)) |prop| {
            if (prop.flags & vm_mod.prop_private != 0) continue;
            if (vm.heap.strIs(prop.key, "apply")) return false;
        }
        at = o.proto;
    }
    assert(depth > 0);
    return true;
}

/// Calls or constructs proxy `p` through `builtins.js`'s `proxyCall` or `proxyConstruct`, with
/// its `argc` arguments, which start at stack index `args`, as an array.
fn callProxy(vm: *Vm, p: Value, this: Value, ret_sp: u32, args: u32, argc: u32, is_new: bool, next: u32) Error!void {
    assert(vm.obj(p).class == .proxy);
    const list = try vm.newArray(argc);
    @memcpy(vm.elementsMut(list), vm.stack[args..][0..argc]);
    const name = if (is_new) "proxyConstruct" else "proxyCall";
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key(name));
    const call_args = if (is_new) [_]Value{ p, list, p } else [_]Value{ p, this, list };
    return invoke(vm, f, .undefined, &call_args, ret_sp, next, 0);
}

/// `new callee(args)` for a closure, with `new_target` naming the prototype of a base class's
/// object. The `argc` arguments start at stack index `args`, and the result lands at `ret_sp`.
/// It allocates before it pushes a frame, so a collection can run the instruction again.
pub fn construct(vm: *Vm, callee: Value, new_target: Value, prototype: ?Value, ret_sp: u32, args: u32, argc: u32, next: u32) Error!void {
    const flags = vm.heap.code(vm.obj(callee).a).flags;
    if (!vm_mod.isConstructorCode(flags)) {
        if (flags & vm_mod.code_named == 0) return vm.throwType("not a constructor", .{});
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        vm.heap.writeUtf8(vm.heap.code(vm.obj(callee).a).name, &w) catch {};
        return vm.throwType("{s} is not a constructor", .{w.buffered()});
    }
    const derived = flags & vm_mod.code_derived != 0;
    var this: Value = undefined;
    if (derived) {
        this = if (flags & vm_mod.code_shared_this != 0) try ops.newBox(vm, .hole) else .hole;
    } else {
        const proto = prototype orelse try vm_mod.getProp(vm, new_target, try vm.key("prototype"));
        const parent = if (proto.isObject()) proto.payload() else blk: {
            const previous = vm.realm.active;
            vm.selectRealm(try @import("natives.zig").functionRealm(vm, new_target));
            defer vm.selectRealm(previous);
            break :blk vm.realm.object;
        };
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
            if (flags & vm_mod.flag_discard == 0) vm.land(ret_sp, r);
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
    const previous = vm.realm.active;
    vm.selectRealm(o.pad2);
    defer vm.selectRealm(previous);
    const c = vm.heap.code(o.a);
    const nslots: u32 = c.nslots;
    if (vm.fp >= vm.frames.len or args + nslots + c.stack + 16 >= vm.stack.len) {
        return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    }
    // A dynamic function in sloppy mode binds a nullish `this` to the global object and a
    // primitive one to its box (ECMA-262 10.2.1.2, OrdinaryCallBindThis).
    const sloppy = c.flags & vm_mod.code_sloppy_this != 0 and !this.isObject() and this != .hole;
    const bound_this: Value = if (c.flags & vm_mod.code_global_this != 0)
        Value.object(vm.realm.global)
    else if (c.flags & vm_mod.code_eval != 0)
        vm.frame().this
    else if (!sloppy) this else if (this.isNullish())
        Value.object(vm.realm.global)
    else
        try vm_mod.box(vm, this);
    var rest: Value = .undefined;
    const has_rest = c.flags & 4 != 0;
    if (has_rest) {
        const first = c.nparams - 1;
        const n = if (argc > first) argc - first else 0;
        rest = try vm.newArray(n);
        @memcpy(vm.elementsMut(rest), vm.stack[args + first ..][0..n]);
    }
    const args_obj: Value = if (c.flags & (vm_mod.code_arguments | vm_mod.code_sloppy_this) != 0)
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
    @memcpy(vm.elementsMut(list), vm.stack[args..][0..argc]);
    const f = try vm_mod.getProp(vm, Value.object(vm.realm.js), try vm.key("proxyCall"));
    vm.stack[args] = p;
    vm.stack[args + 1] = this;
    vm.stack[args + 2] = list;
    vm.sp = args + 3;
    return enter(vm, f, .undefined, ret_sp, args, 3, flags);
}

fn callSpread(vm: *Vm, end: u32, is_new: bool, next: u32) Error!void {
    const list = vm.stack[end - 1];
    assert(list.isObject());
    const n = vm.obj(list).b;
    if (end + n + 16 >= vm.stack.len) return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    @memcpy(vm.stack[end - 1 ..][0..n], vm.elements(list));
    vm.sp = end - 1 + n;
    // A call that needs a collection runs this instruction again, which reads the list.
    call(vm, end - 2, n, !is_new, is_new, next) catch |err| {
        if (err == error.NeedGc or err == error.NeedJs) {
            vm.stack[end - 1] = list;
            vm.sp = end;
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
            if (try closeOnReturn(vm, h)) return;
            continue;
        }
        vm.nh = h;
        vm.stack[handler.sp] = value;
        vm.land(handler.sp + 1, Value.number(2));
        f.pc = handler.pc;
        return;
    }
    const completion_value = if (f.flags & vm_mod.flag_generator != 0) try generator.complete(vm, value) else value;
    if (f.flags & vm_mod.flag_rethrow != 0) {
        // An iterator's `return` ran while an exception unwound: the exception goes on.
        finishFrame(vm, completion_value);
        return vm.throwValue(takeException(vm));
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
        // Constructor result checks occur outside the body's catch clauses.
        vm.nh = f.handlers;
        if (derived) {
            const caller = if (vm.fp > 1) vm.frames[vm.fp - 2].closure else 0;
            vm.selectRealm(if (caller == 0) 0 else vm.heap.obj(caller).pad2);
        }
        if (derived and value != .undefined) {
            return vm.throwType("derived class constructor must return an object or undefined", .{});
        }
        const shared = derived and vm.heap.code(f.code).flags & vm_mod.code_shared_this != 0;
        const receiver = if (shared) vm.obj(f.this).value else f.this;
        if (receiver == .hole) return vm.throwError(vm.realm.reference_error, "this is not initialized");
        return finishFrame(vm, receiver);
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

/// The close call returns to the same PC. Preserve its completion registers in place,
/// even when another iterator or a pending finally separates them from the record.
fn closeOnReturn(vm: *Vm, h: u32) Error!bool {
    const handler = vm.handlers[h];
    assert(handler.kind == .iter);
    const m = try protocol.returnMethod(vm, handler.sp);
    vm.nh = h;
    if (m == .undefined) return false;
    const f = vm.frame();
    assert(vm.sp > handler.sp + 2);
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
    if (f.flags & vm_mod.flag_executor != 0) return vm.land(f.ret_sp, Value.object(f.derived));
    if (is_async) {
        if (f.flags & vm_mod.flag_resumed != 0) return;
        return vm.land(f.ret_sp, Value.object(f.promise));
    }
    vm.land(f.ret_sp, value);
}

/// The iterator close call reserved the register immediately below its return destination.
pub fn takeException(vm: *Vm) Value {
    assert(vm.sp > 0);
    vm.sp -= 1;
    return vm.stack[vm.sp];
}

fn finallyEnd(vm: *Vm, end: u32, next: u32) Error!void {
    const kind = vm.stack[end - 1].asNumber();
    const value = vm.stack[end - 2];
    if (kind == 2) return doReturn(vm, value);
    vm.sp = end - 2;
    vm.frame().pc = if (kind == 0 or kind == 1) next else @intFromFloat(value.asNumber());
    if (kind == 1) return vm.throwValue(value);
}

/// The result replaces the awaited value in the same register.
fn doAwait(vm: *Vm, dst: u32, next: u32) Error!void {
    const f = vm.frame();
    if (settledNow(vm, f, vm.stack[dst])) |v| {
        vm.stack[dst] = v;
        f.pc = next;
        return;
    }
    const awaited = try promise.toPromise(vm, vm.stack[dst]);
    // Adoption may already have queued a call to `then`. A collection during suspension
    // must retry with that promise instead of adopting the original value again.
    vm.stack[dst] = awaited;
    const activation = try frames.suspendFrame(vm, f, next, dst);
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
fn settledNow(vm: *Vm, f: *const vm_mod.Frame, v: Value) ?Value {
    if (vm.fp != 1 or f.flags != vm_mod.flag_resumed or f.derived != 0) return null;
    if (vm.job_head != vm.job_len) return null;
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
            vm.land(h.sp, exception);
            if (h.kind == .finally) vm.land(h.sp + 1, Value.number(1));
            f.pc = h.pc;
            return null;
        }
        if (f.flags & vm_mod.flag_generator != 0) generator.abandon(vm);
        if (f.flags & vm_mod.flag_rethrow != 0) {
            // The iterator's `return` threw: the exception it interrupted wins.
            finishFrameQuiet(vm);
            exception = takeException(vm);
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
    assert(vm.frame().promise == f.promise);
    // A rejection whose jobs need a collection collects and runs again, as an instruction
    // does: skipped, it would leave the code that awaits the promise pending with an empty
    // queue. The frame and `vm.exception` keep both promises and the exception through the
    // collection, which may move them. Only a rejection that still cannot allocate after a
    // collection, or past the heap's growth, lets the exception keep unwinding.
    vm.exception = exception;
    var retry: gc.Retry = .{};
    var attempt: u32 = 0;
    while (attempt < max_settle_attempts) : (attempt += 1) {
        rejectAbrupt(vm, vm.frame().*, is_async, settles) catch |err| switch (err) {
            error.NeedGc => {
                if (!retry.round(vm) and attempt > 0) return false;
                continue;
            },
            else => return false,
        };
        finishFrame(vm, .undefined);
        return true;
    }
    return false;
}

/// The collections one abrupt settlement may run: each but the first grows the heap.
const max_settle_attempts = 32;

/// Rejects the promise a frame that threw settles with `vm.exception`. Each step allocates
/// its jobs before it settles, and a settled promise ignores a second settlement, so a step
/// that failed runs again whole.
fn rejectAbrupt(vm: *Vm, f: Frame, is_async: bool, settles: bool) Error!void {
    assert(is_async or settles);
    assert(vm.fp > 0);
    const exception = vm.exception;
    if (is_async) {
        try promise.reject(vm, Value.object(f.promise), exception);
        if (settles and f.flags & vm_mod.flag_job != 0) {
            try promise.resolve(vm, Value.object(f.derived), Value.object(f.promise));
        }
    } else if (!promise.executorResolved(vm, Value.object(f.derived))) {
        try promise.reject(vm, Value.object(f.derived), exception);
    }
}

fn finishFrameQuiet(vm: *Vm) void {
    const f = vm.frame().*;
    vm.nh = f.handlers;
    vm.sp = f.ret_sp;
    vm.fp -= 1;
}
