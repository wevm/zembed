//! Private native ABI for the Rust host. Only the cell owns long-lived buffers.
const std = @import("std");
const backend = @import("backend");
const Cell = backend.Cell;
const pages = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;

// Rust recycles owned cells on both targets.
pub const reuse_modules = true;
// Only the Rust host decodes a single call or store as a tuple.
pub const tuple_reports = true;

comptime {
    _ = @import("fs_bridge");
}

// Fixed pairs borrow bytes for the duration of a call. A report borrows until the next call.
const Bytes = extern struct {
    ptr: [*]const u8,
    len: u64,

    fn slice(self: Bytes) []const u8 {
        return self.ptr[0..@intCast(self.len)];
    }
};

const Limits = extern struct {
    memory_bytes: u64,
    max_checks: u64,
    slice: u64,

    fn native(self: Limits) backend.Limits {
        return .{
            .memory_bytes = self.memory_bytes,
            .max_checks = self.max_checks,
            .slice = self.slice,
        };
    }
};

// The host binds the cell's private callbacks between allocation and evaluation.
export fn zembed_open(out: *?*Cell, limits: Limits) i32 {
    if (out.* != null and std.meta.eql(out.*.?.limits, limits.native())) {
        out.*.?.recycle() catch return -1;
    } else {
        const allocated = pages.create(Cell) catch return -1;
        allocated.* = Cell.open(limits.native()) catch {
            pages.destroy(allocated);
            return -1;
        };
        out.* = allocated;
    }
    return 0;
}

export fn zembed_isolated(memory: u32, fuel: u64) ?*Cell {
    if (memory < 1 << 20 or fuel == 0) return null;
    const cell = pages.create(Cell) catch return null;
    cell.* = Cell.openIsolated(memory, fuel) catch {
        pages.destroy(cell);
        return null;
    };
    return cell;
}

// The host keeps a reference across concurrent calls and cancellation of the root.
export fn zembed_share(cell: *Cell) ?*Cell.Tree {
    const tree = cell.share() catch return null;
    tree.retain();
    return tree;
}

export fn zembed_tree(memory: u32, fuel: u64) ?*Cell.Tree {
    return Cell.Tree.create(memory, fuel) catch null;
}

export fn zembed_release(tree: *Cell.Tree) void {
    tree.release();
}

export fn zembed_child(out: **Cell, tree: *Cell.Tree, memory: u32, fuel: u64) i32 {
    const cell = pages.create(Cell) catch return 2;
    cell.* = Cell.openChild(tree, memory, fuel) catch |err| {
        pages.destroy(cell);
        return switch (err) {
            error.NoFuel => 1,
            error.OutOfMemory => 2,
            else => -1,
        };
    };
    out.* = cell;
    return 0;
}

// The host owns `context` and the readers. A null reader keeps the system source.
export fn zembed_journal(
    cell: *Cell,
    context: ?*anyopaque,
    wall: ?backend.Sources.Reader,
    monotonic: ?backend.Sources.Reader,
    number: ?backend.Sources.Reader,
) void {
    const any = wall != null or monotonic != null or number != null;
    cell.setSources(if (!any) null else .{
        .context = context,
        .wall = wall,
        .monotonic = monotonic,
        .number = number,
    });
}

// Crypto bytes for Node and Web images when the host supplies no random source.
export fn zembed_entropy(bytes: Bytes) bool {
    return backend.entropy(@constCast(bytes.slice()));
}

export fn zembed_limit(cell: *const Cell) u32 {
    return @backingInt(cell.limit);
}

export fn zcc_set_host(
    cell: *Cell,
    ctx: ?*anyopaque,
    callback: ?*const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) u32,
) void {
    cell.setHost(ctx, callback);
}

export fn zembed_spawn(
    cell: *Cell,
    state: *i32,
    language: u32,
    context: Bytes,
    source: Bytes,
) i32 {
    const lang: backend.Language = switch (language) {
        0 => .js,
        1 => .ts,
        else => return -1,
    };
    state.* = @backingInt(cell.startWithLanguage(context.slice(), source.slice(), lang));
    return 0;
}

export fn zembed_session(cell: *Cell, context: Bytes) i32 {
    return if (cell.initSession(context.slice()) == .done) 0 else -1;
}

export fn zembed_turn(
    cell: *Cell,
    state: *i32,
    language: u32,
    source: Bytes,
    max_checks: u64,
    slice: u64,
    grants: Bytes,
) i32 {
    const lang: backend.Language = switch (language) {
        0 => .js,
        1 => .ts,
        else => return -1,
    };
    state.* = @backingInt(cell.turn(source.slice(), lang, max_checks, slice, grants.slice()) orelse return -1);
    return 0;
}

export fn zembed_idle(cell: *const Cell) i32 {
    return if (cell.run.phase == .done) 1 else 0;
}

export fn zembed_restore(
    out: **Cell,
    state: *i32,
    limits: Limits,
    snapshot: Bytes,
    session: u32,
) i32 {
    if (session > 1) return -1;
    if (snapshot.len > Cell.max_snapshot_bytes) return -1;
    const cell = pages.create(Cell) catch return -1;
    const thaw = if (session == 1)
        Cell.thawSession(limits.native(), snapshot.slice())
    else
        Cell.thaw(limits.native(), snapshot.slice());
    cell.* = thaw catch {
        pages.destroy(cell);
        return -1;
    };
    // Never replenish a checkpoint's remaining budget when the new host caps it.
    if (limits.max_checks != 0) {
        cell.vm.fuel = @min(cell.vm.fuel, cell.fuel);
        cell.vm.fuel_overdraft = @min(cell.vm.fuel_overdraft, cell.fuel - cell.vm.fuel);
    }
    if (limits.slice != 0 and (cell.run.slice == 0 or limits.slice < cell.run.slice)) {
        cell.run.slice = limits.slice;
    }
    if (cell.run.phase == .paused) {
        state.* = @backingInt(backend.State.paused);
    } else if (session == 1 and cell.run.phase == .done) {
        state.* = @backingInt(backend.State.done);
    } else if (cell.run.phase == .waiting and cell.writeWaiting()) {
        state.* = @backingInt(backend.State.waiting);
    } else {
        cell.close();
        pages.destroy(cell);
        return -1;
    }
    out.* = cell;
    return 0;
}

export fn zembed_close(cell: *Cell) i32 {
    cell.close();
    pages.destroy(cell);
    return 0;
}

export fn zembed_settle(cell: *Cell, state: *i32, id: u32, value: Bytes, failed: u32) i32 {
    if (failed > 1) return -1;
    state.* = @backingInt(cell.resolve(id, value.slice(), failed == 1) catch return -1);
    return 0;
}

export fn zembed_proceed(cell: *Cell, state: *i32) i32 {
    state.* = @backingInt(cell.proceed() catch return -1);
    return 0;
}

export fn zembed_report(cell: *Cell, waiting: u32, out: *Bytes) i32 {
    if (waiting > 1) return -1;
    if (waiting == 1 and !cell.writeWaiting()) return -1;
    const bytes = cell.report();
    out.* = .{ .ptr = bytes.ptr, .len = bytes.len };
    return 0;
}

export fn zembed_snapshot(cell: *Cell, ptr: [*]u8, len: *u32) i32 {
    var writer: std.Io.Writer = .fixed(ptr[0..@min(len.*, Cell.max_snapshot_bytes)]);
    cell.snapshot(&writer) catch return -1;
    std.debug.assert(writer.end > 0);
    std.debug.assert(writer.end <= len.*);
    len.* = @intCast(writer.end);
    return 0;
}
