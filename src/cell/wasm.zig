//! Cells (`cell.zig`) as a wasm32-wasi module for JavaScript hosts, built by `zig build wasm`
//! into `zembed-cell.wasm`. The cell needs the host's clock, so the module
//! imports `wasi_snapshot_preview1` for the clock, entropy, and stderr, which the host supplies.
//! `zembed-cell` runs the same cells natively.
//!
//! All sizes and pointers are u32 offsets into this module's memory. A handle is a nonzero u32,
//! and 0 means out of memory.
//!
//! Exports:
//!
//! - `zcc_allocate(len) -> ptr` and `zcc_free(ptr, len)`: memory for arguments, at 16 bytes.
//! - `zcc_open(memory_bytes, max_checks) -> cell` and `zcc_close(cell)`: a cell with
//!   `Cell.Limits` of these values.
//! - `zcc_open_sliced` takes a third argument, the fuel per slice. A pause returns 3.
//!   `zcc_proceed(cell)` continues it or returns -1 at any other stop.
//! - `zcc_isolated(memory_bytes, fuel)` opens a fresh cell on the host clock and a drawn seed.
//! - `zcc_journal(cell, on)` replaces both clocks and `Math.random` with the import
//!   `zembed.journal(cell, kind)`, where kind 0 is wall time, 1 monotonic time and 2 a number.
//!   `zcc_clock(cell, on)` reads a deterministic cell's clock from the same import with kind 3,
//!   which the host records and replays.
//!   `zcc_limit(cell)` distinguishes fuel (1) and heap (2) from guest failure (0).
//! - `zcc_child` joins a budget borrowed from a waiting cell via `zcc_share` or owned
//!   by the host between `zcc_tree` and `zcc_release`. It returns -1 for exhausted fuel.
//! - `zcc_waiting(cell)` replaces the report with all outstanding calls at a wait. After
//!   restore from a pause, earlier calls become visible only once the cell waits again.
//! - `zcc_recycle(cell) -> 0 or -1`: `Cell.recycle`, which makes a cell that ended a fresh one
//!   with the same limits, or -1 when it fails and the host closes the cell.
//! - `zcc_start(cell, context, context_len, source, len) -> state`: `Cell.start`, with `State`
//!   as its value.
//! - `zcc_start_ts` accepts the same arguments in `zembed-cell-ts.wasm` and erases types.
//! - `zcc_resolve(cell, id, json, len, failed) -> state`: `Cell.resolve`, or -1 for a call the
//!   cell does not wait on.
//! - `zcc_report(cell) -> ptr` and `zcc_report_len(cell) -> len`: `Cell.report`, valid until the
//!   cell's next call.
//! - `zcc_snapshot(cell) -> (len << 32) | ptr`: a waiting or paused cell, in memory
//!   the host frees with `zcc_free(ptr, len)`, or 0 when the cell cannot write one.
//! - `zcc_image_build(memory_bytes, scripts, len) -> (len << 32) | ptr` writes a runtime image
//!   in modules with both parsers, and `zcc_image(ptr, len) -> 0` makes every later cell restore
//!   it. An image must start at 16 bytes, as `zcc_allocate` and `zcc_image_build` return it.
//! - `zcc_lib() -> 1 or 2` in Web and Node images, and `zcc_intl() -> 1` in images with Intl
//!   and Temporal (`-Dintl`). A host checks both before it runs a supplied module.
//! - `zcc_thaw(memory_bytes, max_checks, bytes, len) -> cell`: `Cell.thaw` of a snapshot, whose
//!   report lists every call at a wait (`Cell.writeWaiting`), or 0. A pause has no report.
//!   It returns 1, never a cell's address, for a snapshot that another build or image wrote.
const std = @import("std");
const Cell = @import("backend").Cell;
pub const zembed_custom_image = @import("features").custom_image;
pub const zembed_typescript = @import("features").typescript;
pub const time_compile = @import("features").timed;

const gpa = std.heap.wasm_allocator;

const library = @import("features").lib;
const intl = @import("features").intl;
extern "zembed" fn sync(ctx: ?*anyopaque, ptr: [*]const u8, len: u32, out: [*]u8, capacity: u32) u32;

fn bind(cell: *Cell) callconv(.c) void {
    cell.setHost(cell, sync);
}

fn selected() callconv(.c) u32 {
    return library;
}

fn international() callconv(.c) u32 {
    return 1;
}

comptime {
    if (library != 0) {
        @export(&bind, .{ .name = "zcc_bind" });
        @export(&selected, .{ .name = "zcc_lib" });
    }
    // Only an image with Intl and Temporal exports it, so the default module stays unchanged.
    if (intl) @export(&international, .{ .name = "zcc_intl" });
}

