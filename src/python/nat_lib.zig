//! Natives behind the library modules: the `math` functions on floats, the bit patterns of
//! floats that `struct`, `array` and `math.frexp` read and write, and the host's files that
//! `open` and `os` reach. The math natives take floats the module's Python code converted and
//! raise as CPython's `math` does. A file native takes an absolute path and returns an errno
//! as a small int on failure, which the prelude raises as the matching OSError.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const coll = @import("coll.zig");
const object = @import("object.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("math1", math1),
    native("math2", math2),
    native("math_fma", mathFma),
    native("math_norm", mathNorm),
    native("fsum_fast", fsumFast),
    native("float_bits", floatBits),
    native("bits_float", bitsFloat),
    native("gc_collect", gcCollect),
    native("file_read", fileRead),
    native("file_write", fileWrite),
    native("file_stat", fileStat),
    native("file_list", fileList),
    native("file_remove", fileRemove),
    native("file_mkdir", fileMkdir),
    native("file_rename", fileRename),
    native("file_utime", fileUtime),
    native("file_lstat", fileLstat),
    native("file_chmod", fileChmod),
    native("file_chown", fileChown),
    native("file_symlink", fileSymlink),
    native("file_readlink", fileReadlink),
    native("file_link", fileLink),
    native("file_write_at", fileWriteAt),
    native("getcwd", getcwd),
    native("weak_new", weakNew),
    native("gc_finalizable", gcFinalizable),
    native("gc_finalize_done", gcFinalizeDone),
    native("agen_hooked", agenHooked),
    native("weak_get", weakGet),
    native("range_raw", rangeRaw),
    native("clock_ns", clockNs),
    native("urandom", urandom),
};

/// `clock_ns(clock)`: nanoseconds on a `vm.Clock` by its number. Without a host the wall
/// clock reads 0 and the others advance 1 µs per read.
fn clockNs(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    const which = num.toI64(vm, a.at(0)) orelse return vm.typeError("clock must be int", .{});
    if (which < 0 or which > @backingInt(vm_mod.Clock.thread)) return vm.raiseMsg(.ValueError, "unknown clock");
    const clock: vm_mod.Clock = @fromBackingInt(@as(u8, @intCast(which)));
    if (vm.host) |h| return num.fromI64(vm, h.clock(h.context, clock));
    if (clock == .realtime) return Value.small(0).?;
    vm.ticks += 1000;
    assert(vm.ticks > 0);
    return num.fromI64(vm, vm.ticks);
}

/// `urandom(n)`: `n` bytes of the host's entropy, or None when it has none.
fn urandom(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    const n = num.toI64(vm, a.at(0)) orelse return vm.typeError("an integer is required", .{});
    if (n < 0) return vm.raiseMsg(.ValueError, "negative argument not allowed");
    const h = vm.host orelse return .none;
    const out = try seq.newBytesLen(vm, @intCast(n));
    if (!h.entropy(h.context, seq.bytesOf(vm, out))) return .none;
    assert(seq.bytesOf(vm, out).len == n);
    return out;
}

/// The number of steps from `start` to before `stop`, for ints of any size.
fn rangeLength(vm: *Vm, start: Value, stop: Value, step: Value) Err!Value {
    const zero = Value.small(0).?;
    const one = Value.small(1).?;
    const down = num.isNegative(vm, step);
    const low = if (down) stop else start;
    const high = if (down) start else stop;
    if (try ops.nativeCompare(vm, .lt, low, high) != .true) return zero;
    const span = (try ops.nativeBinary(vm, .sub, high, low)).?;
    const last = (try ops.nativeBinary(vm, .sub, span, one)).?;
    const stride = if (down) (try ops.nativeBinary(vm, .sub, zero, step)).? else step;
    assert(!num.isNegative(vm, stride));
    const n = (try ops.nativeBinary(vm, .floordiv, last, stride)).?;
    return (try ops.nativeBinary(vm, .add, n, one)).?;
}

