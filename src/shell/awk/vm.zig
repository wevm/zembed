//! The machine that runs compiled awk code (`code.zig`): a value stack, the globals, a
//! stack of function frames with their locals, and the current record and its fields.
//!
//! One loop dispatches every instruction, so a user function call pushes a frame instead
//! of a native one. Each instruction spends one unit of the shell's fuel, which bounds the
//! loop. Fields split lazily, on the first read of a field or of `NF`.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("../interp.zig");
const regex = @import("../regex.zig");
const code = @import("code.zig");
const value = @import("value.zig");
const lex = @import("lex.zig");
const funcs = @import("funcs.zig");
const io = @import("io.zig");
const Value = value.Value;
const Shell = interp.Shell;
const Op = code.Op;
const slot = code.slot;

pub const Error = error{ OutOfMemory, Limit, Fatal };

pub const Array = std.StringArrayHashMapUnmanaged(Value);

/// A variable: a scalar, an array, or a parameter that names the caller's untyped
/// variable until it becomes one or the other.
pub const Cell = union(enum) { val: Value, arr: *Array, alias: Loc };

/// Where a variable lives: a global slot, or an absolute index into the locals.
pub const Loc = struct { local: bool, index: u32 };

pub const Ref = union(enum) {
    none,
    loc: Loc,
    elem: struct { arr: *Array, key: Bytes },
    field: u32,
};

/// A stack entry: a value, a reference, or a regular expression literal.
pub const Item = union(enum) { val: Value, ref: Ref, re: u32 };

pub const Outcome = enum { done, next, nextfile, exit };

const Frame = struct { ret: u32, base: u32, stack: u32, iters: u32 };
const Iter = struct { keys: []const Bytes, pos: u32 };

/// The deepest function recursion, as a bound on the frame stack.
pub const max_depth = 4096;

