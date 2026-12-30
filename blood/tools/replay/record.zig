//! Stands in for the modules `cell` and `js` of a Zig driver, such as tests/sim/zembed.zig or
//! tests/thaw_fuzz.zig, and writes each operation on a cell with its result to descriptor 3.
//! `conform --replay` runs the same operations on the Blood engine and compares every result, so
//! both engines run the seeds, settings and forged bytes of one unchanged driver.
//!
//! A driver sets fuel, slices, injected failures and roots straight in the VM. The record holds
//! them before each operation, and the fuel, heap top and collections after it. A snapshot's
//! record is its hash, and a thaw's record holds the bytes too, unless a snapshot wrote them.
const std = @import("std");
const assert = std.debug.assert;
const real = @import("real_cell");
const real_js = @import("real_js");

pub const State = real.State;
pub const Error = real.Error;
pub const Limits = real.Limits;
pub const Language = real.Language;
pub const empty_context = real.empty_context;
pub const heap = real_js.heap;
pub const vm = real_js.vm;
const Vm = real_js.vm.Vm;

const Op = enum(u8) { open = 1, thaw, start, proceed, resolve, snapshot, recycle, collect, close };

/// The result byte of an operation that failed. A state is its own number.
fn code(err: anyerror) u8 { // tidy: vtable
    return switch (err) {
        error.UnknownCall => 10,
        error.NotPaused => 11,
        error.OutOfMemory => 12,
        error.InvalidSnapshot => 13,
        error.StaleSnapshot => 14,
        else => unreachable,
    };
}

const Out = struct {
    var buffer: [1 << 16]u8 = undefined;
    var used: usize = 0;

    fn send() void {
        var from: usize = 0;
        while (from < used) {
            const n = std.os.linux.write(3, buffer[from..].ptr, used - from);
            if (std.os.linux.errno(n) != .SUCCESS) std.process.exit(3);
            from += n;
        }
        used = 0;
    }

    fn bytes(data: []const u8) void {
        var rest = data;
        while (rest.len > 0) {
            if (used == buffer.len) send();
            const n = @min(rest.len, buffer.len - used);
            @memcpy(buffer[used..][0..n], rest[0..n]);
            used += n;
            rest = rest[n..];
        }
    }

    fn int(comptime T: type, value: T) void {
        bytes(std.mem.asBytes(&std.mem.nativeToLittle(T, value)));
    }

    fn text(value: []const u8) void {
        int(u32, @intCast(value.len));
        bytes(value);
    }
};

/// The hashes of the last snapshots, which `conform` still holds.
var recent: [8]u64 = @splat(0);
var next_recent: u32 = 0;
var next_id: u32 = 0;
/// The cell each VM belongs to, since `gc.collect` takes only the VM.
var owners: [16]struct { vm: ?*Vm, id: u32 } = @splat(.{ .vm = null, .id = 0 });

const Roots = [7]u64;

fn roots(m: *Vm) Roots {
    return .{ m.job_len, m.jobs, @bitCast(m.extra_roots[1]), @bitCast(m.extra_roots[3]), m.realm.js, m.realm.array, m.realm.primary };
}

fn head(op: Op, id: u32) void {
    Out.int(u8, @backingInt(op));
    Out.int(u32, id);
}

fn writeLimits(limits: Limits) void {
    Out.int(u64, limits.memory_bytes);
    Out.int(u64, limits.max_checks);
    Out.int(u64, limits.slice);
    Out.int(u64, limits.seed);
}

fn after(m: *Vm, result: u8, report: []const u8) void {
    Out.int(u8, result);
    Out.int(u64, m.fuel);
    Out.int(u64, m.fuel_overdraft);
    Out.int(u64, m.fuel_charged);
    Out.int(u32, m.heap.top);
    Out.int(u32, m.collections);
    Out.int(u64, m.heap.inject);
    Out.int(u64, m.random_state);
    Out.text(report);
}

pub const flush = Out.send;

/// Leaves the next id to a child process.
pub fn skipId() void {
    next_id += 1;
}