/// `range_raw(start, stop, step, length)`: a range of integers of any size, which the
/// prelude computes for bounds outside 64 bits.
fn rangeRaw(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 4);
    for (a.pos) |v| if (v.isRef() and vm.heap.kind(v.asRef()) != .bigint) {
        return vm.typeError("range_raw() needs exact ints", .{});
    };
    if (a.at(2) == Value.small(0).?) {
        return vm.raiseMsg(.ValueError, "range() arg 3 must not be zero");
    }
    const n = try rangeLength(vm, a.at(0), a.at(1), a.at(2));
    if (try ops.nativeCompare(vm, .eq, n, a.at(3)) != .true) {
        return vm.raiseMsg(.ValueError, "range_raw() length does not fit its bounds");
    }
    const r = try vm.heap.allocValues(.range, vm.class(.range), 4, .none);
    @memcpy(vm.heap.values(r), a.pos[0..4]);
    assert(vm.heap.kind(r) == .range);
    return .ref(r);
}

/// `weak_new(obj)`: a weak cell referring to `obj`. Values with no heap cell never die, so
/// the cell holds them as they are.
fn weakNew(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 1);
    // A guest can hold the cell, so it has a class to show.
    const cell = try vm.heap.allocValues(.weakcell, vm.class(.object), 1, .none);
    vm.heap.field(cell, 0).* = a.at(0);
    assert(vm.heap.kind(cell) == .weakcell);
    return .ref(cell);
}

/// `weak_get(cell)`: the referent, or None once the collector found it unreachable.
fn weakGet(vm: *Vm, a: Args) Err!Value {
    const cell = a.at(0);
    if (!cell.isRef() or vm.heap.kind(cell.asRef()) != .weakcell) return vm.typeError("expected a weak cell", .{});
    return vm.heap.field(cell.asRef(), 0).*;
}

/// The errno CPython reports for each failure of the host's files.
fn errno(err: vm_mod.FileError) Value {
    const code: i64 = switch (err) {
        error.NotFound => 2,
        error.Denied => 13,
        error.Exists => 17,
        error.NotDirectory => 20,
        error.IsDirectory => 21,
        error.Invalid => 22,
        error.NoSpace => 28,
        error.NotEmpty => 39,
        error.OutOfMemory => 12,
        error.NotPermitted => 1,
        error.Loop => 40,
        error.CrossDevice => 18,
        error.NameTooLong => 36,
    };
    return Value.small(code).?;
}

/// A machine without files denies every path, as a runtime without `fs` does.
fn filesOf(vm: *Vm) ?vm_mod.Files {
    return vm.files;
}

fn pathArg(vm: *Vm, v: Value) Err![]const u8 {
    if (!text.isStr(vm, v)) return vm.typeError("path must be str", .{});
    const p = text.slice(vm, v);
    if (p.len > 0 and p[0] != '/') return vm.raiseMsg(.ValueError, "path must be absolute");
    return p;
}

/// `file_read(path, start=0, n=-1)`: at most `n` bytes of the file from byte `start`, all of
/// them for a negative `n`, or an errno. A descriptor reads its range without the rest.
fn fileRead(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_read", 1, 3);
    const path = try pathArg(vm, a.at(0));
    const start = if (a.count() > 1) num.toI64(vm, a.at(1)) orelse -1 else 0;
    const n = if (a.count() > 2) num.toI64(vm, a.at(2)) orelse -1 else -1;
    if (start < 0) return vm.raiseMsg(.ValueError, "a read starts at a non-negative offset");
    const files = filesOf(vm) orelse return Value.small(13).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    const from: u64 = @intCast(start);
    if (n >= 0 and files.read_range != null) {
        files.read_range.?(files.context, path, from, @intCast(n), &out, vm.gpa) catch |err|
            return errno(err);
        return seq.newBytes(vm, out.items);
    }
    files.read(files.context, path, &out, vm.gpa) catch |err| return errno(err);
    const begin: usize = @intCast(@min(from, out.items.len));
    const end: usize = if (n < 0) out.items.len else @intCast(@min(out.items.len, from +| @as(u64, @intCast(n))));
    assert(begin <= out.items.len);
    return seq.newBytes(vm, out.items[begin..@max(begin, end)]);
}