// The packer makes this the start function and removes its export. It runs before
// any host can access the module, with the same linear memory as the linked cell.
export fn zcc_unpack() void {
    const data: [*]u8 = @ptrFromInt(@import("features").data_start);
    @import("js").lz.unpack(data);
}

comptime {
    // A `u32` length is the pointer-sized integer of wasm32, so the exports keep their signature.
    std.debug.assert(@bitSizeOf(*u8) == 32);
}

fn bytesOf(ptr: ?[*]const u8, len: u32) []const u8 {
    if (len == 0) return "";
    return ptr.?[0..len];
}

/// Host buffers start at the heap's 16-byte alignment, which a runtime image needs, since a
/// cell reads the image's frozen cells in place (`zcc_image`).
const host_align: std.mem.Alignment = .@"16";

export fn zcc_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alignedAlloc(u8, host_align, @max(len, 1)) catch return null;
    std.debug.assert(bytes.len >= len);
    std.debug.assert(std.mem.isAligned(@intFromPtr(bytes.ptr), host_align.toByteUnits()));
    return bytes.ptr;
}

export fn zcc_free(ptr: ?[*]u8, len: u32) void {
    const start = ptr orelse return;
    std.debug.assert(std.mem.isAligned(@intFromPtr(start), host_align.toByteUnits()));
    const bytes: [*]align(16) u8 = @alignCast(start);
    gpa.free(bytes[0..@max(len, 1)]);
}

/// The runtime image every later cell of this instance restores, empty for the linked one.
var image: []const u8 = &.{};

/// Accepts a runtime image for every later cell: 0, -1 when `checkImage` refuses it or one is
/// already set, or -2 without memory. On success the instance owns the buffer.
export fn zcc_image(bytes: ?[*]const u8, len: u32) i32 {
    if (image.len != 0) return -1;
    const candidate = bytesOf(bytes, len);
    // Frozen cells resolve in place, so an image off the heap's alignment is refused.
    if (!std.mem.isAligned(@intFromPtr(candidate.ptr), host_align.toByteUnits())) return -1;
    @import("backend").checkImage(candidate) catch |err| return switch (err) {
        error.InvalidImage => -1,
        error.OutOfMemory => -2,
    };
    image = candidate;
    std.debug.assert(image.len > 0);
    return 0;
}

/// Runs setup scripts, each a little-endian `u32` length and its bytes, on the linked realm in
/// a heap of `memory_bytes`. Returns `(len << 32) | ptr` of a stored image, or of the error
/// name and message in UTF-8 when the bytes do not start with the stored image magic. The
/// host frees either with `zcc_free`. Returns 0 without memory.
export fn zcc_image_build(memory_bytes: u32, scripts: ?[*]const u8, len: u32) u64 {
    // Only modules with both parsers build images. Both link the same realm, so an image from
    // one restores in the other, and the plain module stays inside its byte budget.
    if (!zembed_typescript) return 0;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var rest = bytesOf(scripts, len);
    while (rest.len >= 4) {
        const size = std.mem.readInt(u32, rest[0..4], .little);
        if (size > rest.len - 4) return 0;
        parts.append(gpa, rest[4..][0..size]) catch return 0;
        rest = rest[4 + size ..];
    }
    if (rest.len != 0) return 0;
    var message: [1024]u8 = undefined;
    var text = std.Io.Writer.fixed(&message);
    const built = @import("backend").buildImage(gpa, memory_bytes, parts.items, &text) catch |err| {
        // A switch keeps the program's whole error name table out of the module.
        const name: []const u8 = switch (err) {
            error.OutOfMemory, error.UnknownCall, error.NotPaused => return 0,
            error.InvalidScript => "InvalidScript",
            error.ScriptFailed => "ScriptFailed",
            error.SetupFuelExhausted => "SetupFuelExhausted",
            error.ClockDuringSetup => "ClockDuringSetup",
            error.RandomDuringSetup => "RandomDuringSetup",
            error.PendingJobs => "PendingJobs",
        };
        const reply = gpa.alignedAlloc(u8, host_align, name.len + 2 + text.end) catch return 0;
        @memcpy(reply[0..name.len], name);
        @memcpy(reply[name.len..][0..2], ": ");
        @memcpy(reply[name.len + 2 ..], text.buffered());
        return @as(u64, reply.len) << 32 | @intFromPtr(reply.ptr);
    };
    // The host frees the image with `zcc_free` and may pass it back to `zcc_image`, so it
    // moves to a buffer at the host alignment.
    defer gpa.free(built);
    const bytes = gpa.alignedAlloc(u8, host_align, built.len) catch return 0;
    @memcpy(bytes, built);
    std.debug.assert(bytes.len > 0);
    return @as(u64, bytes.len) << 32 | @intFromPtr(bytes.ptr);
}

