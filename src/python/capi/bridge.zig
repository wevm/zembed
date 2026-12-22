//! The C API bridge's state and its crossings between the interpreter and C (PY-001).
//!
//! The bridge lives in the C heap the host supplies. It keeps a handle table that the
//! collector treats as roots and rewrites on every move (`Vm.extra_roots`, laws X1 and X2),
//! a mirror table from guest identities to mirrors, and a table of the C callables that
//! guest native cells name by index. A C function runs through `call`, which calls it at
//! most once per instruction however often the instruction reruns (law X4), and Python that
//! C calls runs in a nested loop that never pauses (law X5).
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("../vm.zig");
const heap_mod = @import("../heap.zig");
const natives = @import("../natives.zig");
const call_mod = @import("../call.zig");
const gc = @import("../gc.zig");
const coll = @import("../coll.zig");
const text = @import("../text.zig");
const object = @import("../object.zig");
const imports = @import("../imports.zig");
const abi = @import("abi.zig");
const cheap = @import("cheap.zig");
const table = @import("table.zig");
const convert = @import("convert.zig");
const types = @import("types.zig");
const invoke = @import("invoke.zig");
const api = @import("api.zig");
const hooks = @import("hooks.zig");
const cycles = @import("cycles.zig");
const datetime = @import("datetime.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Object = abi.Object;
const Args = call_mod.Args;

/// The first native index that names a C callable. Indices below name `natives.all`.
pub const first_index: u32 = natives.count;

/// Handles the bridge reserves: the value a nested run returned, the error indicator, and
/// the dict of the bridge's Python helpers.
pub const result_slot: u32 = 1;
pub const error_slot: u32 = 2;
pub const helpers_slot: u32 = 3;
/// The exception C receives when the fuel runs out inside it.
pub const fuel_slot: u32 = 4;
const first_free_slot: u32 = 5;

/// The deepest nesting of C frames, each of which holds a stretch of the native stack.
const max_depth: u32 = 48;
/// Results of C calls that wait for their instruction to rerun.
const max_pending: u32 = 64;
/// Extensions one build may register.
pub const max_extensions: u32 = 64;

/// The bridge of the machine whose C code runs on this thread. Every entry from the
/// interpreter into C sets it, and C reaches its machine only through it.
threadlocal var current: ?*Bridge = null;

/// A C call's result, kept until its instruction completes (law X4). The key is the frame's
/// identity, its program counter, the callable and the fuel at entry, which a rerun restores
/// and any later execution of the instruction has spent.
const Pending = struct {
    frame: u32 = 0,
    pc: u32 = 0,
    callable: u32 = 0,
    fuel: u64 = 0,
    used: bool = false,
    /// The guest value of the result, in a handle, once converted.
    consumed: bool = false,
    result: invoke.Ret = .{},
    value: u32 = 0,
    exc: u32 = 0,
    fuel_after: u64 = 0,
    limit: bool = false,
    /// The C code called `zembed_rt_abort`, whose message `Bridge.abort_message` holds.
    aborted: bool = false,
    age: u64 = 0,
};

/// A C function or slot that guest code calls through a native cell.
pub const Callable = invoke.Callable;

/// An extension module the build links, from the registry `zembed_rt_extensions`.
pub const Extension = extern struct {
    name: ?[*:0]const u8,
    init: ?*const fn () callconv(.c) ?*Object,
};

extern const zembed_rt_extensions: Extension;

pub const Bridge = struct {
    vm: *Vm,
    heap: cheap.Heap,
    handles: [*]Value,
    handle_cap: u32,
    free_handle: u32 = 0,
    handle_top: u32 = first_free_slot,
    /// Guest identities to mirrors, C types and the C instances of twins.
    mirrors: table.Table = .{},
    /// Addresses outside the C heap (static types and objects) to the handles of their guest
    /// values.
    foreign: table.Table = .{},
    callables: [*]Callable = undefined,
    callable_len: u32 = 0,
    callable_cap: u32 = 0,
    pending: [max_pending]Pending = @splat(.{}),
    pending_age: u64 = 0,
    /// Handles of the modules each extension's init returned, or 0.
    modules: [max_extensions]u32 = @splat(0),
    started: bool = false,
    /// Law X6: an extension loaded, so the machine refuses snapshots.
    loaded_any: bool = false,
    /// C frames on the native stack (law X5).
    depth: u32 = 0,
    /// A C call collected or ran Python, so its instruction reruns to commit the result.
    rerun: bool = false,
    /// A `.capi` frame returned or raised, so the nested run that waits on it stops.
    stopping: bool = false,
    /// The fuel ran out inside C, so the instruction that called C ends the run.
    fuel_out: bool = false,
    /// Collections the bridge ran in place inside C.
    collections: u64 = 0,
    /// The C heap's bytes in use when the last full collection began, which `press` measures
    /// growth from.
    pressure_base: u64 = 0,
    /// A full collection deferred finalizers since the last one began.
    deferred: bool = false,
    /// A C call asked for a full collection, which the run loop starts before the next
    /// instruction.
    press_due: bool = false,
    /// The arrays of the cycle pass while a full collection runs it.
    cycles: cycles.State = .{},
    /// The files C opened through the runtime (hooks.zig).
    files: hooks.Files = @splat(.{}),
    /// The jump buffer of the innermost guard, which `zembed_rt_abort` unwinds to.
    guard: ?*anyopaque = null,
    /// The message of the last abort, which its call raises as `SystemError`.
    abort_message: [hooks.max_message]u8 = undefined,
    abort_len: u32 = 0,
    /// The datetime classes' type mirrors and slot cells (datetime.zig).
    datetime: datetime.Classes = .{},

    pub fn value(b: *const Bridge, h: u32) Value {
        assert(h != 0);
        assert(h < b.handle_top);
        return b.handles[h];
    }

    pub fn setValue(b: *Bridge, h: u32, v: Value) void {
        assert(h != 0);
        assert(h < b.handle_top);
        b.handles[h] = v;
    }

    /// A handle that roots `v`, or 0 when the C heap cannot grow the table.
    pub fn newHandle(b: *Bridge, v: Value) u32 {
        if (b.free_handle != 0) {
            const h = b.free_handle;
            b.free_handle = @intCast(b.handles[h].asSmall());
            b.handles[h] = v;
            return h;
        }
        if (b.handle_top == b.handle_cap and !b.growHandles()) return 0;
        const h = b.handle_top;
        b.handle_top += 1;
        b.handles[h] = v;
        assert(b.handle_top <= b.handle_cap);
        return h;
    }

    /// Free a handle at once, so its guest value may die (law X3).
    pub fn freeHandle(b: *Bridge, h: u32) void {
        assert(h >= first_free_slot);
        assert(h < b.handle_top);
        b.handles[h] = Value.small(b.free_handle).?;
        b.free_handle = h;
    }

    fn growHandles(b: *Bridge) bool {
        const cap = b.handle_cap * 2;
        const raw = b.heap.realloc(@ptrCast(b.handles), @as(usize, cap) * @sizeOf(Value)) orelse
            return false;
        b.handles = @ptrCast(@alignCast(raw));
        @memset(b.handles[b.handle_cap..cap], .none);
        b.handle_cap = cap;
        // Laws X1 and X2: the collector reads and rewrites the whole table.
        b.vm.extra_roots = b.handles[0..cap];
        return true;
    }

    /// Run a collection inside C. C holds only handles and mirrors, so nothing it holds moves.
    pub fn collect(b: *Bridge) void {
        gc.collect(b.vm);
        b.collections += 1;
        b.vm.collections += 1;
    }

    /// Charge one unit of fuel for an API call. The fuel stops at zero, and the instruction
    /// that called C then ends the run.
    pub fn charge(b: *Bridge, n: u64) void {
        if (n >= b.vm.fuel) {
            b.vm.fuel = 0;
            b.fuel_out = true;
            return;
        }
        b.vm.fuel -= n;
    }

    /// Check what the bridge keeps between C calls, for the simulation, and return the
    /// broken rule or null. Every mirror has a C reference (law X3) and a handle that names
    /// the guest cell of its identity (laws X1 and X2), no C frame is open (law X5), and the
    /// C heap stays in its buffer (law X7).
    pub fn verify(b: *const Bridge) ?[]const u8 {
        if (b.depth != 0) return "a C frame is open between slices";
        if (b.heap.top > b.heap.bytes.len) return "the C heap passed its buffer";
        if (!b.heap.verify()) return "the C heap's block links are broken";
        var i: u32 = 0;
        while (i < b.mirrors.cap) : (i += 1) {
            const slot = b.mirrors.at(i) orelse continue;
            const o: *Object = @ptrFromInt(slot.value);
            if (!b.heap.contains(o)) continue;
            const hd = b.heap.header(o);
            if (hd.kind != .mirror) continue;
            if (o.refcnt < 1) return "a mirror outlived its last reference";
            if (hd.handle < first_free_slot or hd.handle >= b.handle_top) return "a mirror has no handle";
            const v = b.handles[hd.handle];
            if (!v.isRef() or v.asRef() >= b.vm.heap.top) return "a mirror's handle names no cell";
            if (b.vm.heap.header(v.asRef()).id != slot.key) return "a mirror's handle names another cell";
        }
        return null;
    }

    /// The objects in the C heap: mirrors, C instances, and the values and containers C
    /// built, for the fuzz target's check that a program leaves none behind (law X3).
    pub fn objectCount(b: *const Bridge) u32 {
        var n: u32 = 0;
        var w: cheap.Heap.Walk = .{};
        while (b.heap.step(&w)) |p| switch (b.heap.header(p).kind) {
            .mirror, .instance, .value, .pending => n += 1,
            .raw, .ctype, .aligned => {},
        };
        assert(w.off == b.heap.top);
        return n;
    }

    pub fn addCallable(b: *Bridge, c: Callable) ?u32 {
        if (b.callable_len == b.callable_cap) {
            const cap: u32 = if (b.callable_cap == 0) 256 else b.callable_cap * 2;
            const size = @as(usize, cap) * @sizeOf(Callable);
            const raw = if (b.callable_cap == 0)
                b.heap.alloc(size)
            else
                b.heap.realloc(@ptrCast(b.callables), size);
            const fresh = raw orelse return null;
            b.callables = @ptrCast(@alignCast(fresh));
            b.callable_cap = cap;
        }
        b.callables[b.callable_len] = c;
        b.callable_len += 1;
        return first_index + b.callable_len - 1;
    }
};

/// Give `vm` the bridge of the C heap `buffer`, or none when the buffer is too small. The
/// handle table becomes the machine's extra roots (laws X1 and X2), and its slot 0 holds the
/// bridge's address, which reads as a float, so the collector leaves it alone.
pub fn attach(vm: *Vm, buffer: []align(16) u8) void {
    const b = init(buffer) orelse return;
    b.vm = vm;
    b.handles[0] = @fromBackingInt(@as(u64, @intFromPtr(b)));
    assert(b.handles[0].isFloat());
    vm.extra_roots = b.handles[0..b.handle_cap];
    assert(of(vm) == b);
}

/// The bridge of `vm`, or null for a machine without a C heap.
pub fn of(vm: *const Vm) ?*Bridge {
    if (vm.extra_roots.len < first_free_slot) return null;
    const v = vm.extra_roots[0];
    assert(v.isFloat());
    return @ptrFromInt(@as(usize, @intCast(@backingInt(v))));
}

/// The bridge state for the C heap `buffer`, or null without one.
fn init(buffer: []align(16) u8) ?*Bridge {
    if (buffer.len < 64 << 10) return null;
    var heap: cheap.Heap = .init(buffer);
    const raw = heap.alloc(@sizeOf(Bridge)) orelse return null;
    const cap: u32 = 256;
    const handles_raw = heap.alloc(cap * @sizeOf(Value)) orelse return null;
    const b: *Bridge = @ptrCast(raw);
    const handles: [*]Value = @ptrCast(handles_raw);
    @memset(handles[0..cap], .none);
    b.* = .{ .vm = undefined, .heap = heap, .handles = handles, .handle_cap = cap };
    assert(b.heap.top == heap.top);
    return b;
}

/// The bridge of the machine whose C code runs now, or null outside every C call.
pub fn running() ?*Bridge {
    return current;
}

/// The bridge of the machine whose C code runs now.
pub fn get() *Bridge {
    return current orelse @panic("a C API function ran outside a C call");
}

/// Make `vm`'s bridge current for a stretch of C, and restore the previous one after.
pub const Scope = struct {
    prev: ?*Bridge,

    pub fn enter(b: *Bridge, vm: *Vm) Scope {
        b.vm = vm;
        vm.extra_roots = b.handles[0..b.handle_cap];
        const prev = current;
        current = b;
        return .{ .prev = prev };
    }

    pub fn leave(s: Scope) void {
        current = s.prev;
    }
};

pub fn takeRerun(vm: *Vm) bool {
    const b = of(vm) orelse return false;
    if (!b.rerun) return false;
    b.rerun = false;
    return true;
}

pub fn inC(vm: *const Vm) bool {
    const b = of(vm) orelse return false;
    return b.depth > 0;
}

pub fn loaded(vm: *const Vm) bool {
    const b = of(vm) orelse return false;
    return b.loaded_any;
}

pub fn delivered(vm: *Vm, v: Value) void {
    const b = of(vm).?;
    b.setValue(result_slot, v);
    b.stopping = true;
}

pub fn callableName(vm: *Vm, index: u32) []const u8 {
    const b = of(vm).?;
    assert(index >= first_index);
    const c = b.callables[index - first_index];
    return std.mem.span(c.name);
}

/// The key of a C call made now: the running frame and instruction, and the fuel left.
fn keyOf(vm: *Vm, callable: u32) Pending {
    const frame = vm.roots.frame;
    if (frame == 0) return .{ .callable = callable, .fuel = vm.fuel, .used = true };
    return .{
        .frame = vm.heap.identity(frame),
        .pc = vm.frameInt(frame, vm_mod.F.pc),
        .callable = callable,
        .fuel = vm.fuel,
        .used = true,
    };
}

fn findPending(b: *Bridge, key: Pending) ?*Pending {
    for (&b.pending) |*p| {
        if (!p.used) continue;
        if (p.frame == key.frame and p.pc == key.pc and p.callable == key.callable and p.fuel == key.fuel) return p;
    }
    return null;
}

/// A free entry, or null when every entry waits on a rerun. A full table first releases the
/// entries of finished instructions, and only then the oldest consumed entry. An entry of
/// an instruction in flight must stay: a type call runs `__new__` and then `__init__` in one
/// instruction, and a rerun after `__init__` collects must find the instance `__new__` made
/// (law X4).
fn claimPending(b: *Bridge) ?*Pending {
    if (freePending(b)) |p| return p;
    prune(b.vm);
    if (freePending(b)) |p| return p;
    var oldest: ?*Pending = null;
    for (&b.pending) |*p| {
        assert(p.used);
        if (!p.consumed) continue;
        if (oldest == null or p.age < oldest.?.age) oldest = p;
    }
    const p = oldest orelse return null;
    releasePending(b, p);
    return p;
}

fn freePending(b: *Bridge) ?*Pending {
    for (&b.pending) |*p| {
        if (!p.used) return p;
    }
    return null;
}

/// Release each entry whose instruction finished, before a collection marks: its frame left
/// the chain of running frames or moved past the call. No rerun can commit it again, and its
/// handle would keep the result alive (law X3). An entry its instruction never consumed, such
/// as the NULL that ends a C iterator, goes too, or the table fills.
pub fn prune(vm: *Vm) void {
    const b = of(vm) orelse return;
    var kept: u32 = 0;
    for (&b.pending) |*p| {
        if (!p.used or p.frame == 0) continue;
        if (onChain(vm, p.frame, p.pc)) kept += 1 else releasePending(b, p);
    }
    assert(kept <= max_pending);
}

/// Prepare for a collection: prune the finished results, and measure the C heap's growth
/// from a full collection on, since a minor one never reaches the twins it promoted.
pub fn beforeCollect(vm: *Vm, minor: bool) void {
    const b = of(vm) orelse return;
    if (!minor) {
        b.heap.sweep();
        b.pressure_base = b.heap.used;
        b.deferred = false;
    }
    prune(vm);
}

/// Whether the running instruction stored a C result that its rerun commits. Nothing may run
/// before that rerun: a finalizer would spend fuel, so the rerun's key would miss the entry
/// and call C again (law X4).
pub fn awaitsRerun(vm: *Vm) bool {
    const b = of(vm) orelse return false;
    const frame = vm.roots.frame;
    if (frame == 0) return false;
    const id = vm.heap.identity(frame);
    const pc = vm.frameInt(frame, vm_mod.F.pc);
    for (&b.pending) |*p| {
        if (p.used and !p.consumed and p.frame == id and p.pc == pc) return true;
    }
    assert(id != 0);
    return false;
}

/// Whether the frame with identity `id` runs at `pc` on the current chain. A chain longer
/// than the bound counts as a match, which keeps the entry.
fn onChain(vm: *Vm, id: u32, pc: u32) bool {
    const max_chain: u32 = 1 << 20;
    var f = vm.roots.frame;
    var n: u32 = 0;
    while (f != 0 and n < max_chain) : (n += 1) {
        if (vm.heap.identity(f) == id) return vm.frameInt(f, vm_mod.F.pc) == pc;
        const back = vm.heap.field(f, vm_mod.F.back).*;
        f = if (back == .none) 0 else back.asRef();
    }
    assert(n <= max_chain);
    return n == max_chain;
}

fn releasePending(b: *Bridge, p: *Pending) void {
    assert(p.used);
    if (p.value != 0) b.freeHandle(p.value);
    if (p.exc != 0) b.freeHandle(p.exc);
    // The last reference runs the type's deallocator, whose C API calls need the bridge,
    // also when a collection or a top-level call releases the entry.
    if (p.result.obj) |o| {
        const scope = Scope.enter(b, b.vm);
        defer scope.leave();
        convert.decref(o);
    }
    p.* = .{};
}

/// Call the C callable behind `index` once for this instruction (law X4). A rerun of the
/// instruction finds the stored result and commits it without calling C again.
pub fn call(vm: *Vm, index: u32, a: Args) Err!Value {
    const b = of(vm).?;
    assert(index >= first_index);
    const k = index - first_index;
    assert(k < b.callable_len);
    const key = keyOf(vm, k);
    if (findPending(b, key)) |p| return commit(b, vm, p);
    if (b.depth >= max_depth) return vm.raiseMsg(.RecursionError, "C calls nest too deeply");
    const slot = claimPending(b) orelse
        return vm.raiseMsg(.RuntimeError, "too many C calls wait to complete");
    const scope = Scope.enter(b, vm);
    defer scope.leave();
    var frame: invoke.Frame = .{};
    // Arguments become mirrors before C runs. A guest allocation among them may ask for a
    // collection, which reruns the instruction with nothing called yet.
    invoke.prepare(b, b.callables[k], a, &frame) catch |err| {
        invoke.release(b, &frame);
        return err;
    };
    slot.* = key;
    const moved = vm.move_epoch;
    // Law X4: the only call of the C function for this instruction.
    var run: Run = .{ .b = b, .callable = b.callables[k], .frame = &frame };
    guarded(b, &run, slot);
    invoke.release(b, &frame);
    finishCall(b, slot);
    if (vm.move_epoch != moved) {
        b.rerun = true;
        return error.NeedGc;
    }
    if (press(b)) b.press_due = true;
    return commit(b, vm, slot);
}

/// One call into C that a guard runs: a callable with its frame, or an extension's init.
const Run = struct {
    b: *Bridge,
    callable: Callable = undefined,
    frame: ?*invoke.Frame = null,
    extension: ?Extension = null,
    result: invoke.Ret = .{},

    fn body(context: ?*anyopaque) callconv(.c) void {
        const r: *Run = @ptrCast(@alignCast(context.?));
        if (r.frame) |f| {
            r.result = invoke.run(r.b, r.callable, f);
        } else {
            r.result = .{ .obj = api.initModule(r.b, r.extension.?) };
        }
    }
};

extern fn zembed_guard(
    body: *const fn (?*anyopaque) callconv(.c) void,
    context: ?*anyopaque,
    slot: *?*anyopaque,
) c_int;

/// Run C under a guard and store its result in `slot`. An abort unwinds C to the guard: the
/// bridge restores its depth and current machine, drops any error C set, and the call raises
/// `SystemError`. The extension may hold half-built state and leak what its frames held.
fn guarded(b: *Bridge, run: *Run, slot: *Pending) void {
    const depth = b.depth;
    b.depth += 1;
    const aborted = zembed_guard(Run.body, run, &b.guard) != 0;
    b.depth = depth;
    if (!aborted) {
        slot.result = run.result;
        return;
    }
    current = b;
    b.setValue(error_slot, .none);
    slot.result = .{ .err = true };
    slot.aborted = true;
    assert(b.depth == depth);
}

/// Record what the C call left: its result, the error indicator, and the fuel.
pub fn finishCall(b: *Bridge, slot: *Pending) void {
    const vm = b.vm;
    b.pending_age += 1;
    slot.age = b.pending_age;
    slot.fuel_after = vm.fuel;
    slot.limit = b.fuel_out;
    b.fuel_out = false;
    const err = b.value(error_slot);
    if (err == .none) return;
    b.setValue(error_slot, .none);
    // CPython refuses a result that comes with an exception set.
    if (!slot.result.failed()) {
        if (slot.result.obj) |o| convert.decref(o);
        slot.result = .{ .err = true };
    }
    slot.exc = b.newHandle(err);
}

/// Whether the C call that returned asks for a full collection before the next instruction:
/// the C heap grew by an eighth of its buffer since the last full one began, or the
/// finalizers ran that a full collection queued while it deferred more. C objects that only a
/// twin keeps, such as numpy's arrays, die through the twin's finalizer, and the guest heap
/// alone never fills for them, as PyPy's cpyext adds memory pressure for C allocations. Only
/// a call outside C asks. The collection waits for the instruction to end, since a native
/// that calls C several times, such as `sorted` with a C key, cannot rerun them all.
fn press(b: *Bridge) bool {
    const vm = b.vm;
    if (vm.final_deferred) b.deferred = true;
    if (b.depth != 0) return false;
    const grown = b.heap.used -| b.pressure_base;
    const drained = b.deferred and vm.final_len == 0 and !vm.finalizing;
    if (grown <= b.heap.bytes.len / 8 and !drained) return false;
    assert(b.rerun == false);
    assert(b.depth == 0);
    return true;
}

/// Whether a C call asked for a full collection that has not started yet.
pub fn pressed(vm: *const Vm) bool {
    const b = of(vm) orelse return false;
    return b.press_due;
}

/// Clear the request for a full collection, and report whether one was due.
pub fn takePress(vm: *Vm) bool {
    const b = of(vm) orelse return false;
    const due = b.press_due;
    b.press_due = false;
    assert(!b.press_due);
    return due;
}

fn commit(b: *Bridge, vm: *Vm, p: *Pending) Err!Value {
    // A rerun refunded the fuel the C call spent, which belongs to the run.
    if (vm.fuel > p.fuel_after) vm.fuel = p.fuel_after;
    if (p.limit) {
        p.consumed = true;
        return error.Limit;
    }
    if (p.aborted) {
        const msg = b.abort_message[0..b.abort_len];
        const err = vm.raiseFmt(.SystemError, "{s}", .{msg});
        if (err == error.Raise) p.consumed = true;
        return err;
    }
    if (p.exc != 0) {
        p.consumed = true;
        return vm.throw(b.value(p.exc));
    }
    if (p.consumed) return b.value(p.value);
    if (p.result.failed()) return failedResult(b, vm, p);
    const scope = Scope.enter(b, vm);
    defer scope.leave();
    const moved = vm.move_epoch;
    const v = try invoke.toGuest(b, p.callable, p.result);
    const h = b.newHandle(v);
    if (h == 0) return vm.raiseMsg(.MemoryError, "the C heap is full");
    if (p.result.obj) |o| convert.decref(o);
    p.result = .{};
    p.value = h;
    p.consumed = true;
    // A conversion that ran Python or collected leaves the instruction's offsets stale.
    if (vm.move_epoch != moved) {
        b.rerun = true;
        return error.NeedGc;
    }
    return b.value(h);
}

/// A NULL result with no exception: the end of an iteration for `tp_iternext`, else an
/// error, as CPython reports it.
fn failedResult(b: *Bridge, vm: *Vm, p: *Pending) Err!Value {
    if (p.callable < b.callable_len) {
        const c = b.callables[p.callable];
        if (c.kind == .slot and c.slot == .next) return vm.raiseWith(.StopIteration, &.{});
    }
    return vm.raiseMsg(.SystemError, "a C function returned NULL without setting an exception");
}

pub fn callableOwner(vm: *Vm, index: u32) ?Value {
    const b = of(vm).?;
    const c = b.callables[index - first_index];
    const ty = c.ty orelse return null;
    return types.classValue(b, ty);
}

/// Set the error indicator to the exception instance `exc`.
pub fn setError(b: *Bridge, exc: Value) void {
    b.setValue(error_slot, exc);
}

/// Move the exception the guest raised into the error indicator.
pub fn raised(b: *Bridge) void {
    const vm = b.vm;
    const e = vm.roots.exc;
    vm.roots.exc = .none;
    setError(b, if (e == .none) vm.roots.memory_error else e);
}

fn fuelError(b: *Bridge) void {
    b.fuel_out = true;
    const e = b.value(fuel_slot);
    setError(b, if (e == .none) b.vm.roots.memory_error else e);
}

/// The payload type of the error union `f` returns.
fn Payload(comptime f: anytype) type {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}

/// Run guest work `f(ctx, b)` inside C. A collection it needs runs in place and the work
/// repeats, since C holds only handles and mirrors. An exception moves to the error
/// indicator, and the result is then null.
pub fn guest(b: *Bridge, ctx: anytype, comptime f: anytype) ?Payload(f) {
    var tries: u32 = 0;
    while (true) {
        if (f(ctx, b)) |v| return v else |err| switch (err) {
            error.NeedGc => {
                // A C call below stored its result and asks for its rerun, not a collection.
                if (b.rerun) {
                    b.rerun = false;
                    continue;
                }
                if (tries == 2) {
                    setError(b, b.vm.roots.memory_error);
                    return null;
                }
                tries += 1;
                b.collect();
            },
            error.Raise => {
                raised(b);
                return null;
            },
            error.Limit => {
                fuelError(b);
                return null;
            },
            error.TailCall, error.Entered => {
                b.vm.tail_frame = 0;
                setError(b, b.vm.roots.memory_error);
                return null;
            },
        }
    }
}

/// A call of a guest callable from C, by mirrors, which the retries of `guest` convert anew.
const CallCtx = struct {
    callable: *Object,
    args: []const *Object,
    kwargs: ?*Object,
};

const max_call_args = 64;

/// Whether a callable prepares a plain frame or returns its value, so C may enter it.
fn direct(vm: *Vm, f: Value) bool {
    if (!f.isRef()) return false;
    return switch (vm.heap.kind(f.asRef())) {
        .function, .native => true,
        .method => direct(vm, vm.heap.field(f.asRef(), 0).*) and vm.heap.kind(vm.heap.field(f.asRef(), 0).asRef()) != .method,
        else => false,
    };
}

fn prepareCall(ctx: CallCtx, b: *Bridge) Err!Vm.Outcome {
    const vm = b.vm;
    if (ctx.args.len > max_call_args) return vm.raiseMsg(.SystemError, "a C call passes too many arguments");
    var buf: [max_call_args]Value = undefined;
    const f = try convert.fromC(b, ctx.callable);
    for (ctx.args, 0..) |a, i| buf[i] = try convert.fromC(b, a);
    var kw: Value = if (ctx.kwargs) |k| try convert.fromC(b, k) else .none;
    if (kw.isRef() and vm.heap.kind(kw.asRef()) == .dict and coll.dictLen(vm, kw.asRef()) == 0) kw = .none;
    return prepareValue(b, f, buf[0..ctx.args.len], kw);
}

/// Prepare a call of `f` that C may enter: a plain frame or a value. Any other callee runs
/// inside the helper `call`, whose frame is plain.
fn prepareValue(b: *Bridge, f: Value, argv: []const Value, kw: Value) Err!Vm.Outcome {
    const vm = b.vm;
    if (direct(vm, f)) {
        if (call_mod.prepare(vm, f, .empty, argv, kw)) |outcome| {
            if (outcome != .frame or vm.preparedMode(outcome.frame) == .call) return outcome;
        } else |err| switch (err) {
            // A native that needs Python runs again inside the helper, as a plain call.
            error.TailCall => {
                vm.tail_frame = 0;
                vm.roots.tail_callee = .none;
                vm.roots.tail_args = .none;
                vm.roots.tail_kwargs = .none;
            },
            else => return err,
        }
    }
    const t = try object.newTuple(vm, argv);
    const h = try helperValue(b, "call");
    return call_mod.prepare(vm, h, .empty, &.{ f, t, kw }, .none);
}

const HelperCtx = struct { name: []const u8, args: []const *Object };

fn prepareHelper(ctx: HelperCtx, b: *Bridge) Err!Vm.Outcome {
    var buf: [8]Value = undefined;
    assert(ctx.args.len <= buf.len);
    for (ctx.args, 0..) |a, i| buf[i] = try convert.fromC(b, a);
    const f = try helperValue(b, ctx.name);
    return prepareValue(b, f, buf[0..ctx.args.len], .none);
}

/// Call the bridge's Python helper `name` from C, as `callPython` calls a callable.
pub fn callHelper(b: *Bridge, name: []const u8, args: []const *Object) ?*Object {
    const outcome = guest(b, HelperCtx{ .name = name, .args = args }, prepareHelper) orelse return null;
    return switch (outcome) {
        .value => |v| convert.toC(b, v),
        .frame => |frame| runFrame(b, frame),
        .none => convert.none(),
    };
}

/// Call the helper `name` as `callHelper` does, and leave its result in `result_slot`
/// instead of crossing it. Returns false with the error indicator set when it raised.
pub fn callHelperSlot(b: *Bridge, name: []const u8, args: []const *Object) bool {
    const outcome = guest(b, HelperCtx{ .name = name, .args = args }, prepareHelper) orelse return false;
    switch (outcome) {
        .value => |v| b.setValue(result_slot, v),
        .frame => |frame| return runFrameValue(b, frame),
        .none => b.setValue(result_slot, .none),
    }
    return true;
}

/// Run a prepared frame and leave its result in `result_slot`. Returns false with the error
/// indicator set when it raised.
pub fn runFrameValue(b: *Bridge, frame: u32) bool {
    const vm = b.vm;
    switch (vm.runCapi(frame)) {
        .returned => return true,
        .raised => raised(b),
        .fuel, .done => fuelError(b),
        .memory => setError(b, vm.roots.memory_error),
    }
    return false;
}

/// Call a guest callable from C and return a new reference to its result, or null with the
/// error indicator set. Python runs in a nested loop that never pauses (law X5).
pub fn callPython(b: *Bridge, callable: *Object, args: []const *Object, kwargs: ?*Object) ?*Object {
    const outcome = guest(b, CallCtx{ .callable = callable, .args = args, .kwargs = kwargs }, prepareCall) orelse
        return null;
    return switch (outcome) {
        .value => |v| convert.toC(b, v),
        .frame => |frame| runFrame(b, frame),
        .none => convert.none(),
    };
}

/// Run a prepared frame to its return in a nested loop, and return its result as a mirror.
pub fn runFrame(b: *Bridge, frame: u32) ?*Object {
    const vm = b.vm;
    switch (vm.runCapi(frame)) {
        .returned => {
            const v = b.value(result_slot);
            b.setValue(result_slot, .none);
            return convert.toC(b, v);
        },
        .raised => raised(b),
        .fuel, .done => fuelError(b),
        .memory => setError(b, vm.roots.memory_error),
    }
    return null;
}

/// A helper the bridge's Python module defines.
pub fn helperValue(b: *Bridge, name: []const u8) Err!Value {
    const vm = b.vm;
    const d = b.value(helpers_slot);
    const key = try text.intern(vm, name);
    return try coll.dictGet(vm, d.asRef(), key) orelse
        vm.raiseFmt(.SystemError, "C API helper {s} missing", .{name});
}

/// The registry entry of the extension `module`, by index.
pub fn findExtension(vm: *Vm, module: []const u8) ?u32 {
    _ = vm;
    const list: [*]const Extension = @ptrCast(&zembed_rt_extensions);
    var i: u32 = 0;
    while (i < max_extensions) : (i += 1) {
        const name = list[i].name orelse return null;
        if (std.mem.eql(u8, std.mem.span(name), module)) return i;
    }
    return null;
}

/// The pseudo callable of extension `i`'s init, which keys its pending result.
const extension_base: u32 = 0x8000_0000;

/// Import the extension `module`: run its init once per machine (law X4 keeps it once per
/// instruction too), record the module in `sys.modules`, and return it.
pub fn importExtension(vm: *Vm, module: []const u8) Err!?Value {
    const index = findExtension(vm, module) orelse return null;
    const b = of(vm) orelse return vm.raiseFmt(.ImportError, "the machine has no C heap for the extension {s}", .{module});
    if (b.modules[index] != 0) {
        const m = b.value(b.modules[index]);
        try coll.dictSet(vm, vm.roots.modules, try text.newStr(vm, module), m);
        return m;
    }
    // The key holds the fuel at the instruction's start, which every rerun restores. The
    // bridge's start spends fuel only on the first pass, so a key taken after it would miss
    // the stored module, and the init would run again.
    const key = keyOf(vm, extension_base + index);
    if (!b.started) {
        const moved = vm.move_epoch;
        try start(b, vm);
        if (vm.move_epoch != moved) {
            b.rerun = true;
            return error.NeedGc;
        }
    }
    // Law X6: from here the machine holds C state that no snapshot can carry.
    b.loaded_any = true;
    const m = if (findPending(b, key)) |p| try commit(b, vm, p) else try initExtension(b, vm, index, key);
    try coll.dictSet(vm, vm.roots.modules, try text.newStr(vm, module), m);
    if (b.modules[index] == 0) b.modules[index] = b.newHandle(m);
    return m;
}

fn initExtension(b: *Bridge, vm: *Vm, index: u32, key: Pending) Err!Value {
    const slot = claimPending(b) orelse
        return vm.raiseMsg(.RuntimeError, "too many C calls wait to complete");
    const scope = Scope.enter(b, vm);
    defer scope.leave();
    const list: [*]const Extension = @ptrCast(&zembed_rt_extensions);
    slot.* = key;
    slot.callable = extension_base + index;
    const moved = vm.move_epoch;
    var run: Run = .{ .b = b, .extension = list[index] };
    guarded(b, &run, slot);
    finishCall(b, slot);
    if (vm.move_epoch != moved) {
        b.rerun = true;
        return error.NeedGc;
    }
    return commit(b, vm, slot);
}

const helpers_source = @embedFile("helpers.py");

extern const zembed_helper_methods: abi.MethodDef;

/// Bind the C functions of `c/cython.c` that the helpers call into the helpers' module. A
/// rerun after a collection skips the functions it already bound.
fn bindHelperMethods(b: *Bridge, vm: *Vm) Err!void {
    const defs: [*]const abi.MethodDef = @ptrCast(&zembed_helper_methods);
    var i: u32 = 0;
    while (defs[i].name) |name| : (i += 1) {
        assert(i < 16);
        const d = b.value(helpers_slot).asRef();
        const key = try text.intern(vm, std.mem.span(name));
        if (try coll.dictGet(vm, d, key) != null) continue;
        const def = &defs[i];
        const index = b.addCallable(.{ .kind = .function, .flags = def.flags, .func = def.meth, .def = @constCast(def), .name = name }) orelse
            return vm.raiseMsg(.MemoryError, "");
        const f = try types.nativeCell(vm, index, std.mem.span(name), .builtin_function);
        vm.heap.field(f.asRef(), 1).* = .none;
        try coll.dictSet(vm, b.value(helpers_slot).asRef(), key, f);
    }
}

/// Start the bridge on its first extension: check the layouts, compile the helpers, and bind
/// the static types to the guest's classes. It may run Python and collect.
fn start(b: *Bridge, vm: *Vm) Err!void {
    const scope = Scope.enter(b, vm);
    defer scope.leave();
    if (!types.layoutMatches()) return vm.raiseMsg(.SystemError, "the C API layouts differ from the headers");
    if (b.value(helpers_slot) == .none) {
        const unit = try imports.compileSource(vm, helpers_source, "<capi>", false);
        const d = try coll.newDict(vm, 32);
        b.setValue(helpers_slot, d);
        const builtins = try coll.dictGet(vm, vm.roots.modules, try text.intern(vm, "builtins"));
        try coll.dictSet(vm, d.asRef(), vm.name(.__builtins__), builtins.?);
        try coll.dictSet(vm, d.asRef(), vm.name(.__name__), try text.intern(vm, "_capi"));
        const frame = try call_mod.moduleFrame(vm, unit, d.asRef());
        switch (vm.runCapi(frame)) {
            .returned => b.setValue(result_slot, .none),
            .raised => return error.Raise,
            .fuel, .done => return error.Limit,
            .memory => return vm.raiseMsg(.MemoryError, ""),
        }
    }
    try bindHelperMethods(b, vm);
    if (b.value(fuel_slot) == .none) {
        const msg = try text.newStr(vm, "the fuel ran out inside a C extension");
        b.setValue(fuel_slot, try object.newException(vm, vm.class(.RuntimeError), &.{msg}));
    }
    try types.start(b);
    b.started = true;
}