/// `file_write(path, data, append)`: None, or an errno.
fn fileWrite(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_write", 3, 3);
    const path = try pathArg(vm, a.at(0));
    const data = seq.bytesOf(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.write(files.context, path, data, a.at(2) == .true) catch |err| return errno(err);
    return .none;
}

/// `file_stat(path)`: `(is_dir, size, mtime_ns, mode, is_link, atime_ns, ctime_ns, nlink,
/// uid, gid, ino)`, or an errno. A time the host cannot report is the modification time.
fn fileStat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_stat", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const st = files.stat(files.context, path) catch |err| return errno(err);
    return statTuple(vm, st);
}

/// `file_lstat(path)`: as `file_stat`, but a final symbolic link describes itself. A host
/// without links answers as `stat` does.
fn fileLstat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_lstat", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const describe = files.lstat orelse files.stat;
    const st = describe(files.context, path) catch |err| return errno(err);
    return statTuple(vm, st);
}

fn statTuple(vm: *Vm, st: vm_mod.Stat) Err!Value {
    assert(!(st.link and st.directory));
    const fields = [_]i64{
        @intCast(@min(st.size, std.math.maxInt(i64))),
        st.mtime_ns,
        st.mode,
        st.atime_ns orelse st.mtime_ns,
        st.ctime_ns orelse st.mtime_ns,
        st.nlink,
        st.uid,
        st.gid,
        @intCast(@min(st.ino, std.math.maxInt(i64))),
    };
    var out: [11]Value = undefined;
    out[0] = .boolean(st.directory);
    out[4] = .boolean(st.link);
    var slot: usize = 1;
    for (fields) |f| {
        if (slot == 4) slot += 1;
        out[slot] = try num.fromI64(vm, f);
        slot += 1;
    }
    assert(slot == out.len);
    return object.newTuple(vm, &out);
}

/// `file_chmod(path, mode)`: None, or an errno. A host without modes refuses with EPERM.
fn fileChmod(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_chmod", 2, 2);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const mode = num.toI64(vm, a.at(1)) orelse return vm.typeError("an integer is required", .{});
    const set = files.chmod orelse return Value.small(1).?;
    set(files.context, path, @intCast(mode & 0o7777)) catch |err| return errno(err);
    return .none;
}

/// `file_chown(path, uid, gid)`: None, or an errno. A host without owners refuses with EPERM.
fn fileChown(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_chown", 3, 3);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const uid = num.toI64(vm, a.at(1)) orelse return vm.typeError("an integer is required", .{});
    const gid = num.toI64(vm, a.at(2)) orelse return vm.typeError("an integer is required", .{});
    if (uid < 0 or gid < 0 or uid > std.math.maxInt(u32) or gid > std.math.maxInt(u32))
        return Value.small(22).?;
    const set = files.chown orelse return Value.small(1).?;
    set(files.context, path, @intCast(uid), @intCast(gid)) catch |err| return errno(err);
    return .none;
}

