//! The interpreter's view of the C API bridge (PY-001). A core built with the bridge sets
//! `python_capi.enabled`, and every hook here then forwards to `bridge.zig`. A core built
//! without it analyzes none of the bridge's files, so its code stays as it was.
const std = @import("std");
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;

pub const enabled: bool = @import("python_capi").enabled;

const bridge = if (enabled) @import("bridge.zig") else struct {};
const cycles = if (enabled) @import("cycles.zig") else struct {};
const convert = if (enabled) @import("convert.zig") else struct {};

/// Give the machine a bridge over the C heap `buffer`, which may be empty.
pub fn attach(vm: *Vm, buffer: []align(16) u8) void {
    if (!enabled) unreachable;
    bridge.attach(vm, buffer);
}

/// The bridge of `vm`, for the simulation's checks, or null without a C heap.
pub fn bridgeOf(vm: *const Vm) if (enabled) ?*bridge.Bridge else void {
    if (!enabled) return {};
    return bridge.of(vm);
}

/// Whether a C call asked for a full collection before the next instruction.
pub fn pressed(vm: *const Vm) bool {
    if (!enabled) unreachable;
    return bridge.pressed(vm);
}

/// Clear the request for a full collection, and report whether one was due.
pub fn takePress(vm: *Vm) bool {
    if (!enabled) unreachable;
    return bridge.takePress(vm);
}

/// Whether the nested run of a C call ends, because its frame returned or raised (law X5).
pub fn stopping(vm: *const Vm) bool {
    if (!enabled) unreachable;
    const b = bridge.of(vm) orelse return false;
    return b.stopping;
}

pub fn setStopping(vm: *Vm, value: bool) void {
    if (!enabled) unreachable;
    bridge.of(vm).?.stopping = value;
}

/// Whether the native index `index` names a C function rather than an entry of `natives.all`.
pub fn isC(index: u32) bool {
    if (!enabled) return false;
    return index >= bridge.first_index;
}

/// Call the C function behind the native index `index` (law X4).
pub fn call(vm: *Vm, index: u32, a: @import("../call.zig").Args) Err!Value {
    if (!enabled) unreachable;
    return bridge.call(vm, index, a);
}

/// The name of the C function behind `index`, for its repr.
pub fn name(vm: *Vm, index: u32) []const u8 {
    if (!enabled) unreachable;
    return bridge.callableName(vm, index);
}

/// What a native function's attribute asks of a native cell.
pub const Query = enum { owner, repr, descr_repr, qualname, objclass, name };

/// The answer to `q` for the native cell `f` when it names a C callable, or null when it
/// names an entry of `natives.all`, whose answer the caller computes.
pub fn native(vm: *Vm, f: Value, q: Query) Err!?Value {
    if (!enabled) unreachable;
    const index: u32 = @intCast(vm.heap.field(f.asRef(), 0).asSmall());
    if (!isC(index)) return null;
    const object = @import("../object.zig");
    const text = @import("../text.zig");
    const n = bridge.callableName(vm, index);
    const own = bridge.callableOwner(vm, index);
    const owner_name = object.className(vm, (own orelse Value.ref(vm.class(.object))).asRef());
    var b = text.Buf.init(vm);
    defer b.deinit();
    switch (q) {
        .name => return try text.intern(vm, n),
        .objclass => return own orelse .ref(vm.class(.object)),
        .owner => {
            // A C module function belongs to the module it is bound to.
            const self = vm.heap.field(f.asRef(), 1).*;
            const module = self.isRef() and vm.heap.kind(self.asRef()) == .module;
            return own orelse if (module) self else .none;
        },
        .descr_repr => try b.print("<method '{s}' of '{s}' objects>", .{ n, owner_name }),
        .qualname => try b.print("{s}.{s}", .{ owner_name, n }),
        .repr => {
            const bound = vm.heap.field(f.asRef(), 1).*;
            const plain = bound == .empty or bound == .none or object.isClass(vm, bound) or
                (bound.isRef() and vm.heap.kind(bound.asRef()) == .module);
            if (plain) try b.print("<built-in function {s}>", .{n}) else {
                const id: u64 = if (bound.isRef()) @as(u64, vm.heap.identity(bound.asRef())) * 16 else 0;
                try b.print("<built-in method {s} of {s} object at 0x7f{x:0>10}>", .{ n, object.typeName(vm, bound), id });
            }
        },
    }
    return try b.toStr();
}

