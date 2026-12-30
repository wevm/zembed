//! Calls: binding arguments to a new frame, natives, class instantiation and generators.
//! `prepare` allocates whatever a call needs and returns a value or a frame to enter, so the
//! calling instruction commits only after every allocation succeeded.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const object = @import("object.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const coll = @import("coll.zig");
const ops = @import("ops.zig");
const code = @import("code.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Outcome = Vm.Outcome;
const F = vm_mod.F;
const C = vm_mod.C;
const Fn = vm_mod.Fn;
const K = vm_mod.K;

/// Arguments as a native receives them. Slices point into the heap and stay valid for the
/// instruction, since no collection runs inside one.
pub const Args = struct {
    self: Value = .empty,
    pos: []const Value = &.{},
    names: []const Value = &.{},
    kw: []const Value = &.{},

    pub fn count(a: Args) usize {
        return a.pos.len + @intFromBool(a.self != .empty);
    }

    /// Positional argument `i`, counting a bound receiver as the first.
    pub fn at(a: Args, i: usize) Value {
        if (a.self != .empty) {
            if (i == 0) return a.self;
            return a.pos[i - 1];
        }
        return a.pos[i];
    }

    pub fn kwarg(a: Args, vm: *Vm, key: []const u8) ?Value {
        for (a.names, a.kw) |n, v| {
            if (std.mem.eql(u8, text.slice(vm, n), key)) return v;
        }
        return null;
    }
};

/// Generator states.
pub const created: i64 = 0;
pub const suspended: i64 = 1;
pub const running: i64 = 2;
pub const closed: i64 = 3;

/// Generator fields.
pub const G = struct {
    pub const frame = 0;
    pub const name = 1;
    pub const qualname = 2;
    pub const state = 3;
    /// The exception a suspended generator handles in an `except` block, or None.
    pub const exc = 4;
    pub const count = 5;
};

/// Call with arguments on the stack and keyword names in a tuple, or None.
pub fn prepareStack(vm: *Vm, callee: Value, self: Value, args: []const Value, names: Value) Err!Outcome {
    if (names == .none) return prepareWith(vm, callee, self, .{ .pos = args });
    const n = object.tupleItems(vm, names.asRef());
    const pos = args[0 .. args.len - n.len];
    return prepareWith(vm, callee, self, .{ .pos = pos, .names = n, .kw = args[args.len - n.len ..] });
}

/// Call with keywords in a dict, or None.
pub fn prepare(vm: *Vm, callee: Value, self: Value, args: []const Value, kwargs: Value) Err!Outcome {
    if (kwargs == .none) return prepareWith(vm, callee, self, .{ .pos = args });
    if (!kwargs.isRef() or vm.heap.kind(kwargs.asRef()) != .dict) {
        return vm.typeError("Value after ** must be a mapping, not {s}", .{object.typeName(vm, kwargs)});
    }
    var names_buf: [256]Value = undefined;
    var values_buf: [256]Value = undefined;
    const n = coll.dictLen(vm, kwargs.asRef());
    const names = try scratch(vm, &names_buf, n);
    const values = try scratch(vm, &values_buf, n);
    var i: u32 = 0;
    var it = coll.DictIter.init(vm, kwargs.asRef());
    while (it.next(vm)) |entry| {
        if (!text.isStr(vm, entry.key)) return vm.raiseMsg(.TypeError, "keywords must be strings");
        names[i] = entry.key;
        values[i] = entry.value;
        i += 1;
    }
    return prepareWith(vm, callee, self, .{ .pos = args, .names = names[0..i], .kw = values[0..i] });
}

/// `self` followed by `pos`, in `buf` when it fits, else in a fresh tuple's items. A heap
/// slice stays put until the instruction ends, since a failed allocation retries it whole.
pub fn prepend(vm: *Vm, buf: []Value, self: Value, pos: []const Value) Err![]const Value {
    assert(self != .empty);
    const out = try scratch(vm, buf, @intCast(pos.len + 1));
    out[0] = self;
    @memcpy(out[1..], pos);
    assert(out.len == pos.len + 1);
    return out;
}

/// `n` slots, in `buf` when they fit, else in a fresh tuple's items.
pub fn scratch(vm: *Vm, buf: []Value, n: u32) Err![]Value {
    if (n <= buf.len) return buf[0..n];
    const t = try vm.heap.allocValues(.tuple, vm.class(.tuple), n, .none);
    const out = vm.heap.values(t);
    assert(out.len == n);
    return out;
}

pub fn prepareWith(vm: *Vm, callee: Value, self: Value, a: Args) Err!Outcome {
    if (!callee.isRef()) return notCallable(vm, callee);
    const off = callee.asRef();
    switch (vm.heap.kind(off)) {
        .function => return callFunction(vm, off, self, a),
        .method => {
            const f = vm.heap.field(off, 0).*;
            const bound = vm.heap.field(off, 1).*;
            if (self != .empty) {
                // A bound method called with a receiver: the receiver becomes the first argument.
                var buf: [64]Value = undefined;
                const pos = try prepend(vm, &buf, self, a.pos);
                return prepareWith(vm, f, bound, .{ .pos = pos, .names = a.names, .kw = a.kw });
            }
            return prepareWith(vm, f, bound, a);
        },
        .native => {
            const index: u32 = @intCast(vm.heap.field(off, 0).asSmall());
            const bound = vm.heap.field(off, 1).*;
            var args = a;
            if (bound != .empty) {
                if (self != .empty) {
                    var buf: [64]Value = undefined;
                    const pos = try prepend(vm, &buf, self, a.pos);
                    args = .{ .self = bound, .pos = pos, .names = a.names, .kw = a.kw };
                    return .{ .value = try natives.call(vm, index, args) };
                }
                args.self = bound;
            } else args.self = self;
            return .{ .value = try natives.call(vm, index, args) };
        },
        .class => return callClass(vm, off, self, a),
        .staticmethod => return prepareWith(vm, vm.heap.field(off, 0).*, self, a),
        else => {
            const method = try object.lookupSpecial(vm, callee, vm.name(.__call__)) orelse return notCallable(vm, callee);
            if (self != .empty) {
                var buf: [64]Value = undefined;
                const pos = try prepend(vm, &buf, self, a.pos);
                return prepareWith(vm, method, .empty, .{ .pos = pos, .names = a.names, .kw = a.kw });
            }
            return prepareWith(vm, method, .empty, a);
        },
    }
}

fn notCallable(vm: *Vm, callee: Value) Err {
    return vm.typeError("'{s}' object is not callable", .{object.typeName(vm, callee)});
}

/// `type.__call__(cls, ...)`: `__new__` then `__init__`, skipping a metaclass `__call__`.
pub fn callClassDirect(vm: *Vm, cls: u32, a: Args) Err!Outcome {
    return callClassInner(vm, cls, a, false);
}

fn callClass(vm: *Vm, cls: u32, self: Value, a: Args) Err!Outcome {
    assert(self == .empty or true);
    if (self != .empty) {
        var buf: [64]Value = undefined;
        const pos = try prepend(vm, &buf, self, a.pos);
        return callClass(vm, cls, .empty, .{ .pos = pos, .names = a.names, .kw = a.kw });
    }
    return callClassInner(vm, cls, a, true);
}

fn callClassInner(vm: *Vm, cls: u32, a: Args, use_meta: bool) Err!Outcome {
    if (cls == vm.class(.type) and a.pos.len == 1 and a.names.len == 0) {
        return .{ .value = .ref(object.classOf(vm, a.pos[0])) };
    }
    // `int(s)` for a short decimal string, which `int.__new__` would read the same way. It
    // charges the unit the native call would charge.
    const one_arg = a.pos.len == 1 and a.names.len == 0;
    if (cls == vm.class(.int) and one_arg and text.isExactStr(vm, a.pos[0])) {
        if (num.smallDecimal(text.slice(vm, a.pos[0]))) |n| if (Value.small(n)) |v| {
            try vm.charge(1);
            return .{ .value = v };
        };
    }
    const meta = object.classOf(vm, .ref(cls));
    if (use_meta and meta != vm.class(.type)) {
        const custom = try object.lookupClass(vm, meta, vm.name(.__call__));
        if (custom) |m| if (m.isRef() and vm.heap.kind(m.asRef()) == .function) {
            var buf: [64]Value = undefined;
            const pos = try prepend(vm, &buf, .ref(cls), a.pos);
            return prepareWith(vm, m, .empty, .{ .pos = pos, .names = a.names, .kw = a.kw });
        };
    }
    const new = try object.lookupClass(vm, cls, vm.name(.__new__)) orelse return vm.raiseMsg(.TypeError, "cannot create instances");
    const init = try object.lookupClass(vm, cls, vm.name(.__init__));
    const new_native = new.isRef() and vm.heap.kind(new.asRef()) == .native or
        (new.isRef() and vm.heap.kind(new.asRef()) == .staticmethod and isNative(vm, vm.heap.field(new.asRef(), 0).*));
    if (!new_native) return vm.preludeCall("_type_call", &.{ .ref(cls), try object.newTuple(vm, a.pos), try kwDict(vm, a) });
    const new_fn = if (vm.heap.kind(new.asRef()) == .staticmethod) vm.heap.field(new.asRef(), 0).* else new;
    const init_is_object = init == null or isObjectInit(vm, init.?);
    // `type.__new__` finishes in the prelude through a tail call, so a metaclass with its own
    // `__init__` runs both from the prelude's `_type_call`.
    if (!init_is_object and cls != vm.class(.type) and object.isSubclass(vm, cls, vm.class(.type))) {
        const type_init = try object.lookupClass(vm, vm.class(.type), vm.name(.__init__));
        if (init.? != type_init.?) return vm.preludeCall("_type_call", &.{ .ref(cls), try object.newTuple(vm, a.pos), try kwDict(vm, a) });
    }
    const instance = try natives.construct(vm, new_fn, cls, a, init_is_object);
    if (!object.isInstance(vm, instance, cls)) return .{ .value = instance };
    if (init_is_object) return .{ .value = instance };
    const init_fn = init.?;
    if (init_fn.isRef() and vm.heap.kind(init_fn.asRef()) == .function) {
        const outcome = try callFunction(vm, init_fn.asRef(), instance, a);
        switch (outcome) {
            .frame => |f| {
                vm.setFrameInt(f, F.mode, @backingInt(vm_mod.Mode.init));
                vm.heap.field(f, F.extra).* = instance;
                return outcome;
            },
            else => return vm.raiseMsg(.TypeError, "__init__ must not be a generator"),
        }
    }
    if (init_fn.isRef() and vm.heap.kind(init_fn.asRef()) == .native) {
        var args = a;
        args.self = instance;
        _ = natives.call(vm, @intCast(vm.heap.field(init_fn.asRef(), 0).asSmall()), args) catch |err| switch (err) {
            // A native `__init__` that needs Python runs it as the class call's init frame.
            error.TailCall => {
                const outcome = try vm.prepareTail();
                switch (outcome) {
                    .frame => |f| {
                        vm.setFrameInt(f, F.mode, @backingInt(vm_mod.Mode.init));
                        vm.heap.field(f, F.extra).* = instance;
                        return outcome;
                    },
                    else => return .{ .value = instance },
                }
            },
            else => return err,
        };
        return .{ .value = instance };
    }
    return vm.preludeCall("_type_call", &.{ .ref(cls), try object.newTuple(vm, a.pos), try kwDict(vm, a) });
}

fn isNative(vm: *Vm, v: Value) bool {
    return v.isRef() and vm.heap.kind(v.asRef()) == .native;
}

fn isObjectInit(vm: *Vm, init: Value) bool {
    if (!isNative(vm, init)) return false;
    return natives.isObjectInit(@intCast(vm.heap.field(init.asRef(), 0).asSmall()));
}

pub fn kwDict(vm: *Vm, a: Args) Err!Value {
    if (a.names.len == 0) return .none;
    const d = try coll.newDict(vm, @intCast(a.names.len));
    for (a.names, a.kw) |n, v| try kwSet(vm, d.asRef(), n, v);
    return d;
}

/// Stores a keyword argument in a `**kwargs` dict. A name of a str subclass keeps its object
/// but takes the hash of its text, since a call cannot run its Python `__hash__` here.
fn kwSet(vm: *Vm, d: u32, key: Value, value: Value) Err!void {
    const cell = text.cellOf(vm, key);
    assert(cell != 0);
    const hash = try ops.hashOf(vm, key) orelse text.hashStr(vm, cell);
    try coll.dictSetHashed(vm, d, key, value, hash);
}

fn qualname(vm: *Vm, func: u32) []const u8 {
    return text.slice(vm, vm.heap.field(func, Fn.qualname).*);
}

/// Bind arguments to a fresh frame for `func`. A generator function returns its generator.
pub fn callFunction(vm: *Vm, func: u32, self: Value, a: Args) Err!Outcome {
    // The prelude's helpers are native code in CPython, so only the machine's bound holds
    // them, and a call of one at the limit `sys.setrecursionlimit` set still works.
    if (vm.depth >= vm.recursion_limit) {
        const helper = vm.heap.field(func, Fn.globals).asRef() == vm.roots.prelude;
        if (!helper or vm.depth >= vm_mod.max_depth) {
            return vm.raiseMsg(.RecursionError, "maximum recursion depth exceeded");
        }
    }
    const c = vm.heap.field(func, Fn.code_).asRef();
    const frame = try newFrame(vm, c, vm.heap.field(func, Fn.globals).asRef(), .none);
    try bind(vm, func, c, frame, self, a);
    try makeCells(vm, func, c, frame);
    const names = [_]Value{ vm.heap.field(func, Fn.name).*, vm.heap.field(func, Fn.qualname).* };
    if (try lazyResult(vm, frame, names)) |g| return .{ .value = g };
    return .{ .frame = frame };
}

/// The generator that runs `frame` when the frame's code yields or awaits, or null for a frame
/// that runs at once. `names` holds the generator's `__name__` and `__qualname__`.
pub fn lazyResult(vm: *Vm, frame: u32, names: [2]Value) Err!?Value {
    assert(vm.heap.kind(frame) == .frame);
    assert(vm.heap.field(frame, F.gen).* == .none);
    const flags = vm.codeInt(vm.codeOf(frame), C.flags);
    const lazy = code.flags.generator | code.flags.coroutine | code.flags.async_generator;
    if (flags & lazy == 0) return null;
    const cls: vm_mod.Cls = if (flags & code.flags.coroutine != 0)
        .coroutine
    else if (flags & code.flags.async_generator != 0) .async_generator else .generator;
    const g = try vm.heap.allocValues(.generator, vm.class(cls), G.count, .none);
    vm.heap.field(g, G.frame).* = .ref(frame);
    vm.heap.field(g, G.name).* = names[0];
    vm.heap.field(g, G.qualname).* = names[1];
    vm.heap.field(g, G.state).* = Value.small(created).?;
    vm.heap.field(frame, F.gen).* = .ref(g);
    return .ref(g);
}

/// A frame for code `c`. Its handler blocks, locals and cells start as `empty`,
/// and its value stack stays unwritten, since nothing reads above the stack pointer.
pub fn newFrame(vm: *Vm, c: u32, globals: u32, locals: Value) Err!u32 {
    const lay = vm.layoutOf(c);
    const frame = try vm.heap.allocUninit(.frame, vm.class(.frame), lay.frame_size);
    const v = vm.heap.values(frame);
    assert(v.len == lay.frame_size);
    assert(lay.stack_base <= v.len);
    v[F.code_] = .ref(c);
    v[F.globals] = .ref(globals);
    v[F.locals] = locals;
    v[F.back] = .none;
    v[F.pc] = Value.small(0).?;
    v[F.sp] = Value.small(lay.stack_base).?;
    v[F.bp] = Value.small(0).?;
    v[F.mode] = Value.small(@backingInt(vm_mod.Mode.call)).?;
    v[F.arg] = Value.small(0).?;
    v[F.extra] = .none;
    v[F.gen] = .none;
    v[F.tline] = Value.small(vm_mod.at_resume).?;
    v[F.tpc] = Value.small(0).?;
    @memset(v[F.head..lay.stack_base], .empty);
    return frame;
}

pub fn moduleFrame(vm: *Vm, c: u32, globals: u32) Err!u32 {
    return newFrame(vm, c, globals, .none);
}

fn varname(vm: *Vm, c: u32, i: u32) Value {
    return object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef())[i];
}

