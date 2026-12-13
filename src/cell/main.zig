//! `zembed-cell`: runs cells in their own process, on the zembed engine (`cell.zig`). It reads
//! one JSON request per line on stdin, `{"id":...,"source":...,"context":...}` to start a cell,
//! `{"id":...,"call":N,"value":...,"failed":false}` to settle a nested call, and `{"drop":id}`.
//! It writes one line per cell operation on stdout: `{"status":N,"report":...}`, the operation's
//! completion. The host times the cell. End of input ends the process.
//! A start defaults to `"language":"js"`. `"language":"ts"` enables type erasure.
//!
//! A start or resolve with `"snapshot":true` adds `"snapshot":"<base64>"` to a waiting cell's
//! line, the cell's `Cell.snapshot`. `{"id":...,"thaw":"<base64>"}` opens the cell from such a
//! snapshot and answers status 0 with every call it waits on (`Cell.writeWaiting`).
//!
//! Limits: a request line holds at most 16 MiB. `--memory-bytes N` and `--max-checks N` set each
//! cell's `Cell.Limits`, whose defaults apply otherwise.

const std = @import("std");
const cell_mod = @import("backend");
const Cell = cell_mod.Cell;
const Limits = cell_mod.Limits;

// Skip the 256 KiB signal stack that startup clears even for one empty cell.
pub const std_options: std.Options = .{ .signal_stack_size = null };

// Stripped Linux cells omit unwind tables. Report safety traps without a native stack trace.
const builtin = @import("builtin");
const streams_only = builtin.strip_debug_info and builtin.os.tag == .linux and builtin.mode != .debug;
pub const panic = if (builtin.strip_debug_info and builtin.os.tag == .linux)
    std.debug.simple_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

// Both the protocol and safety traps must use the stream table. Even one full table
// retains the process, directory and network implementations in the executable.
const Io = std.Io;
const threaded = Io.Threaded.global_single_threaded;
pub const std_options_debug_io: Io = if (streams_only) blk: {
    const base = threaded.io();
    var v = Io.failing.vtable.*;
    v.operate = base.vtable.operate;
    v.swapCancelProtection = base.vtable.swapCancelProtection;
    v.fileEnableAnsiEscapeCodes = base.vtable.fileEnableAnsiEscapeCodes;
    v.lockStderr = lockStderr;
    v.unlockStderr = unlockStderr;
    const table = v;
    break :blk .{ .userdata = base.userdata, .vtable = &table };
} else threaded.io();

// The process has one writer. The default stderr lock installs a full table on first use.
var stderr: Io.File.Writer = undefined;
fn lockStderr(_: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    const io = std_options_debug_io;
    stderr = Io.File.stderr().writerStreaming(io, &.{});
    const env = threaded.environ.process_environ;
    return .{
        .file_writer = &stderr,
        .terminal_mode = mode orelse try Io.Terminal.Mode.detect(
            io,
            stderr.file,
            env.getPosix("NO_COLOR") != null,
            env.getPosix("CLICOLOR_FORCE") != null,
        ),
    };
}

fn unlockStderr(_: ?*anyopaque) void {
    if (stderr.err == null) stderr.interface.flush() catch {};
    stderr = undefined;
}

const Running = struct {
    id: []u8,
    cell: Cell,
};