/// Whether a `NeedGc` asks the instruction to run again without a collection, because a C
/// call already collected or ran Python and stored its result. Clears the request.
pub fn rerun(vm: *Vm) bool {
    if (!enabled) return false;
    return bridge.takeRerun(vm);
}

/// Drop the stored results of C calls whose instructions finished, before a collection, and
/// measure the C heap's growth from a full one.
pub fn beforeCollect(vm: *Vm, minor: bool) void {
    if (!enabled) return;
    bridge.beforeCollect(vm, minor);
}

/// Start the cycle pass of a full collection before it marks, and return whether it runs
/// (law X3). Each internal mirror's handle then roots nothing until `markCycles` reaches it.
pub fn beginCycles(vm: *Vm) bool {
    if (!enabled) unreachable;
    const b = bridge.of(vm) orelse return false;
    return cycles.begin(b);
}

/// Reach the mirrors and C objects that the guest's marks keep, marking their guest cells
/// with `mark` and all those reach with `drain`, then free the handles of the rest.
pub fn markCycles(
    vm: *Vm,
    context: anytype,
    comptime mark: anytype,
    comptime drain: anytype,
) void {
    if (!enabled) unreachable;
    cycles.mark(bridge.of(vm).?, context, mark, drain);
}

/// Whether the guest cell at `off` is the twin of a C instance, which holds a reference to
/// it until the twin's finalizer drops it.
pub fn isTwin(vm: *Vm, off: u32) bool {
    if (!enabled) unreachable;
    const b = bridge.of(vm) orelse return false;
    return convert.isTwin(b, off);
}

/// Keep the twins of C instances that another reference holds, in a collection without the
/// cycle pass, marking each with `mark` and all it reaches with `drain`.
pub fn keepTwins(vm: *Vm, context: anytype, comptime mark: anytype, comptime drain: anytype) void {
    if (!enabled) unreachable;
    const b = bridge.of(vm) orelse return;
    cycles.keepTwins(b, context, mark);
    drain(context);
}

/// Free the garbage cycles the pass found, once the collection moved its cells.
pub fn endCycles(vm: *Vm) void {
    if (!enabled) unreachable;
    cycles.end(bridge.of(vm).?);
}

/// Whether the running instruction waits to commit a stored C result, so finalizers wait.
pub fn awaitsRerun(vm: *Vm) bool {
    if (!enabled) return false;
    return bridge.awaitsRerun(vm);
}

/// Whether a C frame is on the run's stack, where tool calls and host waits refuse (law X5).
pub fn inC(vm: *const Vm) bool {
    if (!enabled) return false;
    return bridge.inC(vm);
}

/// Whether an extension has loaded, after which the machine takes no snapshot (law X6).
pub fn loaded(vm: *const Vm) bool {
    if (!enabled) return false;
    return bridge.loaded(vm);
}

/// Whether the build registered an extension module named `module`.
pub fn isExtension(vm: *Vm, module: []const u8) bool {
    if (!enabled) return false;
    return bridge.findExtension(vm, module) != null;
}

/// Import the extension module `module`, or return null when the build has none of that name.
pub fn importExtension(vm: *Vm, module: []const u8) Err!?Value {
    if (!enabled) return null;
    return bridge.importExtension(vm, module);
}

/// Record the value a `.capi` frame returned, for the nested run that waits on it.
pub fn delivered(vm: *Vm, value: Value) void {
    if (!enabled) unreachable;
    bridge.delivered(vm, value);
}