// Bind positional and keyword arguments, defaults, *args and **kwargs into the frame's locals.
fn bind(vm: *Vm, func: u32, c: u32, frame: u32, self: Value, a0: Args) Err!void {
    var a = a0;
    if (self != .empty) {
        assert(a.self == .empty);
        a.self = self;
    }
    const argcount = vm.codeInt(c, C.argcount);
    const posonly = vm.codeInt(c, C.posonly);
    const kwonly = vm.codeInt(c, C.kwonly);
    const flags = vm.codeInt(c, C.flags);
    const base = vm.localsBase(c);
    const npos: u32 = @intCast(a.count());
    const take = @min(npos, argcount);
    const locals = vm.heap.values(frame)[base..];
    for (0..take) |i| locals[i] = a.at(i);
    var slot = argcount + kwonly;
    if (flags & code.flags.varargs != 0) {
        const n = npos -| argcount;
        const t: Value = if (n == 0) try object.newTuple(vm, &.{}) else blk: {
            const r = try vm.heap.allocValues(.tuple, vm.class(.tuple), n, .none);
            for (vm.heap.values(r), 0..) |*slot_v, i| slot_v.* = a.at(argcount + i);
            break :blk .ref(r);
        };
        vm.heap.values(frame)[base + slot] = t;
        slot += 1;
    }
    var kwdict: ?u32 = null;
    if (flags & code.flags.varkeywords != 0) {
        const d = try coll.newDict(vm, 0);
        kwdict = d.asRef();
        vm.heap.values(frame)[base + slot] = d;
    }
    for (a.names, a.kw) |key, value| {
        const index = findParam(vm, c, key, posonly, argcount + kwonly);
        if (index) |i| {
            const dest = &vm.heap.values(frame)[base + i];
            if (dest.* != .empty) return vm.typeError("{s}() got multiple values for argument '{s}'", .{ qualname(vm, func), text.slice(vm, key) });
            dest.* = value;
        } else if (kwdict) |d| {
            try kwSet(vm, d, key, value);
        } else if (findParam(vm, c, key, 0, posonly) != null) {
            return vm.typeError("{s}() got some positional-only arguments passed as keyword arguments: '{s}'", .{ qualname(vm, func), text.slice(vm, key) });
        } else {
            return vm.typeError("{s}() got an unexpected keyword argument '{s}'", .{ qualname(vm, func), text.slice(vm, key) });
        }
    }
    // Keyword errors come before extra positional arguments, as in CPython's frame setup.
    if (npos > argcount and flags & code.flags.varargs == 0) {
        var kwonly_given: u32 = 0;
        for (vm.heap.values(frame)[base + argcount ..][0..kwonly]) |v| kwonly_given += @intFromBool(v != .empty);
        return tooMany(vm, func, c, .{ .given = npos, .kwonly_given = kwonly_given });
    }
    try fillDefaults(vm, func, c, frame, argcount, kwonly);
}

