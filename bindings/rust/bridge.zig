//! Private native ABI for the Rust host. Only the cell owns long-lived buffers.
const std = @import("std");
const backend = @import("backend");
const Cell = backend.Cell;
const pages = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;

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

export fn zembed_start(
    out: *?*Cell,
    state: *i32,
    limits: Limits,
    language: u32,
    context: Bytes,
    source: Bytes,
) i32 {
    const lang: backend.Language = switch (language) {
        0 => .js,
        1 => .ts,
        else => return -1,
    };
    const cell = if (out.* != null and std.meta.eql(out.*.?.limits, limits.native())) reuse: {
        const previous = out.*.?;
        previous.recycle() catch return -1;
        break :reuse previous;
    } else fresh: {
        const allocated = pages.create(Cell) catch return -1;
        allocated.* = Cell.open(limits.native()) catch {
            pages.destroy(allocated);
            return -1;
        };
        out.* = allocated;
        break :fresh allocated;
    };
    cell.tuple_reports = true;
    state.* = @backingInt(cell.startWithLanguage(context.slice(), source.slice(), lang));
    return 0;
}

export fn zembed_restore(out: **Cell, state: *i32, limits: Limits, snapshot: Bytes) i32 {
    if (snapshot.len > Cell.max_snapshot_bytes) return -1;
    const cell = pages.create(Cell) catch return -1;
    cell.* = Cell.thaw(limits.native(), snapshot.slice()) catch {
        pages.destroy(cell);
        return -1;
    };
    cell.tuple_reports = true;
    if (cell.run.phase == .paused) {
        state.* = @backingInt(backend.State.paused);
    } else if (cell.writeWaiting()) {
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