// The protocol reads only argv and the two streams. Skip the environment map and worker pool.
pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;
    const io = std_options_debug_io;
    var arg_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arg_arena.deinit();
    var limits: Limits = .{};
    const args = try init.args.toSlice(arg_arena.allocator());
    var i: u32 = 1;
    while (i + 1 < args.len) : (i += 2) {
        const value = std.fmt.parseInt(u64, args[i + 1], 10) catch return error.InvalidArgument;
        if (std.mem.eql(u8, args[i], "--memory-bytes")) {
            limits.memory_bytes = value;
        } else if (std.mem.eql(u8, args[i], "--max-checks")) {
            limits.max_checks = value;
        } else return error.InvalidArgument;
    }
    if (i != args.len) return error.InvalidArgument;
    // A raw allocation skips the safe build's fill of fresh memory, which touched all 16 MiB
    // and set both the cell's startup and its idle resident set. The pages stay uncommitted
    // until a long request line reaches them.
    const in_raw = std.heap.page_allocator.rawAlloc(16 << 20, .@"1", @returnAddress()) orelse
        return error.OutOfMemory;
    const in_buffer = in_raw[0 .. 16 << 20];
    defer std.heap.page_allocator.rawFree(in_buffer, .@"1", @returnAddress());
    var stdin = std.Io.File.stdin().readerStreaming(io, in_buffer);
    var out_buffer: [64 << 10]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    var cells: std.ArrayList(Running) = .empty;
    // The last cell that ended, which the next cell reuses (`Cell.recycle`), so a process that
    // runs cells one after another restores the realm into memory it already holds.
    var idle: ?Cell = null;
    defer {
        for (cells.items) |*r| {
            r.cell.close();
            gpa.free(r.id);
        }
        cells.deinit(gpa);
        if (idle) |*c| c.close();
    }
    while (true) {
        const line = stdin.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return reply(
                out,
                2,
                "{\"error\":\"the cell's request is longer than 16 MiB\"}",
                null,
            ),
            else => return err,
        } orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Request = struct {
            id: ?[]const u8 = null,
            drop: ?[]const u8 = null,
            source: ?[]const u8 = null,
            language: []const u8 = "js",
            context: ?[]const u8 = null,
            call: ?u32 = null,
            failed: bool = false,
            snapshot: bool = false,
            thaw: ?[]const u8 = null,
        };
        const request = std.json.parseFromSliceLeaky(
            Request,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch {
            try reply(out, 2, "{\"error\":\"the cell's request is not JSON\"}", null);
            continue;
        };
        if (request.drop) |id| {
            if (find(cells.items, id)) |at| {
                const r = cells.orderedRemove(at);
                retire(&idle, r.cell);
                gpa.free(r.id);
            }
            continue;
        }
        const id = request.id orelse {
            try reply(out, 2, "{\"error\":\"the cell's request has no id\"}", null);
            continue;
        };
        const state, const at = if (request.thaw) |encoded| thawed: {
            const cell = thaw(arena, limits, encoded) orelse {
                try reply(out, 2, "{\"error\":\"the cell could not thaw\"}", null);
                continue;
            };
            try cells.ensureUnusedCapacity(gpa, 1);
            const owned = try gpa.dupe(u8, id);
            cells.appendAssumeCapacity(.{ .id = owned, .cell = cell });
            break :thawed .{ cell_mod.State.waiting, cells.items.len - 1 };
        } else if (request.source) |source| started: {
            const language = std.meta.stringToEnum(cell_mod.Language, request.language) orelse {
                try reply(out, 2, "{\"error\":\"unsupported cell language\"}", null);
                continue;
            };
            try cells.ensureUnusedCapacity(gpa, 1);
            const owned = try gpa.dupe(u8, id);
            errdefer gpa.free(owned);
            cells.appendAssumeCapacity(.{ .id = owned, .cell = try fresh(&idle, limits) });
            const at = cells.items.len - 1;
            break :started .{
                cells.items[at].cell.startWithLanguage(
                    request.context orelse cell_mod.empty_context,
                    source,
                    language,
                ),
                at,
            };
        } else resolved: {
            const at = find(cells.items, id) orelse {
                try reply(out, 2, "{\"error\":\"the cell is not running\"}", null);
                continue;
            };
            // The engine writes the value last, before `,"failed":`, so it is the bytes between.
            const key = ",\"value\":";
            const start = (std.mem.indexOf(u8, line, key) orelse 0) + key.len;
            const end = std.mem.lastIndexOf(u8, line, ",\"failed\":") orelse line.len;
            if (request.call == null or start >= end) {
                try reply(out, 2, "{\"error\":\"the cell's request names no call\"}", null);
                continue;
            }
            const state = cells.items[at].cell.resolve(
                request.call.?,
                line[start..end],
                request.failed,
            ) catch {
                try reply(out, 2, "{\"error\":\"the cell has no such call waiting\"}", null);
                continue;
            };
            break :resolved .{ state, at };
        };
        const running = &cells.items[at];
        const report = running.cell.report();
        if (state == .waiting) {
            const snapshot = if (request.snapshot)
                try encodeSnapshot(arena, &running.cell)
            else
                null;
            const text = if (report.len > 0) report else "{\"error\":\"out of memory\"}";
            try reply(out, 0, text, snapshot);
            continue;
        }
        try reply(
            out,
            @intCast(@backingInt(state)),
            if (report.len > 0) report else "{\"error\":\"out of memory\"}",
            null,
        );
        const r = cells.orderedRemove(at);
        retire(&idle, r.cell);
        gpa.free(r.id);
    }
}