export fn zcc_open(memory_bytes: u32, max_checks: u64) ?*Cell {
    return zcc_open_sliced(memory_bytes, max_checks, 0);
}

export fn zcc_open_sliced(memory_bytes: u32, max_checks: u64, slice: u64) ?*Cell {
    const cell = gpa.create(Cell) catch return null;
    cell.* = Cell.open(.{ .memory_bytes = memory_bytes, .max_checks = max_checks, .slice = slice, .image = image }) catch {
        gpa.destroy(cell);
        return null;
    };
    return cell;
}

export fn zcc_isolated(memory_bytes: u32, fuel: u64) ?*Cell {
    if (memory_bytes < 1 << 20 or fuel == 0) return null;
    const cell = gpa.create(Cell) catch return null;
    cell.* = Cell.openIsolated(memory_bytes, fuel, image, null) catch {
        gpa.destroy(cell);
        return null;
    };
    return cell;
}

extern "zembed" fn journal(cell: u32, kind: u32) f64;

fn journalWall(context: ?*anyopaque) callconv(.c) f64 {
    return journal(@intCast(@intFromPtr(context.?)), 0);
}

fn journalMonotonic(context: ?*anyopaque) callconv(.c) f64 {
    return journal(@intCast(@intFromPtr(context.?)), 1);
}

fn journalNumber(context: ?*anyopaque) callconv(.c) f64 {
    return journal(@intCast(@intFromPtr(context.?)), 2);
}

export fn zcc_journal(cell: *Cell, on: u32) void {
    cell.setSources(if (on == 0) null else .{
        .context = cell,
        .wall = journalWall,
        .monotonic = journalMonotonic,
        .number = journalNumber,
    });
}

fn journalClock(context: ?*anyopaque) callconv(.c) f64 {
    return journal(@intCast(@intFromPtr(context.?)), 3);
}

/// Read a deterministic cell's clock from the host at each read. Other cells ignore it.
export fn zcc_clock(cell: *Cell, on: u32) void {
    cell.setClock(if (on == 0) null else journalClock, cell);
}

/// Seed a fresh cell's clock and generator before it starts. Returns -1 for a zero seed,
/// an invalid start time or a cell that already ran.
export fn zcc_deterministic(cell: *Cell, seed: u64, started_at: f64) i32 {
    if (seed == 0 or !std.math.isFinite(started_at) or started_at < 0) return -1;
    if (cell.run.phase != .idle) return -1;
    cell.setDeterministic(seed, started_at);
    return 0;
}

/// Move a deterministic cell's clock before the next settlement. Other cells ignore it.
export fn zcc_advance(cell: *Cell, now: f64) void {
    cell.advance(now);
}

export fn zcc_limit(cell: *const Cell) u32 {
    return @backingInt(cell.limit);
}

export fn zcc_share(cell: *Cell) ?*Cell.Tree {
    return cell.share() catch null;
}

export fn zcc_tree(memory: u32, fuel: u64) ?*Cell.Tree {
    return Cell.Tree.create(memory, fuel, image, null) catch null;
}

export fn zcc_release(tree: *Cell.Tree) void {
    tree.release();
}

export fn zcc_child(tree: *Cell.Tree, memory: u32, fuel: u64) u32 {
    const cell = gpa.create(Cell) catch return 0;
    cell.* = Cell.openChild(tree, memory, fuel) catch |err| {
        gpa.destroy(cell);
        return if (err == error.NoFuel) std.math.maxInt(u32) else 0;
    };
    return @intFromPtr(cell);
}

export fn zcc_proceed(cell: *Cell) i32 {
    const state = cell.proceed() catch return -1;
    return @intCast(@backingInt(state));
}

export fn zcc_recycle(cell: *Cell) i32 {
    cell.recycle() catch return -1;
    return 0;
}

export fn zcc_close(cell: *Cell) void {
    cell.close();
    gpa.destroy(cell);
}

export fn zcc_session_init(cell: *Cell, context: ?[*]const u8, len: u32) i32 {
    if (cell.run.phase != .idle) return -1;
    return @backingInt(cell.initSession(bytesOf(context, len)));
}

