//! Zembed's single Python machine for C, freestanding Wasm and the line worker.
//! One caller owns both frames from start through the last file reply. A new start
//! replaces the invocation. Output bytes remain valid until the next exchange.
const std = @import("std");
const python = @import("root.zig");

pub const capacity = 256 << 10;
const slice = 10_000;
const Cursor = @import("lib/json.zig").Cursor;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

// The two flat envelopes share the guest JSON cursor. Unlike Python strings,
// bridge strings cannot carry lone surrogates. Validate after unescaping.
fn text(c: *Cursor, alloc: Allocator) python.Error!Bytes {
    const s = try c.string(alloc);
    if (!std.unicode.utf8ValidateSlice(s)) return error.ValueError;
    return s;
}

fn strings(c: *Cursor, alloc: Allocator) python.Error![]const Bytes {
    if (!c.take("[")) return error.ValueError;
    c.space();
    var list: std.ArrayList(Bytes) = .empty;
    while (!c.take("]")) {
        if (list.items.len != 0) {
            if (!c.take(",")) return error.ValueError;
            c.space();
        }
        try list.append(alloc, try text(c, alloc));
        c.space();
    }
    return list.items;
}

fn counter(c: *Cursor) python.Error!u64 {
    if (c.take("-0") or c.take("0")) return 0;
    const digits = c.rest;
    while (c.rest.len != 0 and std.ascii.isDigit(c.rest[0])) c.rest = c.rest[1..];
    return std.fmt.parseInt(u64, digits[0 .. digits.len - c.rest.len], 10) catch error.ValueError;
}

const Status = enum { ok, missing, denied, uncertain };
const Frame = struct {
    options: python.Options = .{ .argv = &.{} },
    id: u32 = 0,
    status: Status = .ok,
    data: Bytes = "",
};

// Match std.json's enum names and ordinals. Its enum parser excludes negative zero.
fn status(c: *Cursor, alloc: Allocator) python.Error!Status {
    if (std.mem.startsWith(u8, c.rest, "\"")) {
        const name = try text(c, alloc);
        if (std.meta.stringToEnum(Status, name)) |tag| return tag;
        if (std.mem.eql(u8, name, "-0")) return error.ValueError;
        return @fromBackingInt(std.fmt.parseInt(u2, name, 10) catch return error.ValueError);
    }
    if (std.mem.startsWith(u8, c.rest, "-")) return error.ValueError;
    return @fromBackingInt(std.math.cast(u2, try counter(c)) orelse return error.ValueError);
}

// Decode only the expected envelope. A malformed reply must leave the wait intact.
fn decode(bytes: Bytes, reply: bool) python.Error!Frame {
    const Field = enum { argv, stdin, fuel, packages, id, status, data };
    var seen: std.EnumSet(Field) = .empty;
    var scratch = std.heap.FixedBufferAllocator.init(&output);
    const alloc = scratch.allocator();
    // Match the scanner's exact allocations for arrays of short escaped strings.
    var c = Cursor{ .rest = bytes, .compact_strings = true };
    var frame: Frame = .{};
    c.space();
    if (!c.take("{")) return error.ValueError;
    while (true) {
        c.space();
        const field = std.meta.stringToEnum(Field, try text(&c, alloc)) orelse return error.ValueError;
        const reply_field = switch (field) {
            .id, .data, .status => true,
            .argv, .stdin, .fuel, .packages => false,
        };
        if (seen.contains(field) or reply != reply_field) return error.ValueError;
        seen.insert(field);
        c.space();
        if (!c.take(":")) return error.ValueError;
        c.space();
        switch (field) {
            .argv => frame.options.argv = try strings(&c, alloc),
            .stdin => frame.options.stdin = try text(&c, alloc),
            .fuel => frame.options.fuel = try counter(&c),
            .packages => frame.options.packages = try strings(&c, alloc),
            .id => frame.id = std.math.cast(u32, try counter(&c)) orelse return error.ValueError,
            .data => frame.data = try text(&c, alloc),
            .status => frame.status = try status(&c, alloc),
        }
        c.space();
        if (c.take("}")) break;
        if (!c.take(",")) return error.ValueError;
    }
    c.space();
    if (c.rest.len != 0) return error.ValueError;
    if (reply) {
        if (!seen.contains(.id) or !seen.contains(.status)) return error.ValueError;
    } else if (!seen.contains(.argv)) return error.ValueError;
    return frame;
}

var machine: python.Machine = undefined;
var waiting = false;
var input: [capacity]u8 = undefined;
// The machine copies the decoded strings before the writer reuses this storage.
// One MiB covers two 64 KiB streams even at six bytes per escaped character.
var output: [1 << 20]u8 = undefined;

export fn py_input() [*]u8 {
    return &input;
}

export fn py_output() [*]const u8 {
    return &output;
}

export fn py_start(len: u32) u32 {
    if (len > input.len) return 0;
    return start(input[0..len]);
}

export fn py_resume(len: u32) u32 {
    if (len > input.len) return 0;
    return settle(input[0..len]);
}

/// A worker line carries the same unwrapped frame as either ABI call.
/// A failed exchange returns JSON null, the line equivalent of length zero.
pub fn exchange(line: []const u8) []const u8 {
    if (line.len > capacity) return "null";
    if (waiting) {
        const len = settle(line);
        if (len != 0) return output[0..len];
    }
    const len = start(line);
    return if (len == 0) "null" else output[0..len];
}

fn start(bytes: []const u8) u32 {
    const frame = decode(bytes, false) catch return 0;
    waiting = false;
    machine.init(frame.options) catch return 0;
    return drive();
}

fn settle(bytes: []const u8) u32 {
    if (!waiting) return 0;
    const frame = decode(bytes, true) catch return 0;
    machine.@"resume"(frame.id, switch (frame.status) {
        .ok => .{ .ok = frame.data },
        .missing => .missing,
        .denied => .denied,
        .uncertain => .uncertain,
    }) catch return 0;
    waiting = false;
    return drive();
}

fn drive() u32 {
    std.debug.assert(!waiting);
    var writer = std.Io.Writer.fixed(&output);
    // Each slice consumes guest fuel until a file request or termination.
    while (true) switch (machine.run(slice)) {
        .paused => continue,
        .request => |request| {
            std.json.Stringify.value(request, .{}, &writer) catch return 0;
            waiting = true;
            break;
        },
        .done => |result| {
            std.json.Stringify.value(result, .{}, &writer) catch return 0;
            break;
        },
    };
    std.debug.assert(writer.end > 0);
    return @intCast(writer.end);
}

/// The standalone command has no file grants. Result strings borrow the machine.
pub fn runDenied(options: python.Options) python.Error!python.Result {
    try machine.init(options);
    while (true) switch (machine.run(slice)) {
        .paused => continue,
        .request => |request| try machine.@"resume"(request.id, .denied),
        .done => |result| return result,
    };
}