/// `file_symlink(target, path)`: None, or an errno. A host without links refuses with EPERM.
fn fileSymlink(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_symlink", 2, 2);
    if (!text.isStr(vm, a.at(0))) return vm.typeError("target must be str", .{});
    const target = text.slice(vm, a.at(0));
    const path = try pathArg(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const make = files.symlink orelse return Value.small(1).?;
    make(files.context, target, path) catch |err| return errno(err);
    return .none;
}

/// `file_readlink(path)`: a symbolic link's target as str, or an errno. A host without links
/// has none, so every path answers EINVAL once it exists.
fn fileReadlink(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_readlink", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const read = files.readlink orelse {
        _ = files.stat(files.context, path) catch |err| return errno(err);
        return Value.small(22).?;
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    read(files.context, path, &out, vm.gpa) catch |err| return errno(err);
    return text.newStr(vm, out.items);
}

/// `file_link(from, to)`: None, or an errno. A host without hard links refuses with EPERM.
fn fileLink(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_link", 2, 2);
    const from = try pathArg(vm, a.at(0));
    const to = try pathArg(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const make = files.link orelse return Value.small(1).?;
    make(files.context, from, to) catch |err| return errno(err);
    return .none;
}

/// `file_list(path)`: the names in a directory, sorted, or an errno.
fn fileList(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_list", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| vm.gpa.free(n);
        names.deinit(vm.gpa);
    }
    files.list(files.context, path, &names, vm.gpa) catch |err| return errno(err);
    std.mem.sort([]const u8, names.items, {}, lessThan);
    const list = try coll.newList(vm, &.{});
    for (names.items) |n| try coll.listAppend(vm, list.asRef(), try text.newStr(vm, n));
    return list;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// `file_remove(path, directory)`: None, or an errno.
fn fileRemove(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_remove", 2, 2);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.remove(files.context, path, a.at(1) == .true) catch |err| return errno(err);
    return .none;
}

/// `file_mkdir(path)`: None, or an errno.
fn fileMkdir(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_mkdir", 1, 1);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.mkdir(files.context, path) catch |err| return errno(err);
    return .none;
}

/// `file_utime(path, atime_ns, mtime_ns)`: None, or an errno. A host that cannot set times
/// keeps them, as `Files.utime` allows.
fn fileUtime(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_utime", 3, 3);
    const path = try pathArg(vm, a.at(0));
    const files = filesOf(vm) orelse return Value.small(13).?;
    const set = files.utime orelse return .none;
    const atime = num.toI64(vm, a.at(1)) orelse return vm.typeError("an integer is required", .{});
    const mtime = num.toI64(vm, a.at(2)) orelse return vm.typeError("an integer is required", .{});
    set(files.context, path, atime, mtime) catch |err| return errno(err);
    return .none;
}

/// `file_write_at(path, start, data)`: None, an errno, or False when the host writes only
/// whole files, which leaves the caller to rewrite the file.
fn fileWriteAt(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_write_at", 3, 3);
    const path = try pathArg(vm, a.at(0));
    const start = num.toI64(vm, a.at(1)) orelse -1;
    if (start < 0) return vm.raiseMsg(.ValueError, "a write starts at a non-negative offset");
    const files = filesOf(vm) orelse return Value.small(13).?;
    const set = files.write_at orelse return .false;
    set(files.context, path, @intCast(start), seq.bytesOf(vm, a.at(2))) catch |err| return errno(err);
    return .none;
}

/// `file_rename(from, to)`: None, or an errno.
fn fileRename(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "file_rename", 2, 2);
    const from = try pathArg(vm, a.at(0));
    const to = try pathArg(vm, a.at(1));
    const files = filesOf(vm) orelse return Value.small(13).?;
    files.rename(files.context, from, to) catch |err| return errno(err);
    return .none;
}

/// `getcwd()`: the directory the machine started in.
fn getcwd(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "getcwd", 0, 0);
    assert(vm.cwd.len > 0);
    return text.newStr(vm, vm.cwd);
}

/// The fuel of a collection a script asks for. It does not follow the live bytes, since those
/// can differ with where earlier collections fell.
const collect_cost = 1 << 14;

/// `gc_collect()`: the first call asks the run loop for a collection, which reruns the call.
/// The loop runs the queued finalizers before the rerun, so while a collection kept objects
/// that the full queue could not take, and their finalizers can run, another one starts.
fn gcCollect(vm: *Vm, a: Args) Err!Value {
    _ = a;
    if (vm.gc_requested) {
        if (vm.final_deferred and vm.final_len == 0 and !vm.finalizing) return error.NeedGc;
        vm.gc_requested = false;
        try vm.charge(collect_cost);
        return .none;
    }
    vm.gc_requested = true;
    return error.NeedGc;
}

/// The functions of one float, in the order `lib/math.py` numbers them.
const Op1 = enum(u8) {
    sqrt,
    exp,
    log,
    log2,
    log10,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    gamma,
    lgamma,
    expm1,
    log1p,
    cbrt,
    exp2,
    erf,
    erfc,
};

const Op2 = enum(u8) { atan2, pow, fmod, hypot, copysign, remainder, nextafter };

fn floatArg(vm: *Vm, v: Value) Err!f64 {
    if (!num.isFloat(vm, v)) return vm.typeError("must be real number, not {s}", .{"object"});
    return num.floatOf(vm, v);
}

fn opArg(vm: *Vm, v: Value, max: usize) Err!u8 {
    if (!v.isSmall()) return vm.typeError("math operation must be a small integer", .{});
    const i = v.asSmall();
    if (i < 0 or i >= max) return vm.raiseMsg(.ValueError, "unknown math operation");
    return @intCast(i);
}