export fn zcc_turn(cell: *Cell, source: ?[*]const u8, len: u32, typed: u32, checks: u64, slice: u64, grants: ?[*]const u8, grants_len: u32) i32 {
    if (typed > @intFromBool(zembed_typescript)) return -1;
    const language: @import("backend").Language = if (typed == 0) .js else .ts;
    const state = cell.turn(bytesOf(source, len), language, checks, slice, bytesOf(grants, grants_len)) orelse return -1;
    return @backingInt(state);
}

export fn zcc_start(
    cell: *Cell,
    context: ?[*]const u8,
    context_len: u32,
    source: ?[*]const u8,
    len: u32,
) i32 {
    const state: i32 = @intCast(
        @backingInt(cell.start(bytesOf(context, context_len), bytesOf(source, len))),
    );
    std.debug.assert(state >= 0);
    std.debug.assert(state <= 3);
    return state;
}

comptime {
    if (zembed_typescript) @export(&startTyped, .{ .name = "zcc_start_ts" });
}

/// The TypeScript build offers the same ABI for both languages.
fn startTyped(
    cell: *Cell,
    context: ?[*]const u8,
    context_len: u32,
    source: ?[*]const u8,
    len: u32,
) callconv(.c) i32 {
    const state = cell.startWithLanguage(bytesOf(context, context_len), bytesOf(source, len), .ts);
    return @intCast(@backingInt(state));
}

export fn zcc_resolve(cell: *Cell, id: u32, json: ?[*]const u8, len: u32, failed: u32) i32 {
    const state = cell.resolve(id, bytesOf(json, len), failed != 0) catch return -1;
    const value: i32 = @intCast(@backingInt(state));
    std.debug.assert(value >= 0);
    std.debug.assert(value <= 3);
    return value;
}

export fn zcc_report(cell: *Cell) [*]const u8 {
    return cell.report().ptr;
}

export fn zcc_waiting(cell: *Cell) i32 {
    return if (cell.writeWaiting()) 0 else -1;
}

export fn zcc_report_len(cell: *Cell) u32 {
    // On wasm32 a slice length is a `u32`, so the cast never narrows.
    return @intCast(cell.report().len);
}

export fn zcc_snapshot(cell: *Cell) u64 {
    if (comptime @hasDecl(Cell, "snapshot")) {
        // The host frees the snapshot with `zcc_free`, which takes the host alignment.
        var out: std.Io.Writer.Allocating = .initAligned(gpa, host_align);
        defer out.deinit();
        cell.snapshot(&out.writer) catch return 0;
        // A snapshot past the cap is dropped, as the native host drops it.
        if (out.written().len > Cell.max_snapshot_bytes) return 0;
        const bytes = out.toOwnedSlice() catch return 0;
        std.debug.assert(bytes.len > 0);
        std.debug.assert(bytes.len < 1 << 32);
        return @as(u64, bytes.len) << 32 | @intFromPtr(bytes.ptr);
    } else return 0;
}

export fn zcc_thaw(memory_bytes: u32, max_checks: u64, bytes: ?[*]const u8, len: u32) u32 {
    return thaw(memory_bytes, max_checks, bytesOf(bytes, len), false);
}

export fn zcc_session_thaw(memory_bytes: u32, max_checks: u64, bytes: ?[*]const u8, len: u32) u32 {
    return thaw(memory_bytes, max_checks, bytesOf(bytes, len), true);
}

/// The address of the thawed cell, 0 for a refusal, or `stale_thaw` for a snapshot from another
/// build. A cell's address is aligned, so it is never 1.
fn thaw(memory_bytes: u32, max_checks: u64, bytes: []const u8, session: bool) u32 {
    const stale_thaw: u32 = 1;
    comptime std.debug.assert(@alignOf(Cell) > stale_thaw);
    if (comptime @hasDecl(Cell, "thaw")) {
        const cell = gpa.create(Cell) catch return 0;
        const limits: @import("backend").Limits = .{
            .memory_bytes = memory_bytes,
            .max_checks = max_checks,
            .image = image,
        };
        cell.* = (if (session) Cell.thawSession(limits, bytes) else Cell.thaw(limits, bytes)) catch |err| {
            gpa.destroy(cell);
            return @intFromBool(err == error.StaleSnapshot) * stale_thaw;
        };
        cell.vm.fuel = @min(cell.vm.fuel, cell.fuel);
        cell.vm.fuel_overdraft = @min(cell.vm.fuel_overdraft, cell.fuel - cell.vm.fuel);
        const address: u32 = @intCast(@intFromPtr(cell));
        if (cell.run.phase == .paused or (session and cell.run.phase == .done)) return address;
        if (!cell.writeWaiting()) {
            cell.close();
            gpa.destroy(cell);
            return 0;
        }
        std.debug.assert(cell.report().len > 0);
        return address;
    } else return 0;
}