fn findParam(vm: *Vm, c: u32, key: Value, from: u32, to: u32) ?u32 {
    const names = object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef());
    // A keyword the compiler interned is the parameter's own string, so identity decides
    // most calls before any text compares.
    for (names[from..to], from..) |name, at| if (name == key) return @intCast(at);
    const k = text.slice(vm, key);
    var i = from;
    while (i < to) : (i += 1) {
        if (std.mem.eql(u8, text.slice(vm, names[i]), k)) return i;
    }
    return null;
}

fn fillDefaults(vm: *Vm, func: u32, c: u32, frame: u32, argcount: u32, kwonly: u32) Err!void {
    const base = vm.localsBase(c);
    const defaults = vm.heap.field(func, Fn.defaults).*;
    const nd: u32 = if (defaults == .none) 0 else object.tupleLen(vm, defaults.asRef());
    var missing: [64]u32 = undefined;
    var nmissing: u32 = 0;
    for (0..argcount) |idx| {
        const i: u32 = @intCast(idx);
        const dest = &vm.heap.values(frame)[base + i];
        if (dest.* != .empty) continue;
        // A guest may assign more defaults than the function has parameters, and the last count.
        const after = argcount - i;
        if (after <= nd) {
            dest.* = object.tupleItems(vm, defaults.asRef())[nd - after];
        } else if (nmissing < missing.len) {
            missing[nmissing] = i;
            nmissing += 1;
        }
    }
    if (nmissing > 0) return missingArgs(vm, func, c, missing[0..nmissing], "positional");
    const kwdefaults = vm.heap.field(func, Fn.kwdefaults).*;
    for (argcount..argcount + kwonly) |idx| {
        const i: u32 = @intCast(idx);
        const dest = &vm.heap.values(frame)[base + i];
        if (dest.* != .empty) continue;
        if (kwdefaults != .none) {
            if (try coll.dictGet(vm, kwdefaults.asRef(), varname(vm, c, i))) |v| {
                dest.* = v;
                continue;
            }
        }
        if (nmissing < missing.len) {
            missing[nmissing] = i;
            nmissing += 1;
        }
    }
    if (nmissing > 0) return missingArgs(vm, func, c, missing[0..nmissing], "keyword-only");
}