fn math1(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "math1", 2, 2);
    const op: Op1 = @fromBackingInt(try opArg(vm, a.at(0), std.enums.values(Op1).len));
    const x = try floatArg(vm, a.at(1));
    const r: f64 = switch (op) {
        .sqrt => if (x < 0) return domain(vm) else @sqrt(x),
        .exp => @exp(x),
        .log => if (x <= 0) return domain(vm) else @log(x),
        .log2 => if (x <= 0) return domain(vm) else @log2(x),
        .log10 => if (x <= 0) return domain(vm) else @log10(x),
        .sin => if (std.math.isInf(x)) return domain(vm) else @sin(x),
        .cos => if (std.math.isInf(x)) return domain(vm) else @cos(x),
        .tan => if (std.math.isInf(x)) return domain(vm) else @tan(x),
        .asin => if (@abs(x) > 1) return domain(vm) else std.math.asin(x),
        .acos => if (@abs(x) > 1) return domain(vm) else std.math.acos(x),
        .atan => std.math.atan(x),
        .sinh => std.math.sinh(x),
        .cosh => std.math.cosh(x),
        .tanh => std.math.tanh(x),
        .asinh => std.math.asinh(x),
        .acosh => if (x < 1) return domain(vm) else std.math.acosh(x),
        .atanh => if (@abs(x) >= 1) return domain(vm) else std.math.atanh(x),
        .gamma => blk: {
            if (x == @floor(x) and x <= 0) return domain(vm);
            if (std.math.isInf(x) and x < 0) return domain(vm);
            break :blk std.math.gamma(f64, x);
        },
        .lgamma => blk: {
            // Both infinities have an infinite log gamma, as CPython's `m_lgamma` returns.
            if (std.math.isInf(x)) break :blk std.math.inf(f64);
            if (x == @floor(x) and x <= 0) return domain(vm);
            break :blk std.math.lgamma(f64, x);
        },
        .expm1 => std.math.expm1(x),
        .log1p => if (x <= -1) return domain(vm) else std.math.log1p(x),
        .cbrt => std.math.cbrt(x),
        .exp2 => @exp2(x),
        .erf => erf(x),
        .erfc => erfc(x),
    };
    if (std.math.isNan(r) and !std.math.isNan(x)) return domain(vm);
    if (std.math.isInf(r) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "math range error");
    return .float(r);
}

fn math2(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "math2", 3, 3);
    const op: Op2 = @fromBackingInt(try opArg(vm, a.at(0), std.enums.values(Op2).len));
    const x = try floatArg(vm, a.at(1));
    const y = try floatArg(vm, a.at(2));
    const r: f64 = switch (op) {
        .atan2 => std.math.atan2(x, y),
        .pow => blk: {
            // `0.0 ** -inf` is inf, as Python 3.11's `math.pow` returns.
            if (x == 0 and y < 0 and std.math.isFinite(y)) return domain(vm);
            if (x < 0 and y != @floor(y) and std.math.isFinite(y)) return domain(vm);
            break :blk std.math.pow(f64, x, y);
        },
        .fmod => blk: {
            // A NaN operand gives NaN without an error, as CPython's `m_fmod` rules.
            const nan_in = std.math.isNan(x) or std.math.isNan(y);
            if ((std.math.isInf(x) or y == 0) and !nan_in) return domain(vm);
            if (std.math.isInf(y) and std.math.isFinite(x)) break :blk x;
            break :blk @rem(x, y);
        },
        .hypot => std.math.hypot(x, y),
        .copysign => std.math.copysign(x, y),
        .remainder => blk: {
            // A NaN operand is the result, as in CPython's `m_remainder`.
            if (std.math.isNan(x)) break :blk x;
            if (std.math.isNan(y)) break :blk y;
            if (std.math.isInf(x) or y == 0) {
                if (!std.math.isNan(x) and !std.math.isNan(y)) return domain(vm);
            }
            if (std.math.isInf(y) and std.math.isFinite(x)) break :blk x;
            break :blk remainder(x, y);
        },
        .nextafter => std.math.nextAfter(f64, x, y),
    };
    const finite_in = std.math.isFinite(x) and std.math.isFinite(y);
    if (std.math.isNan(r) and !std.math.isNan(x) and !std.math.isNan(y)) return domain(vm);
    if (std.math.isInf(r) and finite_in) return vm.raiseMsg(.OverflowError, "math range error");
    return .float(r);
}

