//! The fuzz target of the snapshot reader (`snapshot.read`), which reads bytes from outside the
//! process. A snapshot ends in a checksum, so random bytes fail at once and reach nothing. The
//! target edits a real snapshot of a run paused mid-call, then writes a fresh checksum, so each
//! input reaches the count, offset, enum, and heap checks behind it.
//!
//! The property: `read` returns an error or a realm whose heap passes `gc.verify`, also after a
//! collection, and it never panics. `zig build test` runs the corpus once, and `zig build fuzz
//! --fuzz=N` searches. A run that `read` accepts is not continued: its frames and bytecode are
//! the writer's own, and the checksum is the boundary against a store that changes them.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const js = @import("zembed.zig");

const Value = js.heap.Value;

/// One realm's buffers, reused across inputs.
const Space = struct {
    vm: js.vm.Vm,
    buffers: js.Buffers,
    snapshot: []const u8,

    fn alloc(gpa: std.mem.Allocator) !js.Buffers {
        return .{
            .memory = try gpa.alignedAlloc(u8, .@"16", 4 << 20),
            .stack = try gpa.alloc(Value, 1 << 12),
            .frames = try gpa.alloc(js.vm.Frame, 256),
            .handlers = try gpa.alloc(js.vm.Handler, 256),
            .marks = try gpa.alloc(u32, 1 << 16),
            .regexp = try gpa.alloc(u8, 1 << 16),
        };
    }

    fn free(gpa: std.mem.Allocator, b: js.Buffers) void {
        gpa.free(b.memory);
        gpa.free(b.stack);
        gpa.free(b.frames);
        gpa.free(b.handlers);
        gpa.free(b.marks);
        gpa.free(b.regexp);
    }
};

/// Writes a snapshot of a run that spent its fuel inside two nested calls, with a pending
/// promise and a queued job, so the frames, the stack, and the queue all hold entries.
fn record(gpa: std.mem.Allocator, space: *Space) ![]u8 {
    try js.init(&space.vm, gpa, space.buffers);
    const src =
        \\globalThis.o = { a: [1, 'two', { three: 3 }], s: new Set([1]) };
        \\globalThis.p = new Promise((r) => { globalThis.r = r }); p.then((x) => x + 1);
        \\Promise.resolve(4).then((x) => x * 2);
        \\function f(n) { let t = 0; for (let i = 0; i < n; i++) t += g(i); return t }
        \\function g(i) { return String(i).length + /a+b/.exec('aab').index }
        \\f(1e9)
    ;
    space.vm.fuel = 20_000;
    const out = js.evaluate(&space.vm, gpa, src, .script, 3);
    if (out != .out_of_fuel) std.debug.panic("{s}", .{@tagName(out)});
    assert(space.vm.fp >= 2);
    var w: std.Io.Writer.Allocating = .init(gpa);
    try js.snapshot.write(&space.vm, gpa, &w.writer, &.{});
    return w.toOwnedSlice();
}

const Context = struct {
    space: *Space,
    plain: []const u8,
    edited: []u8,
};

fn fuzzOne(context: Context, smith: *testing.Smith) anyerror!void { // tidy: vtable
    const base = if (smith.value(bool)) context.plain else context.space.snapshot;
    const body_len = base.len - 8;
    const edited = context.edited[0..base.len];
    @memcpy(edited, base);
    // Up to eight edits: a byte, a little-endian word, or a cut that ends the body early.
    var len = body_len;
    const edits = smith.valueRangeAtMost(u8, 1, 8);
    var k: u8 = 0;
    while (k < edits and len > 0) : (k += 1) {
        const at = smith.valueRangeLessThan(u32, 0, @intCast(len));
        switch (smith.valueRangeAtMost(u8, 0, 4)) {
            0 => edited[at] = smith.value(u8),
            1, 2 => if (at + 4 <= len) {
                const words = [_]u32{ 0, 1, 0xffffffff, 0x80000000, 16, smith.value(u32) };
                const word = words[smith.valueRangeLessThan(u8, 0, words.len)];
                std.mem.writeInt(u32, edited[at..][0..4], word, .little);
            },
            3 => edited[at] +%= 1,
            else => len = at,
        }
    }
    const sum = std.hash.Wyhash.hash(0x7a6a73, edited[0..len]);
    std.mem.writeInt(u64, edited[len..][0..8], sum, .little);
    const space = context.space;
    js.snapshot.read(&space.vm, space.buffers, edited[0 .. len + 8]) catch return;
    try testing.expect(js.gc.verify(&space.vm));
    try testing.expect(space.vm.heap.top <= space.vm.heap.limit);
    js.gc.collect(&space.vm);
    try testing.expect(js.gc.verify(&space.vm));
}