fn missingArgs(vm: *Vm, func: u32, c: u32, missing: []const u32, kind: []const u8) Err {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const plural: []const u8 = if (missing.len == 1) "" else "s";
    w.print("{s}() missing {d} required {s} argument{s}: ", .{ qualname(vm, func), missing.len, kind, plural }) catch {};
    for (missing, 0..) |i, n| {
        if (n > 0) {
            const sep: []const u8 = if (n + 1 == missing.len) (if (missing.len > 2) ", and " else " and ") else ", ";
            w.writeAll(sep) catch {};
        }
        w.print("'{s}'", .{text.slice(vm, varname(vm, c, i))}) catch {};
    }
    return vm.raiseMsg(.TypeError, w.buffered());
}

const TooMany = struct { given: u32, kwonly_given: u32 };

/// The TypeError of extra positional arguments, with CPython's count of the keyword-only
/// arguments the call also passed.
fn tooMany(vm: *Vm, func: u32, c: u32, n: TooMany) Err {
    const argcount = vm.codeInt(c, C.argcount);
    assert(n.given > argcount);
    const defaults = vm.heap.field(func, Fn.defaults).*;
    const nd: u32 = if (defaults == .none) 0 else object.tupleLen(vm, defaults.asRef());
    var sig_buf: [48]u8 = undefined;
    const sig = if (nd > 0)
        std.fmt.bufPrint(&sig_buf, "from {d} to {d}", .{ @as(i64, argcount) - nd, argcount }) catch ""
    else
        std.fmt.bufPrint(&sig_buf, "{d}", .{argcount}) catch "";
    const plural: []const u8 = if (nd > 0 or argcount != 1) "s" else "";
    var kw_buf: [96]u8 = undefined;
    const kw = if (n.kwonly_given == 0) "" else std.fmt.bufPrint(&kw_buf, " positional argument{s} (and {d} keyword-only argument{s})", .{
        if (n.given != 1) "s" else "", n.kwonly_given, if (n.kwonly_given != 1) "s" else "",
    }) catch "";
    const was: []const u8 = if (n.given == 1 and n.kwonly_given == 0) "was" else "were";
    return vm.typeError("{s}() takes {s} positional argument{s} but {d}{s} {s} given", .{ qualname(vm, func), sig, plural, n.given, kw, was });
}