fn domain(vm: *Vm) Err {
    return vm.raiseMsg(.ValueError, "math domain error");
}

/// The error function: the series below 1.5 and the continued fraction for erfc above,
/// as CPython computed it before it called the platform's `erf`.
/// `math.fma(x, y, z)`: `x * y + z` with one rounding.
fn mathFma(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "fma", 3, 3);
    const x = try floatArg(vm, a.at(0));
    const y = try floatArg(vm, a.at(1));
    const z = try floatArg(vm, a.at(2));
    const r = @mulAdd(f64, x, y, z);
    const finite_in = std.math.isFinite(x) and std.math.isFinite(y) and std.math.isFinite(z);
    if (std.math.isNan(r) and !std.math.isNan(x) and !std.math.isNan(y) and !std.math.isNan(z)) {
        return vm.raiseMsg(.ValueError, "invalid operation in fma");
    }
    if (std.math.isInf(r) and finite_in) return vm.raiseMsg(.OverflowError, "overflow in fma");
    return .float(r);
}

/// `math_norm(floats)`: the Euclidean norm of a list or tuple of floats, for `hypot` and
/// `dist`. An infinity wins over a NaN, as CPython's `vector_norm` rules.
fn mathNorm(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "math_norm", 1, 1);
    const items = (try coll.fastItems(vm, a.at(0))) orelse return vm.typeError("math_norm needs a list", .{});
    var max: f64 = 0;
    var nan = false;
    for (items) |v| {
        if (!v.isFloat()) return vm.typeError("math_norm needs floats", .{});
        const x = @abs(v.asFloat());
        if (std.math.isInf(x)) return .float(std.math.inf(f64));
        if (std.math.isNan(x)) nan = true else max = @max(max, x);
    }
    if (nan) return .float(std.math.nan(f64));
    if (max == 0 or items.len == 1) return .float(max);
    return .float(norm(items, max));
}

/// `fsum_fast(items)`: `math.fsum` of an exact list or tuple of floats and small ints, by
/// CPython's `msum` with exact partials. Returns NotImplemented for another argument or an
/// item of another type, and when the partials outgrow `fsum_partials`. It charges
/// `n / 16 + 1` units of fuel for `n` items, as `sum_items` does.
fn fsumFast(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "fsum_fast", 1, 1);
    const arg = a.at(0);
    const items = (try coll.fastItems(vm, arg)) orelse return .not_implemented;
    const cls = object.classOf(vm, arg);
    if (cls != vm.class(.list) and cls != vm.class(.tuple)) return .not_implemented;
    try vm.charge(items.len / 16 + 1);
    var p: [fsum_partials]f64 = undefined;
    var n: usize = 0;
    var special: f64 = 0;
    var inf_sum: f64 = 0;
    for (items) |v| {
        const xsave: f64 = if (v.isFloat()) v.asFloat() else if (v.isSmall())
            @floatFromInt(v.asSmall())
        else
            return .not_implemented;
        var x = xsave;
        var i: usize = 0;
        for (p[0..n]) |y0| {
            var y = y0;
            if (@abs(x) < @abs(y)) std.mem.swap(f64, &x, &y);
            const hi = x + y;
            const lo = y - (hi - x);
            if (lo != 0) {
                p[i] = lo;
                i += 1;
            }
            x = hi;
        }
        n = i;
        if (x == 0) continue;
        if (!std.math.isFinite(x)) {
            // A finite item that leaves a non-finite total overflowed on the way.
            if (std.math.isFinite(xsave)) {
                return vm.raiseMsg(.OverflowError, "intermediate overflow in fsum");
            }
            if (std.math.isInf(xsave)) inf_sum += xsave;
            special += xsave;
            n = 0;
            continue;
        }
        if (n == fsum_partials) return .not_implemented;
        p[n] = x;
        n += 1;
    }
    assert(n <= fsum_partials);
    if (special != 0) {
        if (std.math.isNan(inf_sum)) return vm.raiseMsg(.ValueError, "-inf + inf in fsum");
        return .float(special);
    }
    return .float(fsumRound(p[0..n]));
}