const Find = enum { tag, null_object, class, collection_count, array_cap, inline_cap, props_count };

/// Writes one edit into a heap: the first slot of the first raw value cell, or the class of
/// the first object. A size that overflows the walk cannot pass the writer, which asserts each
/// header, so `deltaDecode`'s check meets it only through `fuzzOne`'s edits.
fn plant(heap: []u8, find: Find) !void {
    var at: u32 = 16;
    while (at < heap.len) {
        const kind = heap[at];
        const size = std.mem.readInt(u32, heap[at + 4 ..][0..4], .little);
        const values = kind == @backingInt(js.heap.Kind.raw) and
            heap[at + 1] == @backingInt(js.heap.RawKind.values) and size > 16;
        const is_object = kind == @backingInt(js.heap.Kind.object);
        const class = heap[at + 16];
        const props = std.mem.readInt(u32, heap[at + 24 ..][0..4], .little);
        const inline_table = is_object and props == at + js.heap.inline_props;
        switch (find) {
            .tag => if (values) {
                std.mem.writeInt(u64, heap[at + 16 ..][0..8], 0xFFF9_00FF_0000_0010, .little);
                return;
            },
            .null_object => if (values) {
                std.mem.writeInt(u64, heap[at + 16 ..][0..8], 0xFFF9_0005_0000_0000, .little);
                return;
            },
            .class => if (is_object) {
                heap[at + 16] = 0xff;
                return;
            },
            // A Set's live count above its entry count, which marking subtracts.
            .collection_count => if (is_object and class == @backingInt(js.heap.Class.set)) {
                const b = std.mem.readInt(u32, heap[at + 40 ..][0..4], .little);
                std.mem.writeInt(u32, heap[at + 44 ..][0..4], b + 1, .little);
                return;
            },
            .array_cap => if (is_object and class == @backingInt(js.heap.Class.array)) {
                const o: *js.heap.Object = @ptrCast(@alignCast(heap[at..].ptr));
                if (o.a != 0) {
                    o.c = std.math.maxInt(u32);
                    return;
                }
            },
            // An inline table whose room runs past its object's cell.
            .inline_cap => if (inline_table) {
                std.mem.writeInt(u32, heap[at + 32 ..][0..4], 0x0fff_ffff, .little);
                std.mem.writeInt(u32, heap[at + 28 ..][0..4], 0x0fff_ffff, .little);
                return;
            },
            // A props cell's count and room past the cell's end.
            .props_count => if (is_object and props != 0 and !inline_table) {
                std.mem.writeInt(u32, heap[at + 32 ..][0..4], 0xffff, .little);
                std.mem.writeInt(u32, heap[at + 28 ..][0..4], 0xffff, .little);
                return;
            },
        }
        at += size;
    }
    return error.NotFound;
}

/// Moves `vm.pinned` 16 bytes into the first bytes cell of 48 bytes or more, over a header
/// written there that spans the rest of the cell.
fn plantPinned(vm: *js.vm.Vm) !void {
    const heap = vm.heap.bytes[0..vm.heap.top];
    var at: u32 = 16;
    while (at < heap.len) {
        const h: *js.heap.Header = @ptrCast(@alignCast(heap[at..][0..16]));
        const bytes = h.kind == .raw and h.flags == @backingInt(js.heap.RawKind.bytes);
        if (bytes and h.size >= 48) {
            const fake: *js.heap.Header = @ptrCast(@alignCast(heap[at + 16 ..][0..16]));
            fake.* = .{
                .kind = .raw,
                .flags = 0,
                .mark = 0,
                .pad = 0,
                .size = h.size - 16,
                .forward = 0,
                .len = 0,
            };
            vm.pinned = at + 16;
            assert(vm.pinned % 16 == 0);
            return;
        }
        at += h.size;
    }
    return error.NotFound;
}

/// Points the realm's `syntax_error` 16 bytes into the first object, where the byte a header
/// keeps its mark in is the object's `bits`, set to read as traced.
fn plantInterior(vm: *js.vm.Vm) !void {
    const heap = vm.heap.bytes[0..vm.heap.top];
    var at: u32 = 16;
    while (at < heap.len) {
        const h: *js.heap.Header = @ptrCast(@alignCast(heap[at..][0..16]));
        if (h.kind == .object) {
            heap[at + 18] = 2;
            vm.realm.syntax_error = at + 16;
            assert(vm.realm.syntax_error % 16 == 0);
            return;
        }
        at += h.size;
    }
    return error.NotFound;
}