fn makeCells(vm: *Vm, func: u32, c: u32, frame: u32) Err!void {
    return fillCells(vm, c, frame, vm.heap.field(func, Fn.closure).*);
}

/// Creates the frame's cells for `c`'s cell variables and stores the closure's cells after them.
pub fn fillCells(vm: *Vm, c: u32, frame: u32, closure: Value) Err!void {
    const cells = vm.heap.field(c, C.cellvars).asRef();
    const ncells = object.tupleLen(vm, cells);
    const cbase = vm.cellsBase(c);
    const lbase = vm.localsBase(c);
    if (ncells > 0) {
        const params = vm.heap.field(c, C.cell_params).*;
        for (0..ncells) |i| {
            const cell = try vm.heap.allocValues(.cell, vm.class(.cell), 1, .empty);
            var start: i32 = -1;
            if (params != .none) {
                const bytes = vm.heap.data(params.asRef());
                start = std.mem.readInt(i32, bytes[i * 4 ..][0..4], .little);
            }
            if (start >= 0) {
                const p: u32 = @intCast(start);
                vm.heap.field(cell, 0).* = vm.heap.values(frame)[lbase + p];
            }
            vm.heap.values(frame)[cbase + i] = .ref(cell);
        }
    }
    if (closure != .none) {
        const items = object.tupleItems(vm, closure.asRef());
        for (items, 0..) |cell, i| vm.heap.values(frame)[cbase + ncells + i] = cell;
    }
}