pub const Vm = struct {
    /// Scratch for one record's values, which `records` resets once it has read the next.
    a: Allocator,
    /// Memory that outlives a record: arrays, globals, streams, regexes and the VM's stacks.
    keep: Allocator,
    /// The arena behind `a`.
    scratch: *std.heap.ArenaAllocator,
    sh: *Shell,
    p: *const code.Program,
    globals: []Cell,
    pc: u32 = 0,
    locals: std.ArrayList(Cell) = .empty,
    stack: std.ArrayList(Item) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    iters: std.ArrayList(Iter) = .empty,
    record: Bytes = "",
    fields: std.ArrayList(Value) = .empty,
    split_done: bool = true,
    record_fs: Bytes = " ",
    /// The fields of the record as `ensureSplit` cuts them, reused by every record.
    parts: std.ArrayList(Bytes) = .empty,
    /// The text `print` builds, reused by every statement.
    line: std.ArrayList(u8) = .empty,
    ranges: []bool,
    cache: std.StringHashMapUnmanaged(regex.Regex) = .empty,
    statics: []?regex.Regex,
    /// Scratch for regex searches, reset after each.
    search: std.heap.ArenaAllocator,
    input: io.Input = .{},
    streams: std.StringArrayHashMapUnmanaged(io.Stream) = .empty,
    status: u8 = 0,
    seed: f64 = 0,
    rand_state: u64 = 0,

    /// Reports a fatal error and returns `error.Fatal`. It stays out of line, so the hot
    /// functions that can fail save no registers for it.
    pub noinline fn fatal(vm: *Vm, comptime fmt: []const u8, args: anytype) Error {
        @branchHint(.cold);
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const text = vm.a.print("awk: cmd. line:1: fatal: " ++ fmt ++ "\n", args) catch
            return error.OutOfMemory;
        vm.sh.write(2, text) catch {};
        vm.status = 2;
        return error.Fatal;
    }

    /// The string form of a value, with CONVFMT.
    pub fn toStr(vm: *Vm, v: Value) Error!Bytes {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (v.tag != .num) return value.toStr(vm.a, v, "");
        return value.toStr(vm.a, v, try vm.special(slot.convfmt));
    }

    /// The string value of a special variable that holds a scalar.
    pub fn special(vm: *Vm, s: u32) Error!Bytes {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s < code.specials.len);
        const c = vm.globals[s];
        if (c != .val) return "";
        if (c.val.tag != .num) return c.val.s;
        return value.toStr(vm.a, c.val, "%.6g");
    }

    pub fn setGlobal(vm: *Vm, s: u32, v: Value) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s < vm.globals.len);
        if (s == slot.nf) return vm.setNf(v.toNum());
        // Each record sets RT, mostly to the text it held, which needs no new copy.
        const c = vm.globals[s];
        if (c == .val and c.val.tag == v.tag and c.val.n == v.n and std.mem.eql(u8, c.val.s, v.s))
            return;
        vm.globals[s] = .{ .val = try vm.persist(v) };
    }

    /// Frees the scratch of the record that ended, keeping its memory for the next.
    pub fn resetScratch(vm: *Vm) void {
        assert(vm.stack.items.len == 0);
        _ = vm.scratch.reset(.retain_capacity);
    }

    /// A copy of `v` whose text outlives the record.
    pub fn persist(vm: *Vm, v: Value) Error!Value {
        assert(v.s.len <= max_len);
        if (v.tag == .num or v.s.len == 0) return v;
        var out = v;
        out.s = try vm.keep.dupe(u8, v.s);
        assert(out.s.len == v.s.len);
        return out;
    }

    /// Sets element `key` of `arr` to `v`, both copied to outlive the record.
    pub fn putElem(vm: *Vm, arr: *Array, subscript: Bytes, v: Value) Error!void {
        assert(subscript.len <= max_len);
        const kept = try vm.persist(v);
        const g = try arr.getOrPut(vm.keep, subscript);
        if (!g.found_existing) g.key_ptr.* = try vm.keep.dupe(u8, subscript);
        g.value_ptr.* = kept;
    }

    pub fn push(vm: *Vm, item: Item) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (vm.stack.items.len >= 1 << 20) return vm.fatal("expression stack overflow", .{});
        try vm.stack.append(vm.keep, item);
    }

    pub fn pushVal(vm: *Vm, v: Value) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return vm.push(.{ .val = v });
    }

    pub fn pop(vm: *Vm) Item {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.stack.items.len > 0);
        return vm.stack.pop().?;
    }

    pub fn popVal(vm: *Vm) Error!Value {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return vm.deref(vm.pop());
    }

    pub fn popNum(vm: *Vm) Error!f64 {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return (try vm.popVal()).toNum();
    }

    pub fn deref(vm: *Vm, item: Item) Error!Value {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return switch (item) {
            .val => |v| v,
            .ref => |r| vm.load(r),
            .re => |k| Value.num(@floatFromInt(@intFromBool(try vm.matchRecord(k)))),
        };
    }

    fn matchRecord(vm: *Vm, k: u32) Error!bool {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const re = try vm.staticRegex(k);
        return vm.matches(re, vm.record);
    }

    pub fn matches(vm: *Vm, re: regex.Regex, s: Bytes) Error!bool {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s.len <= max_len);
        defer _ = vm.search.reset(.retain_capacity);
        const r = regex.search(vm.search.allocator(), re, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return vm.fatal("regular expression too complex", .{}),
        };
        return r != null;
    }

    /// Finds a match at or after `from`. Returns its span in `s`.
    pub fn find(vm: *Vm, re: regex.Regex, s: Bytes, from: u32) Error!?regex.Span {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s.len <= max_len);
        defer _ = vm.search.reset(.retain_capacity);
        const r = regex.searchAt(vm.search.allocator(), re, s, from) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return vm.fatal("regular expression too complex", .{}),
        };
        const groups = r orelse return null;
        return groups[0];
    }

    /// Finds a match and its groups. The groups live in the value arena.
    pub fn findGroups(vm: *Vm, re: regex.Regex, s: Bytes, from: u32) Error!?[]const ?regex.Span {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s.len <= max_len);
        const r = regex.searchAt(vm.a, re, s, from) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return vm.fatal("regular expression too complex", .{}),
        };
        return r;
    }

    pub fn staticRegex(vm: *Vm, k: u32) Error!regex.Regex {
        assert(vm.stack.items.len <= 1 << 20);
        assert(k < vm.statics.len);
        if (vm.statics[k]) |re| return re;
        const re = try vm.compileRegex(vm.p.regexes[k]);
        vm.statics[k] = re;
        return re;
    }

    /// Compiles a dynamic regular expression, once per distinct text.
    pub fn dynamicRegex(vm: *Vm, src: Bytes) Error!regex.Regex {
        assert(vm.stack.items.len <= 1 << 20);
        assert(src.len <= max_len);
        if (vm.cache.get(src)) |re| return re;
        const re = try vm.compileRegex(src);
        try vm.cache.put(vm.keep, try vm.keep.dupe(u8, src), re);
        return re;
    }

    fn compileRegex(vm: *Vm, src: Bytes) Error!regex.Regex {
        assert(vm.stack.items.len <= 1 << 20);
        assert(src.len <= max_len);
        const text = try translate(vm.keep, src);
        const fold = (vm.globals[slot.ignorecase] == .val and
            vm.globals[slot.ignorecase].val.truthy());
        return regex.compile(vm.keep, text, fold) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => vm.fatal("invalid regexp: /{s}/", .{src}),
        };
    }

    /// The regular expression an operand names: a literal, or a string's text.
    pub fn regexOf(vm: *Vm, item: Item) Error!regex.Regex {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (item == .re) return vm.staticRegex(item.re);
        return vm.dynamicRegex(try vm.toStr(try vm.deref(item)));
    }

    fn cellAt(vm: *Vm, loc: Loc) *Cell {
        if (loc.local) {
            assert(loc.index < vm.locals.items.len);
            return &vm.locals.items[loc.index];
        }
        assert(loc.index < vm.globals.len);
        return &vm.globals[loc.index];
    }

    /// Follows a parameter alias to the variable it names.
    fn target(vm: *Vm, loc: Loc) *Cell {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        var c = vm.cellAt(loc);
        for (0..max_depth + 1) |_| switch (c.*) {
            .alias => |l| c = vm.cellAt(l),
            else => return c,
        };
        unreachable;
    }

    pub fn load(vm: *Vm, r: Ref) Error!Value {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        switch (r) {
            .none => return .{},
            .field => |i| return vm.getField(i),
            .elem => |e| {
                const g = try e.arr.getOrPut(vm.keep, e.key);
                if (!g.found_existing) {
                    g.key_ptr.* = try vm.keep.dupe(u8, e.key);
                    g.value_ptr.* = .{};
                }
                return g.value_ptr.*;
            },
            .loc => |l| {
                if (!l.local and l.index == slot.nf) {
                    try vm.ensureSplit();
                    return Value.num(@floatFromInt(vm.fields.items.len));
                }
                return switch (vm.target(l).*) {
                    .val => |v| v,
                    .arr => vm.fatal("attempt to use array in a scalar context", .{}),
                    .alias => unreachable,
                };
            },
        }
    }

    /// The value of element `subscript` of `arr`, created empty with a kept copy of the key when
    /// missing. The pointer holds until the next insertion into `arr`.
    fn elemSlot(vm: *Vm, arr: *Array, subscript: Bytes) Error!*Value {
        assert(subscript.len <= max_len);
        assert(arr.count() <= max_len);
        const g = try arr.getOrPut(vm.keep, subscript);
        if (!g.found_existing) {
            g.key_ptr.* = try vm.keep.dupe(u8, subscript);
            g.value_ptr.* = .{};
        }
        return g.value_ptr;
    }

    pub fn store(vm: *Vm, r: Ref, v: Value) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        switch (r) {
            .none => {},
            .field => |i| try vm.setField(i, v),
            .elem => |e| try vm.putElem(e.arr, e.key, v),
            .loc => |l| {
                if (!l.local and l.index == slot.nf) return vm.setNf(v.toNum());
                const c = vm.cellAt(l);
                if (c.* == .alias) {
                    if (vm.target(l).* == .arr)
                        return vm.fatal("attempt to use array in a scalar context", .{});
                    c.* = .{ .val = v };
                    return;
                }
                if (c.* == .arr) return vm.fatal("attempt to use array in a scalar context", .{});
                // A global outlives the record, and a local ends with its call.
                c.* = .{ .val = if (l.local) v else try vm.persist(v) };
            },
        }
    }

    /// The array a reference names. An untyped variable becomes an empty array.
    pub fn arrayOf(vm: *Vm, item: Item) Error!*Array {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (item != .ref or item.ref != .loc)
            return vm.fatal("attempt to use scalar as array", .{});
        const l = item.ref.loc;
        const c = vm.target(l);
        switch (c.*) {
            .arr => |arr| return arr,
            .val => |v| if (v.tag != .uninit)
                return vm.fatal("attempt to use scalar as array", .{}),
            .alias => unreachable,
        }
        const arr = try vm.keep.create(Array);
        arr.* = .empty;
        c.* = .{ .arr = arr };
        const own = vm.cellAt(l);
        if (own.* == .alias) own.* = .{ .arr = arr };
        return arr;
    }

    /// The array a reference names, or null for a scalar or untyped variable.
    pub fn arrayIf(vm: *Vm, item: Item) ?*Array {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (item != .ref or item.ref != .loc) return null;
        return switch (vm.target(item.ref.loc).*) {
            .arr => |arr| arr,
            else => null,
        };
    }

    /// The subscript text of a value: an integral number prints as an integer.
    pub fn key(vm: *Vm, v: Value) Error!Bytes {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return vm.toStr(v);
    }

    pub fn setRecord(vm: *Vm, s: Bytes) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(s.len <= max_len);
        vm.record = s;
        vm.split_done = false;
        vm.record_fs = try vm.special(slot.fs);
        // Setting the length skips the fill of the old fields in safe builds.
        vm.fields.items.len = 0;
    }

    pub fn ensureSplit(vm: *Vm) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        if (vm.split_done) return;
        vm.split_done = true;
        vm.fields.items.len = 0;
        const paragraph = (try vm.special(slot.rs)).len == 0;
        // The lists keep their capacity in `keep`, so a record allocates nothing to split.
        vm.parts.items.len = 0;
        try io.split(vm, &vm.parts, vm.record, .{
            .fs = vm.record_fs,
            .paragraph = paragraph,
            .list = vm.keep,
        });
        try vm.fields.ensureTotalCapacity(vm.keep, vm.parts.items.len);
        for (vm.parts.items) |s| vm.fields.appendAssumeCapacity(Value.input(s));
        assert(vm.fields.items.len == vm.parts.items.len);
    }

    pub fn getField(vm: *Vm, i: u32) Error!Value {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (i == 0) return Value.input(vm.record);
        try vm.ensureSplit();
        if (i > vm.fields.items.len) return .{};
        return vm.fields.items[i - 1];
    }

    pub fn setField(vm: *Vm, i: u32, v: Value) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (i == 0) return vm.setRecord(try vm.toStr(v));
        try vm.ensureSplit();
        while (vm.fields.items.len < i) try vm.fields.append(vm.keep, .{});
        vm.fields.items[i - 1] = v;
        try vm.rebuild();
    }

    fn setNf(vm: *Vm, n: f64) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        try vm.ensureSplit();
        if (!(n >= 0) or n > 1 << 20) return vm.fatal("NF set to negative value", .{});
        const count: u32 = @intFromFloat(n);
        while (vm.fields.items.len < count) try vm.fields.append(vm.keep, .{});
        vm.fields.shrinkRetainingCapacity(count);
        try vm.rebuild();
    }

    /// Joins the fields with OFS into a new record.
    fn rebuild(vm: *Vm) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        const ofs = try vm.special(slot.ofs);
        var out: std.ArrayList(u8) = .empty;
        for (vm.fields.items, 0..) |f, k| {
            if (k > 0) try out.appendSlice(vm.a, ofs);
            try out.appendSlice(vm.a, try vm.toStr(f));
        }
        vm.record = out.items;
        assert(vm.split_done);
    }

    fn fieldIndex(vm: *Vm, v: Value) Error!u32 {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const n = v.toNum();
        if (!(n >= 0)) {
            // A NaN and a number below the C int's range name its lowest value.
            const shown: i64 = if (n > std.math.minInt(i32)) @intFromFloat(n) else std.math.minInt(i32);
            return vm.fatal("attempt to access field {d}", .{shown});
        }
        if (n > 1 << 20) return vm.fatal("field index too large", .{});
        return @intFromFloat(n);
    }

    /// Runs code from `entry` until it ends, a rule asks for the next record, or `exit`.
    /// A pattern's code leaves its value on the stack.
    pub fn run(vm: *Vm, entry: u32) Error!Outcome {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        vm.pc = entry;
        const base = vm.frames.items.len;
        for (0..std.math.maxInt(u32)) |_| {
            if (vm.sh.fuel.* == 0) return error.Limit;
            assert(vm.sh.fuel.* != 0);
            vm.sh.fuel.* -= 1;
            const inst = vm.p.code[vm.pc];
            vm.pc += 1;
            if (inst.op == .done) return .done;
            if (try vm.step(inst)) |out| {
                vm.unwindTo(@intCast(base));
                vm.stack.clearRetainingCapacity();
                return out;
            }
        }
        unreachable;
    }

    /// Runs a pattern's code. Returns whether it matched, or null when it left the rule.
    pub fn matched(vm: *Vm, entry: u32) Error!union(enum) { yes: bool, out: Outcome } {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const out = try vm.run(entry);
        if (out != .done) return .{ .out = out };
        const v = try vm.popVal();
        vm.stack.clearRetainingCapacity();
        return .{ .yes = v.truthy() };
    }

    fn unwindTo(vm: *Vm, base: u32) void {
        assert(vm.stack.items.len <= 1 << 20);
        if (vm.frames.items.len <= base) return;
        const f = vm.frames.items[base];
        vm.locals.shrinkRetainingCapacity(f.base);
        vm.iters.shrinkRetainingCapacity(f.iters);
        vm.frames.shrinkRetainingCapacity(base);
        assert(vm.frames.items.len == base);
    }

    fn step(vm: *Vm, inst: code.Inst) Error!?Outcome {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const k = @backingInt(inst.op);
        if (k <= @backingInt(Op.post_decr)) {
            try vm.stepData(inst);
            return null;
        }
        if (k <= @backingInt(Op.in_array)) {
            try vm.stepArith(inst);
            return null;
        }
        return vm.stepFlow(inst);
    }

    fn stepData(vm: *Vm, inst: code.Inst) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        switch (inst.op) {
            .push_num => try vm.pushVal(Value.num(vm.p.nums[inst.a])),
            .push_str => try vm.pushVal(Value.str(vm.p.strs[inst.a])),
            .push_re => try vm.push(.{ .re = inst.a }),
            .push_null => try vm.push(.{ .ref = .none }),
            .ref_global => {
                const loc: Loc = .{ .local = false, .index = inst.a };
                try vm.push(.{ .ref = .{ .loc = loc } });
            },
            .ref_local => try vm.push(.{ .ref = .{ .loc = vm.localLoc(inst.a) } }),
            .elem_global, .elem_local => try vm.element(inst),
            .ref_field => {
                const i = try vm.fieldIndex(try vm.popVal());
                try vm.push(.{ .ref = .{ .field = i } });
            },
            .field_num => try vm.push(.{ .ref = .{ .field = inst.a } }),
            .join => try vm.pushVal(Value.str(try vm.joinSubs(inst.b))),
            // A statement that only names an array element creates it.
            .pop => _ = try vm.deref(vm.pop()),
            .assign => {
                const v = try vm.popVal();
                const r = vm.pop();
                if (r != .ref) return vm.fatal("assignment to a non-variable", .{});
                try vm.store(r.ref, v);
                try vm.pushVal(v);
            },
            .assign_op => {
                const v = try vm.popNum();
                const r = vm.pop();
                if (r != .ref) return vm.fatal("assignment to a non-variable", .{});
                const op: Op = @fromBackingInt(@intCast(inst.a));
                // An element updates in place with one lookup. A number needs no copy.
                if (r.ref == .elem) {
                    const place = try vm.elemSlot(r.ref.elem.arr, r.ref.elem.key);
                    const res = Value.num(try vm.arith(op, place.toNum(), v));
                    place.* = res;
                    return vm.pushVal(res);
                }
                const cur = (try vm.load(r.ref)).toNum();
                const res = Value.num(try vm.arith(op, cur, v));
                try vm.store(r.ref, res);
                try vm.pushVal(res);
            },
            .pre_incr, .pre_decr, .post_incr, .post_decr => try vm.incr(inst.op),
            else => unreachable,
        }
    }

    fn localLoc(vm: *Vm, k: u32) Loc {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len > 0);
        const f = vm.frames.items[vm.frames.items.len - 1];
        return .{ .local = true, .index = f.base + k };
    }

    fn joinSubs(vm: *Vm, n: u32) Error!Bytes {
        assert(n > 0);
        assert(vm.stack.items.len >= n);
        const items = vm.stack.items[vm.stack.items.len - n ..];
        // One subscript is its own key. Records and fields are slices of input that no
        // later record overwrites, so the key outlives the statement without a copy.
        if (n == 1) {
            const only = try vm.key(try vm.deref(items[0]));
            vm.stack.shrinkRetainingCapacity(vm.stack.items.len - 1);
            return only;
        }
        const sep = try vm.special(slot.subsep);
        var out: std.ArrayList(u8) = .empty;
        for (items, 0..) |item, k| {
            if (k > 0) try out.appendSlice(vm.a, sep);
            try out.appendSlice(vm.a, try vm.key(try vm.deref(item)));
        }
        vm.stack.shrinkRetainingCapacity(vm.stack.items.len - n);
        return out.items;
    }

    fn element(vm: *Vm, inst: code.Inst) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const k = try vm.joinSubs(inst.b);
        const loc: Loc = if (inst.op == .elem_local)
            vm.localLoc(inst.a)
        else
            .{ .local = false, .index = inst.a };
        const arr = try vm.arrayOf(.{ .ref = .{ .loc = loc } });
        try vm.push(.{ .ref = .{ .elem = .{ .arr = arr, .key = k } } });
    }

    fn incr(vm: *Vm, op: Op) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const r = vm.pop();
        if (r != .ref) return vm.fatal("increment of a non-variable", .{});
        const d: f64 = if (op == .pre_incr or op == .post_incr) 1 else -1;
        const post = op == .post_incr or op == .post_decr;
        if (r.ref == .elem) {
            const place = try vm.elemSlot(r.ref.elem.arr, r.ref.elem.key);
            const old = place.toNum();
            place.* = Value.num(old + d);
            return vm.pushVal(Value.num(if (post) old else old + d));
        }
        const cur = (try vm.load(r.ref)).toNum();
        try vm.store(r.ref, Value.num(cur + d));
        try vm.pushVal(Value.num(if (post) cur else cur + d));
    }

    pub fn arith(vm: *Vm, op: Op, x: f64, y: f64) Error!f64 {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        return switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            .div => if (y == 0) vm.fatal("division by zero attempted", .{}) else x / y,
            .mod => if (y == 0) vm.fatal("division by zero attempted in `%'", .{}) else @rem(x, y),
            .pow => power(x, y),
            else => unreachable,
        };
    }

    fn stepArith(vm: *Vm, inst: code.Inst) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        switch (inst.op) {
            .add, .sub, .mul, .div, .mod, .pow => {
                const y = try vm.popNum();
                const x = try vm.popNum();
                try vm.pushVal(Value.num(try vm.arith(inst.op, x, y)));
            },
            .neg => try vm.pushVal(Value.num(-(try vm.popNum()))),
            .plus => try vm.pushVal(Value.num(try vm.popNum())),
            .not => try vm.pushVal(boolean(!(try vm.popVal()).truthy())),
            .concat => {
                const y = try vm.toStr(try vm.popVal());
                const x = try vm.toStr(try vm.popVal());
                try vm.pushVal(Value.str(try std.mem.concat(vm.a, u8, &.{ x, y })));
            },
            .lt, .le, .gt, .ge, .eq, .ne => {
                const y = try vm.popVal();
                const x = try vm.popVal();
                const c = try value.compare(vm.a, x, y, try vm.special(slot.convfmt));
                try vm.pushVal(boolean(switch (inst.op) {
                    .lt => c == -1,
                    .le => c == -1 or c == 0,
                    .gt => c == 1,
                    .ge => c == 1 or c == 0,
                    .eq => c == 0,
                    else => c != 0,
                }));
            },
            .match, .nomatch => {
                const re = try vm.regexOf(vm.pop());
                const s = try vm.toStr(try vm.popVal());
                const m = try vm.matches(re, s);
                try vm.pushVal(boolean(m == (inst.op == .match)));
            },
            .in_array => {
                const arr = vm.arrayIf(vm.pop());
                const k = try vm.key(try vm.popVal());
                try vm.pushVal(boolean(if (arr) |x| x.contains(k) else false));
            },
            else => unreachable,
        }
    }

    fn stepFlow(vm: *Vm, inst: code.Inst) Error!?Outcome {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        switch (inst.op) {
            .and_jump, .or_jump => {
                const v = (try vm.popVal()).truthy();
                if (v == (inst.op == .or_jump)) {
                    try vm.pushVal(boolean(v));
                    vm.pc = inst.a;
                }
            },
            .to_bool => try vm.pushVal(boolean((try vm.popVal()).truthy())),
            .jump => vm.pc = inst.a,
            .jump_false => if (!(try vm.popVal()).truthy()) {
                vm.pc = inst.a;
            },
            .jump_true => if ((try vm.popVal()).truthy()) {
                vm.pc = inst.a;
            },
            .call => try vm.call(inst.a, inst.b),
            .ret, .ret_none => try vm.ret(inst.op == .ret),
            .builtin => try funcs.builtin(vm, inst.a, inst.b),
            .print, .printf => try io.print(vm, inst),
            .getline_main, .getline_file, .getline_cmd => try io.getline(vm, inst.op),
            .next => return .next,
            .nextfile => return .nextfile,
            .exit => {
                vm.status = @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(
                    std.math.clamp(@trunc(try vm.popNum()), -1e18, 1e18),
                )))));
                return .exit;
            },
            .exit_none => return .exit,
            .delete_elem, .delete_all => try vm.delete(inst.op),
            .forin_start, .forin_next, .forin_end => try vm.forIn(inst),
            else => unreachable,
        }
        return null;
    }

    fn delete(vm: *Vm, op: Op) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const item = vm.pop();
        if (op == .delete_all) {
            const arr = try vm.arrayOf(item);
            arr.clearRetainingCapacity();
            return;
        }
        if (item != .ref or item.ref != .elem) return vm.fatal("delete of a non-element", .{});
        _ = item.ref.elem.arr.orderedRemove(item.ref.elem.key);
    }

    fn forIn(vm: *Vm, inst: code.Inst) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        switch (inst.op) {
            .forin_start => {
                const arr = try vm.arrayOf(vm.pop());
                const keys = try vm.a.dupe(Bytes, arr.keys());
                try vm.iters.append(vm.keep, .{ .keys = keys, .pos = 0 });
                assert(vm.iters.items.len > 0);
            },
            .forin_next => {
                const r = vm.pop();
                const it = &vm.iters.items[vm.iters.items.len - 1];
                if (it.pos >= it.keys.len) {
                    vm.pc = inst.a;
                    return;
                }
                const k = it.keys[it.pos];
                it.pos += 1;
                if (r != .ref) return vm.fatal("for-in over a non-variable", .{});
                try vm.store(r.ref, Value.input(k));
            },
            .forin_end => _ = vm.iters.pop(),
            else => unreachable,
        }
        assert(vm.pc <= vm.p.code.len);
    }

    fn call(vm: *Vm, index: u32, n: u32) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const f = vm.p.funcs[index];
        if (n > f.params) return vm.fatal(
            "function `{s}' called with more arguments than declared",
            .{f.name},
        );
        if (vm.frames.items.len >= max_depth)
            return vm.fatal("function call nesting too deep", .{});
        const args = try vm.a.dupe(Item, vm.stack.items[vm.stack.items.len - n ..]);
        vm.stack.shrinkRetainingCapacity(vm.stack.items.len - n);
        const base: u32 = @intCast(vm.locals.items.len);
        for (0..f.params) |k| {
            const cell: Cell = if (k < n) try vm.argCell(args[k]) else .{ .val = .{} };
            try vm.locals.append(vm.keep, cell);
            assert(vm.locals.items.len > 0);
        }
        try vm.frames.append(vm.keep, .{
            .ret = vm.pc,
            .base = base,
            .stack = @intCast(vm.stack.items.len),
            .iters = @intCast(vm.iters.items.len),
        });
        vm.pc = f.entry;
    }

    /// The parameter cell for an argument: an array by reference, an untyped variable by
    /// alias, anything else by value.
    fn argCell(vm: *Vm, item: Item) Error!Cell {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        if (item == .ref and item.ref == .loc) {
            const l = item.ref.loc;
            if (!l.local and l.index == slot.nf) return .{ .val = try vm.load(item.ref) };
            const c = vm.target(l);
            return switch (c.*) {
                .arr => |arr| .{ .arr = arr },
                .val => |v| if (v.tag == .uninit) .{ .alias = vm.locOf(l) } else .{ .val = v },
                .alias => unreachable,
            };
        }
        return .{ .val = try vm.deref(item) };
    }

    /// The final location an alias chain names.
    fn locOf(vm: *Vm, loc: Loc) Loc {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        var l = loc;
        for (0..max_depth + 1) |_| switch (vm.cellAt(l).*) {
            .alias => |next| l = next,
            else => return l,
        };
        unreachable;
    }

    fn ret(vm: *Vm, has_value: bool) Error!void {
        assert(vm.stack.items.len <= 1 << 20);
        assert(vm.frames.items.len <= max_depth);
        const v: Value = if (has_value) try vm.popVal() else .{};
        const f = vm.frames.pop().?;
        vm.locals.shrinkRetainingCapacity(f.base);
        vm.stack.shrinkRetainingCapacity(f.stack);
        vm.iters.shrinkRetainingCapacity(f.iters);
        vm.pc = f.ret;
        try vm.pushVal(v);
    }
};

