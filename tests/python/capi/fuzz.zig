//! The C API bridge's fuzz target. Each input is a program for the test extension's `fuzz`
//! function (tests/python/capi/ext/_capi_test/fuzz.inc), which runs it as calls of the C
//! API on a pool of owned references: constructors, containers, items, repr, arithmetic,
//! comparisons, collections, reference counts and forged objects that must fail to cross.
//!
//! The oracle: no panic, no safety-check trap and no failed assertion, a run that ends with
//! status 0, a bridge that verifies afterwards (laws X1, X2, X3, X5 and X7), and as many
//! objects in the C heap after the program and three full collections as before it, since
//! the program releases every reference it takes and the collections free the cycles it
//! built (law X3).
//!
//! `zig build test-corpora` runs the committed corpus (`tests/python/capi/fuzz.txt`) once,
//! and `zig build fuzz-capi --fuzz=N` searches. Entries are split by a line `%%`.
const std = @import("std");
const python = @import("python");
const assert = std.debug.assert;
const testing = std.testing;
const Bytes = []const u8;

/// The most program bytes a run reads.
const max_input = 4 << 10;
const fuel = 50_000_000;
const heap_bytes = 16 << 20;
const c_heap_bytes = 4 << 20;
const mark_slots = 1 << 14;

/// The script that runs a program twice: empty, so every mirror the import makes exists,
/// then the program itself, from the bytes the host appends as a literal. The collections
/// after it free its cycles and run the finalizers of the twins in them.
const prelude = "import _capi_test as t\nt.fuzz(b'')\nt.fuzz(";
const postlude = ")\nimport gc\nfor _ in range(3): gc.collect()\n";

fn runOne(input: Bytes, empty: u32) !void {
    const gpa = testing.allocator;
    const memory = try gpa.alignedAlloc(u8, .@"8", heap_bytes);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const c_heap = try gpa.alignedAlloc(u8, .@"16", c_heap_bytes);
    defer gpa.free(c_heap);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try source.appendSlice(gpa, prelude);
    try literal(gpa, &source, input);
    try source.appendSlice(gpa, postlude);
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    try machine.init(.{ .memory = memory, .marks = marks, .gpa = gpa, .fuel = fuel, .c_heap = c_heap });
    defer machine.deinit();
    try machine.start(source.items, "<fuzz>");
    const result = switch (machine.run(fuel + 1)) {
        .done => |r| r,
        .paused => return error.RunPastFuel,
    };
    if (result.status != 0) {
        std.debug.print("capi fuzz: status {d}: {s}\n", .{ result.status, machine.stderr() });
        return error.Failed;
    }
    const b = python.capiBridge(&machine.vm) orelse return error.NoBridge;
    if (b.verify()) |broken| {
        std.debug.print("capi fuzz: {s}\n", .{broken});
        return error.Unverified;
    }
    try testing.expectEqual(empty, b.objectCount());
}

/// The objects a machine's C heap holds after it ran the empty program twice.
fn emptyObjects() !u32 {
    const gpa = testing.allocator;
    const memory = try gpa.alignedAlloc(u8, .@"8", heap_bytes);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const c_heap = try gpa.alignedAlloc(u8, .@"16", c_heap_bytes);
    defer gpa.free(c_heap);
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    try machine.init(.{ .memory = memory, .marks = marks, .gpa = gpa, .fuel = fuel, .c_heap = c_heap });
    defer machine.deinit();
    try machine.start(prelude ++ "b''" ++ postlude, "<fuzz>");
    switch (machine.run(fuel + 1)) {
        .done => |r| try testing.expectEqual(@as(u8, 0), r.status),
        .paused => return error.RunPastFuel,
    }
    const b = python.capiBridge(&machine.vm) orelse return error.NoBridge;
    return b.objectCount();
}

/// Append `bytes` as a Python bytes literal of hex escapes.
fn literal(gpa: std.mem.Allocator, out: *std.ArrayList(u8), bytes: Bytes) !void {
    try out.appendSlice(gpa, "b'");
    for (bytes) |c| try out.print(gpa, "\\x{x:0>2}", .{c});
    try out.append(gpa, '\'');
    assert(out.items.len >= 3);
}

fn searchOne(empty: u32, smith: *testing.Smith) anyerror!void { // tidy: vtable
    var buf: [max_input]u8 = undefined;
    const len = smith.slice(&buf);
    return runOne(buf[0..len], empty);
}

/// Encodes each corpus entry as `Smith.slice` reads it: a little-endian length, then bytes.
fn corpus(arena: std.mem.Allocator, text: Bytes) ![]const Bytes {
    var list: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitSequence(u8, text, "\n%%\n");
    while (it.next()) |entry| {
        const n: u32 = @intCast(@min(entry.len, max_input));
        const bytes = try arena.alloc(u8, 4 + n);
        std.mem.writeInt(u32, bytes[0..4], n, .little);
        @memcpy(bytes[4..], entry[0..n]);
        try list.append(arena, bytes);
    }
    assert(list.items.len > 0);
    return list.items;
}

test "fuzz: capi" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    try testing.fuzz(try emptyObjects(), searchOne, .{ .corpus = try corpus(arena.allocator(), @embedFile("fuzz.txt")) });
}