// Generators.

fn genOf(vm: *Vm, frame: u32) u32 {
    return vm.heap.field(frame, F.gen).asRef();
}

/// Resume a generator's frame with `value`. Returns the frame to enter, or null when the
/// generator has finished.
pub fn resumeGen(vm: *Vm, g: u32, value: Value) Err!?u32 {
    const state = vm.heap.field(g, G.state).asSmall();
    const frame = vm.heap.field(g, G.frame).asRef();
    switch (state) {
        running => return vm.raiseMsg(.ValueError, "generator already executing"),
        closed => return null,
        created => if (value != .none) {
            const what = genWord(vm, g);
            return vm.typeError("can't send non-None value to a just-started {s}", .{what});
        },
        else => {},
    }
    if (state != created) {
        const s = vm.frameInt(frame, F.sp);
        vm.heap.values(frame)[s] = value;
        vm.setFrameInt(frame, F.sp, s + 1);
    }
    vm.heap.field(g, G.state).* = Value.small(running).?;
    vm.setFrameInt(frame, F.mode, @backingInt(vm_mod.Mode.gen_call));
    enterExcState(vm, g, frame);
    return frame;
}

/// The slot of a generator frame's outermost `except` block that keeps the exception handled
/// outside it, or null when the frame is in no `except` block.
fn outerExcept(vm: *Vm, frame: u32) ?u32 {
    const n = vm.frameInt(frame, F.bp);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (vm.heap.field(frame, F.head + 2 * i).asSmall() < 0) {
            const level: u32 = @intCast(vm.heap.field(frame, F.head + 2 * i + 1).asSmall());
            assert(level < vm.frameValues(frame).len);
            return level;
        }
    }
    return null;
}