/// The partials `fsum_fast` holds on its stack. Doubles allow more, which no realistic sum
/// reaches, and a sum that does falls back to `math.fsum`'s loop in Python.
const fsum_partials = 64;

/// The correctly rounded sum of nonoverlapping `p` in increasing magnitude, as `msum` ends.
fn fsumRound(p: []const f64) f64 {
    var n = p.len;
    if (n == 0) return 0;
    n -= 1;
    var hi = p[n];
    var lo: f64 = 0;
    while (n > 0) {
        const x = hi;
        n -= 1;
        const y = p[n];
        assert(@abs(y) < @abs(x));
        hi = x + y;
        lo = y - (hi - x);
        if (lo != 0) break;
    }
    // Half-even rounding across partials: the next partial breaks a tie in `lo`.
    if (n > 0 and ((lo < 0 and p[n - 1] < 0) or (lo > 0 and p[n - 1] > 0))) {
        const y = lo * 2;
        const x = hi + y;
        if (y == x - hi) hi = x;
    }
    return hi;
}

/// The norm of finite `items` whose largest magnitude is `max > 0`. Scaling by a power of two
/// is exact, the squares sum in double-double, and one Newton step corrects the root.
fn norm(items: []const Value, max: f64) f64 {
    assert(max > 0);
    assert(std.math.isFinite(max));
    const e = std.math.frexp(max).exponent;
    // For a subnormal `max`, 2**-e overflows, so the scale applies in two exact halves.
    const half: i32 = @divTrunc(-e, 2);
    const scale_a = std.math.ldexp(@as(f64, 1.0), half);
    const scale_b = std.math.ldexp(@as(f64, 1.0), -e - half);
    assert(std.math.isFinite(scale_a));
    assert(std.math.isFinite(scale_b));
    var hi: f64 = 0;
    var lo: f64 = 0;
    for (items) |v| {
        const x = v.asFloat() * scale_a * scale_b;
        const sq = x * x;
        lo += @mulAdd(f64, x, x, -sq);
        const t = hi + sq;
        lo += if (@abs(hi) >= @abs(sq)) (hi - t) + sq else (sq - t) + hi;
        hi = t;
    }
    var h = @sqrt(hi + lo);
    const d = @mulAdd(f64, -h, h, hi) + lo;
    h += d / (2.0 * h);
    return std.math.ldexp(h, e);
}

/// The IEEE 754 remainder of finite `x` and nonzero finite `y`, exact: `fmod` is exact, and
/// so is the final step, which picks the nearer of `m` and `m - |y|` with ties to even.
fn remainder(x: f64, y: f64) f64 {
    assert(y != 0);
    assert(std.math.isFinite(x));
    const ax = @abs(x);
    const ay = @abs(y);
    const m = @rem(ax, ay);
    const c = ay - m;
    const r = if (m < c) m else if (m > c) -c else m - 2.0 * @rem(0.5 * (ax - m), ay);
    return std.math.copysign(@as(f64, 1.0), x) * r;
}

/// `erfc(|x|)` for |x| >= 1.5 from the continued fraction, without the cancellation of
/// `1 - erf(x)`.
fn erfcTail(ax: f64) f64 {
    assert(ax >= 1.5);
    if (ax >= 30) return 0;
    const x2 = ax * ax;
    var acc: f64 = 0;
    var da: f64 = 0.5;
    var p: f64 = 1;
    var p_last: f64 = 0;
    var q: f64 = da + x2;
    var q_last: f64 = 1;
    var i: u32 = 0;
    while (i < 50) : (i += 1) {
        acc += da;
        da += 2.0;
        const b = da + x2;
        const tp = p;
        p = b * p - acc * p_last;
        p_last = tp;
        const tq = q;
        q = b * q - acc * q_last;
        q_last = tq;
    }
    const r = p / q * ax * @exp(-x2) / @sqrt(std.math.pi);
    assert(r >= 0);
    return r;
}