/// A fresh cell: the idle one recycled, or a new one when there is none or it fails.
fn fresh(idle: *?Cell, limits: Limits) !Cell {
    var cell = idle.* orelse return Cell.open(limits);
    idle.* = null;
    cell.recycle() catch {
        cell.close();
        return Cell.open(limits);
    };
    return cell;
}

/// Keeps a cell that ended as the idle one, or closes it when one is already idle.
fn retire(idle: *?Cell, cell: Cell) void {
    if (idle.* == null) {
        idle.* = cell;
        return;
    }
    var c = cell;
    c.close();
}

fn find(cells: []const Running, id: []const u8) ?u32 {
    // Each running cell holds a heap of its own, so memory bounds the list far below 2^32.
    std.debug.assert(cells.len < std.math.maxInt(u32));
    for (cells, 0..) |r, i| if (std.mem.eql(u8, r.id, id)) return @intCast(i);
    return null;
}

/// One completion line. `report` is a JSON object, and `snapshot` base64 text or null.
fn reply(out: *std.Io.Writer, status: u32, report: []const u8, snapshot: ?[]const u8) !void {
    std.debug.assert(report.len >= 2);
    std.debug.assert(report[report.len - 1] == '}');
    try out.print("{{\"status\":{d},\"report\":", .{status});
    try out.writeAll(report);
    if (snapshot) |text| try out.print(",\"snapshot\":\"{s}\"", .{text});
    try out.writeAll("}\n");
    try out.flush();
}

/// A waiting cell's snapshot as base64 text in `arena`, or null on a build without snapshots,
/// when the cell cannot write one, or when it passes `Cell.max_snapshot_bytes`.
fn encodeSnapshot(arena: std.mem.Allocator, cell: *Cell) !?[]const u8 {
    if (comptime !@hasDecl(Cell, "snapshot")) return null;
    var raw: std.Io.Writer.Allocating = .init(arena);
    cell.snapshot(&raw.writer) catch return null;
    const bytes = raw.written();
    std.debug.assert(bytes.len > 0);
    if (bytes.len > Cell.max_snapshot_bytes) return null;
    const encoder = std.base64.standard.Encoder;
    const text = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(text, bytes);
}

/// A cell thawed from base64 snapshot `encoded`, whose report lists every call it waits on, or
/// null when the text or the snapshot is refused.
fn thaw(arena: std.mem.Allocator, limits: Limits, encoded: []const u8) ?Cell {
    if (comptime !@hasDecl(Cell, "thaw")) return null;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    const bytes = arena.alloc(u8, size) catch return null;
    decoder.decode(bytes, encoded) catch return null;
    var cell = Cell.thaw(limits, bytes) catch return null;
    if (!cell.writeWaiting()) {
        cell.close();
        return null;
    }
    std.debug.assert(cell.report().len > 0);
    return cell;
}