pub fn boolean(b: bool) Value {
    return Value.num(if (b) 1 else 0);
}

/// Raises to a power, as gawk does: an integral exponent multiplies exactly.
fn power(x: f64, y: f64) f64 {
    if (y == @trunc(y) and @abs(y) < 1024) {
        var r: f64 = 1;
        var k: u32 = @intFromFloat(@abs(y));
        var b = x;
        while (k > 0) : (k >>= 1) {
            if (k & 1 == 1) r *= b;
            b *= b;
        }
        return if (y < 0) 1 / r else r;
    }
    return std.math.pow(f64, x, y);
}

/// Rewrites awk's regex escapes into the dialect of `regex.zig`: `\n` and the other
/// character escapes become the character, `\y` a word boundary, and `\/` and `\"` the
/// plain character.
pub fn translate(a: Allocator, src: Bytes) Allocator.Error!Bytes {
    assert(src.len <= max_len);
    if (std.mem.findScalar(u8, src, '\\') == null) return src;
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c != '\\' or i + 1 >= src.len) {
            try out.append(a, c);
            assert(out.items.len > 0);
            continue;
        }
        i += 1;
        const d = src[i];
        const plain: ?u8 = switch (d) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            'v' => 0x0b,
            'a' => 0x07,
            '/' => '/',
            '"' => '"',
            else => null,
        };
        if (plain) |p| {
            if (std.mem.findScalar(u8, "\\^$.[]|()*+?{}", p) != null) try out.append(a, '\\');
            try out.append(a, p);
        } else if (d == 'y') {
            try out.appendSlice(a, "\\b");
        } else if (d == 'b') {
            try out.append(a, 0x08);
        } else {
            try out.appendSlice(a, &.{ '\\', d });
        }
    }
    assert(out.items.len <= src.len * 2);
    return out.items;
}