fn erfc(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    const ax = @abs(x);
    if (ax < 1.5) return 1 - erf(x);
    return if (x > 0) erfcTail(ax) else 2 - erfcTail(ax);
}

fn erf(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    const ax = @abs(x);
    if (ax < 1.5) {
        // The Taylor series: 2/sqrt(pi) * sum (-1)^n x^(2n+1) / (n! (2n+1)).
        var acc: f64 = 0;
        var fk: f64 = 25.5;
        var i: u32 = 0;
        const x2 = x * x;
        while (i < 25) : (i += 1) {
            acc = 2.0 + x2 * acc / fk;
            fk -= 1.0;
        }
        return acc * x * @exp(-x2) / @sqrt(std.math.pi);
    }
    const tail = erfcTail(ax);
    return if (x > 0) 1 - tail else tail - 1;
}

/// `float_bits(x, size)`: the IEEE bit pattern of `x` in 2, 4 or 8 bytes, as an int.
fn floatBits(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "float_bits", 2, 2);
    const x = try floatArg(vm, a.at(0));
    const size = a.at(1);
    assert(size.isSmall());
    return switch (size.asSmall()) {
        2 => blk: {
            const h: f16 = @floatCast(x);
            if (std.math.isInf(h) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "float too large to pack with e format");
            break :blk num.fromI64(vm, @as(u16, @bitCast(h)));
        },
        4 => blk: {
            const f: f32 = @floatCast(x);
            if (std.math.isInf(f) and !std.math.isInf(x)) return vm.raiseMsg(.OverflowError, "float too large to pack with f format");
            break :blk num.fromI64(vm, @as(u32, @bitCast(f)));
        },
        8 => num.fromI64(vm, @bitCast(@as(u64, @bitCast(x)))),
        else => vm.raiseMsg(.ValueError, "float size must be 2, 4 or 8"),
    };
}

/// `bits_float(bits, size)`: the float whose IEEE pattern in `size` bytes is `bits`.
fn bitsFloat(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bits_float", 2, 2);
    const size = a.at(1);
    assert(size.isSmall());
    var buf: num.Small = undefined;
    const i = num.view(vm, a.at(0), &buf) orelse return vm.typeError("bits must be an int", .{});
    var u: u64 = 0;
    if (i.mag.len > 0) u = i.mag[0];
    if (i.neg) u = 0 -% u;
    return switch (size.asSmall()) {
        2 => .float(@as(f16, @bitCast(@as(u16, @truncate(u))))),
        4 => .float(@as(f32, @bitCast(@as(u32, @truncate(u))))),
        8 => .float(@as(f64, @bitCast(u))),
        else => vm.raiseMsg(.ValueError, "float size must be 2, 4 or 8"),
    };
}

/// `gc_finalizable()`: the objects the collector queued for finalizing, as a list, which
/// empties the queue.
fn gcFinalizable(vm: *Vm, a: Args) Err!Value {
    _ = a;
    const n = vm.final_len;
    assert(n <= vm.final_queue.len);
    var buf: [vm.final_queue.len]Value = undefined;
    for (vm.final_queue[0..n], 0..) |off, i| buf[i] = .ref(off);
    const list = try coll.newList(vm, buf[0..n]);
    vm.final_len = 0;
    assert(coll.listItems(vm, list.asRef()).len == n);
    return list;
}

/// `gc_finalize_done()`: the prelude's `_finalize` ended, so the next queued finalizer
/// starts another.
fn gcFinalizeDone(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 0);
    vm.finalizing = false;
    return .none;
}

/// `agen_hooked(gen)`: record that an async generator ran its firstiter hook, so an
/// unfinished one passes to the finalizer hook when it becomes unreachable. Returns whether
/// it already had.
fn agenHooked(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1 or !a.at(0).isRef() or vm.heap.kind(a.at(0).asRef()) != .generator) return vm.typeError("agen_hooked() takes a generator", .{});
    const hd = vm.heap.header(a.at(0).asRef());
    const had = hd.flags & heap_mod.hooked != 0;
    hd.flags |= heap_mod.hooked;
    return .boolean(had);
}