/// A generator suspended in an `except` block resumes handling its own exception, and the
/// block now restores its new caller's exception when it ends, as CPython's per-generator
/// exception state does.
pub fn enterExcState(vm: *Vm, g: u32, frame: u32) void {
    const level = outerExcept(vm, frame) orelse return;
    vm.frameValues(frame)[level] = vm.roots.handled;
    vm.roots.handled = vm.heap.field(g, G.exc).*;
    vm.heap.field(g, G.exc).* = .none;
}

/// Whether generator frame `frame` suspended in an `except` block, so the handled exception
/// is its own and not its caller's.
pub fn inExcept(vm: *Vm, frame: u32) bool {
    assert(vm.heap.kind(frame) == .frame);
    return outerExcept(vm, frame) != null;
}

/// A generator that suspends in an `except` block keeps its exception, and its caller sees
/// its own again.
fn leaveExcState(vm: *Vm, g: u32, frame: u32) void {
    const level = outerExcept(vm, frame) orelse return;
    vm.heap.field(g, G.exc).* = vm.roots.handled;
    vm.roots.handled = vm.frameValues(frame)[level];
}

fn genWord(vm: *Vm, g: u32) []const u8 {
    const cls = object.classOf(vm, .ref(g));
    if (cls == vm.class(.coroutine)) return "coroutine";
    if (cls == vm.class(.async_generator)) return "async generator";
    return "generator";
}

pub fn yieldValue(vm: *Vm, value: Value) Err!void {
    const frame = vm.roots.frame;
    const g = genOf(vm, frame);
    const pc = vm.frameInt(frame, F.pc);
    vm.commit(1, &.{}, pc + code.Op.yield_value.size());
    vm.heap.field(g, G.state).* = Value.small(suspended).?;
    leaveExcState(vm, g, frame);
    // A resumed generator reports a new call and a new return to tracing.
    vm.heap.header(frame).flags &= ~(heap_mod.traced_call | heap_mod.traced_ret);
    const back = vm.heap.field(frame, F.back).asRef();
    vm.heap.field(frame, F.back).* = .none;
    vm.roots.frame = back;
    vm.depth -= 1;
    const s = vm.sp();
    vm.frameValues(back)[s] = value;
    vm.setFrameInt(back, F.sp, s + 1);
}