pub const Cell = struct {
    inner: real.Cell,
    id: u32,
    vm: *Vm,
    run: @TypeOf(@as(real.Cell, undefined).run),
    clock: ?*const fn () f64,
    marks: usize,
    seen: Roots,

    pub fn open(limits: Limits) Error!Cell {
        next_id += 1;
        head(.open, next_id);
        writeLimits(limits);
        const inner = real.Cell.open(limits) catch |err| {
            Out.int(u8, code(err));
            return err;
        };
        Out.int(u8, 0);
        return opened(inner);
    }

    fn opened(inner: real.Cell) Cell {
        const m = inner.vm;
        const cell: Cell = .{ .inner = inner, .id = next_id, .vm = m, .run = inner.run, .clock = m.clock, .marks = m.marks.len, .seen = roots(m) };
        Out.int(u64, m.random_state);
        Out.int(u64, @bitCast(m.time_origin));
        for (&owners) |*o| if (o.vm == null) {
            o.* = .{ .vm = m, .id = cell.id };
            break;
        } else if (o.vm == m) unreachable;
        after(m, 0, "");
        return cell;
    }

    pub fn thaw(limits: Limits, bytes: []const u8) !Cell {
        next_id += 1;
        head(.thaw, next_id);
        writeLimits(limits);
        const hash = std.hash.Wyhash.hash(0, bytes);
        Out.int(u64, hash);
        const known = std.mem.indexOfScalar(u64, &recent, hash) != null;
        Out.text(if (known) "" else bytes);
        const inner = real.Cell.thaw(limits, bytes) catch |err| {
            Out.int(u8, code(err));
            Out.send();
            return err;
        };
        Out.int(u8, 0);
        return opened(inner);
    }

    /// What the driver set since the last operation.
    fn before(cell: *Cell, op: Op) void {
        const m = cell.vm;
        cell.inner.run = cell.run;
        head(op, cell.id);
        Out.int(u64, m.fuel);
        Out.int(u64, m.fuel_overdraft);
        Out.int(u64, cell.run.slice);
        Out.int(u64, m.heap.inject);
        Out.int(u32, m.heap.inject_odds);
        Out.int(u32, m.heap.inject_left);
        const own = m.marks.len == cell.marks;
        Out.int(u32, if (own) 0xffff_ffff else @intCast(m.marks.len + 64 - real_js.gc.markWords(m.heap.bytes.len, 64)));
        Out.int(u32, m.collect_after);
        Out.int(u8, @intFromBool(m.verify_heap));
        // A driver's own clock stands still, so one reading serves the whole run.
        const fixed = m.clock != cell.clock;
        Out.int(u64, if (fixed) @bitCast(m.clock.?()) else 0);
        const now = roots(m);
        const planted = !std.mem.eql(u64, &now, &cell.seen);
        Out.int(u8, @intFromBool(planted));
        if (planted) for (now) |word| Out.int(u64, word);
    }

    fn done(cell: *Cell, state: State) State {
        cell.run = cell.inner.run;
        cell.seen = roots(cell.vm);
        after(cell.vm, @intCast(@backingInt(state)), if (state == .paused) "" else cell.inner.report());
        return state;
    }

    fn refused(cell: *Cell, err: Error) Error {
        cell.run = cell.inner.run;
        cell.seen = roots(cell.vm);
        after(cell.vm, code(err), "");
        return err;
    }

    pub fn start(cell: *Cell, context: []const u8, source: []const u8) State {
        return cell.startWithLanguage(context, source, .js);
    }

    pub fn startWithLanguage(cell: *Cell, context: []const u8, source: []const u8, language: Language) State {
        cell.before(.start);
        Out.int(u8, @intFromBool(language == .ts));
        Out.text(context);
        Out.text(source);
        return cell.done(cell.inner.startWithLanguage(context, source, language));
    }

    pub fn proceed(cell: *Cell) Error!State {
        cell.before(.proceed);
        const state = cell.inner.proceed() catch |err| return cell.refused(err);
        return cell.done(state);
    }

    pub fn resolve(cell: *Cell, id: u32, json: []const u8, failed: bool) Error!State {
        cell.before(.resolve);
        Out.int(u32, id);
        Out.int(u8, @intFromBool(failed));
        Out.text(json);
        const state = cell.inner.resolve(id, json, failed) catch |err| return cell.refused(err);
        return cell.done(state);
    }

    pub fn snapshot(cell: *Cell, w: *std.Io.Writer) std.Io.Writer.Error!void {
        cell.before(.snapshot);
        var own: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer own.deinit();
        try cell.inner.snapshot(&own.writer);
        const hash = std.hash.Wyhash.hash(0, own.written());
        recent[next_recent] = hash;
        next_recent = (next_recent + 1) % 8;
        Out.int(u64, hash);
        Out.int(u32, @intCast(own.written().len));
        _ = cell.done(.waiting);
        try w.writeAll(own.written());
    }

    pub fn recycle(cell: *Cell) Error!void {
        cell.before(.recycle);
        cell.inner.recycle() catch |err| {
            Out.int(u8, code(err));
            return err;
        };
        Out.int(u8, 0);
        Out.int(u64, cell.vm.random_state);
        Out.int(u64, @bitCast(cell.vm.time_origin));
        cell.clock = cell.vm.clock;
        cell.marks = cell.vm.marks.len;
        _ = cell.done(.waiting);
    }

    pub fn report(cell: *const Cell) []const u8 {
        return cell.inner.report();
    }

    pub fn close(cell: *Cell) void {
        head(.close, cell.id);
        for (&owners) |*o| if (o.vm == cell.vm) {
            o.vm = null;
        };
        cell.inner.close();
        Out.send();
    }
};

pub const gc = struct {
    pub const markWords = real_js.gc.markWords;
    pub const verify = real_js.gc.verify;

    pub fn collect(m: *Vm) void {
        const id = for (owners) |o| {
            if (o.vm == m) break o.id;
        } else unreachable;
        real_js.gc.collect(m);
        head(.collect, id);
        Out.int(u32, m.heap.top);
        Out.int(u32, m.collections);
    }
};