/// A corpus entry as `fuzzOne` reads it: one edit of `kind` at `at`, with `byte`.
fn entry(comptime at: u32, comptime kind: u8, comptime byte: u8) *const [8]u8 {
    const where = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, at));
    const bytes = comptime [_]u8{ kind % 2, 1 } ++ where ++ [_]u8{ kind, byte };
    return &bytes;
}

test "fuzz: an edited snapshot with a fresh checksum is refused or reads as a sound heap" {
    const gpa = testing.allocator;
    var space: Space = undefined;
    space.buffers = try Space.alloc(gpa);
    defer Space.free(gpa, space.buffers);
    const snapshot = try record(gpa, &space);
    defer gpa.free(snapshot);
    space.snapshot = snapshot;
    // The unedited snapshot reads back.
    try js.snapshot.read(&space.vm, space.buffers, snapshot);
    try testing.expect(space.vm.fp >= 2);
    var plain = std.Io.Writer.Allocating.init(gpa);
    defer plain.deinit();
    try js.snapshot.encode(&space.vm, gpa, &plain.writer, &.{}, null, true);
    try js.snapshot.read(&space.vm, space.buffers, plain.written());
    const edited = try gpa.alloc(u8, @max(snapshot.len, plain.written().len));
    defer gpa.free(edited);
    // Check the first unknown opcode as well as the largest byte, with a valid checksum.
    for (0..4) |fault| {
        try js.snapshot.read(&space.vm, space.buffers, snapshot);
        const frame = space.vm.frame();
        const h = &space.vm.heap;
        const at = h.code(frame.code).code;
        const len = h.header(at).len;
        const bytes = h.raw(u8, at);
        switch (fault) {
            0 => frame.pc = len,
            1 => bytes[len] ^= 1,
            2 => bytes[0] = @typeInfo(@import("bytecode.zig").Op).@"enum".field_names.len,
            else => bytes[0] = 255,
        }
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try js.snapshot.write(&space.vm, gpa, &w.writer, &.{});
        try testing.expectError(
            error.BadSnapshot,
            js.snapshot.read(&space.vm, space.buffers, w.written()),
        );
    }
    // The edits the fuzzer found, each refused: a value with no known tag, an object value
    // that names no cell, an object class past the last, a Set with more live entries than
    // entries, and a property table that runs past its cell, inline or not. Each goes into the
    // read heap, which a new snapshot then carries.
    const finds = [_]Find{
        .tag,
        .null_object,
        .class,
        .collection_count,
        .array_cap,
        .inline_cap,
        .props_count,
    };
    for (finds) |find| {
        try js.snapshot.read(&space.vm, space.buffers, snapshot);
        try plant(space.vm.heap.bytes[0..space.vm.heap.top], find);
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try js.snapshot.write(&space.vm, gpa, &w.writer, &.{});
        const read = js.snapshot.read(&space.vm, space.buffers, w.written());
        try testing.expectError(error.BadSnapshot, read);
    }
    // A pinned top inside a cell: a fake header in a bytes cell's payload ends at the cell's end,
    // so a walk from `pinned` and a walk from the heap's start each look sound.
    try js.snapshot.read(&space.vm, space.buffers, snapshot);
    try plantPinned(&space.vm);
    var straddle: std.Io.Writer.Allocating = .init(gpa);
    defer straddle.deinit();
    const base = space.vm.heap.bytes[0..space.vm.pinned];
    try js.snapshot.write(&space.vm, gpa, &straddle.writer, base);
    const read = js.snapshot.read(&space.vm, space.buffers, straddle.written());
    try testing.expectError(error.BadSnapshot, read);
    // A realm root into an object's payload, where a byte reads as a traced mark. The fuzzer
    // found it with one edit of a realm offset.
    try js.snapshot.read(&space.vm, space.buffers, snapshot);
    try plantInterior(&space.vm);
    var interior: std.Io.Writer.Allocating = .init(gpa);
    defer interior.deinit();
    try js.snapshot.write(&space.vm, gpa, &interior.writer, &.{});
    try testing.expectError(
        error.BadSnapshot,
        js.snapshot.read(&space.vm, space.buffers, interior.written()),
    );
    // The corpus edits the header, the scalars, the frames, and the heap.
    const context = Context{ .space = &space, .edited = edited, .plain = plain.written() };
    try testing.fuzz(context, fuzzOne, .{ .corpus = &.{
        entry(8, 0, 0xff),
        entry(20, 3, 0),
        entry(200, 1, 0),
        entry(1000, 0, 7),
        entry(5000, 2, 0),
        entry(60000, 4, 0),
    } });
}