pub fn generatorReturn(vm: *Vm, value: Value) Err!void {
    const frame = vm.roots.frame;
    const g = genOf(vm, frame);
    const mode: vm_mod.Mode = @fromBackingInt(@as(u8, @intCast(vm.frameInt(frame, F.mode))));
    const arg = vm.frameInt(frame, F.arg);
    const is_async = object.classOf(vm, .ref(g)) == vm.class(.async_generator);
    if (mode == .gen_call) {
        // Build the StopIteration before leaving, so a failed allocation retries the return.
        const cls: vm_mod.Cls = if (is_async) .StopAsyncIteration else .StopIteration;
        const e = if (value == .none or is_async)
            try object.newException(vm, vm.class(cls), &.{})
        else
            try object.newException(vm, vm.class(cls), &.{value});
        finishGen(vm, frame, g);
        return vm.throw(e);
    }
    // Tracing reports the loop's StopIteration. Its frame exists before the state changes, so
    // a failed allocation retries the return.
    const looping = mode == .iternext or mode == .send;
    const report = if (looping and vm.tracing()) try vm.traceStopIteration(frame, value) else 0;
    finishGen(vm, frame, g);
    if (report != 0) {
        // The event reports at the loop's own line, so the frame jumps to the exit after it.
        const here = vm.frameInt(vm.roots.frame, F.pc);
        if (mode == .iternext) vm.commit(1, &.{}, here) else vm.commit(1, &.{value}, here);
        return vm.traceEnter(report, arg);
    }
    switch (mode) {
        .iternext => vm.commit(1, &.{}, arg),
        .send => vm.commit(1, &.{value}, arg),
        else => vm.commit(0, &.{value}, vm.frameInt(vm.roots.frame, F.pc)),
    }
}

fn finishGen(vm: *Vm, frame: u32, g: u32) void {
    vm.heap.field(g, G.state).* = Value.small(closed).?;
    const back = vm.heap.field(frame, F.back).asRef();
    vm.heap.field(frame, F.back).* = .none;
    vm.roots.frame = back;
    vm.depth -= 1;
}

/// An exception leaves a generator frame: the generator closes, and a StopIteration raised
/// inside it becomes a RuntimeError (PEP 479).
pub fn generatorRaised(vm: *Vm, frame: u32) Err!void {
    const g = genOf(vm, frame);
    const e = vm.roots.exc;
    const stop = object.isInstance(vm, e, vm.class(.StopIteration));
    const async_stop = object.classOf(vm, .ref(g)) == vm.class(.async_generator) and
        object.isInstance(vm, e, vm.class(.StopAsyncIteration));
    if (stop or async_stop) {
        const kind = genWord(vm, g);
        var buf: [96]u8 = undefined;
        const what: []const u8 = if (async_stop) "StopAsyncIteration" else "StopIteration";
        const msg = std.fmt.bufPrint(&buf, "{s} raised {s}", .{ kind, what }) catch unreachable;
        const s = try text.newStr(vm, msg);
        const err = try object.newException(vm, vm.class(.RuntimeError), &.{s});
        try object.setCause(vm, err, e);
        vm.roots.exc = err;
    }
    vm.heap.field(g, G.state).* = Value.small(closed).?;
}

/// `send`: drive the iterator below the top with the top value.
pub fn send(vm: *Vm, target: u32, next: u32) Err!void {
    const it = vm.peek(2);
    const value = vm.peek(1);
    if (it.isRef() and vm.heap.kind(it.asRef()) == .generator) {
        const frame = try resumeGen(vm, it.asRef(), value) orelse return vm.commit(2, &.{.none}, target);
        vm.commit(1, &.{}, next);
        vm.enter(frame, .send, target);
        return;
    }
    const outcome = (if (value == .none)
        @import("ops.zig").next(vm, it)
    else
        callMethodByName(vm, it, vm.name(.send), &.{value})) catch |err| switch (err) {
        error.TailCall => try vm.prepareTail(),
        else => return err,
    };
    switch (outcome) {
        .value => |v| {
            if (v == .empty) return vm.commit(2, &.{.none}, target);
            vm.commit(1, &.{v}, next);
        },
        .frame => |f| {
            vm.commit(1, &.{}, next);
            vm.enter(f, .send, target);
        },
        .none => unreachable,
    }
}

pub fn callMethodByName(vm: *Vm, receiver: Value, key: Value, args: []const Value) Err!Outcome {
    const m = try object.lookupSpecial(vm, receiver, key) orelse {
        return vm.typeError("'{s}' object has no attribute '{s}'", .{ object.typeName(vm, receiver), text.slice(vm, key) });
    };
    return prepare(vm, m, .empty, args, .none);
}
