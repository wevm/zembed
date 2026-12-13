//! Records the realm image of the zembed engine (`src`): builds a realm with
//! `js.init`, which runs `builtins.js`, and writes it with `js.writeImage`, so a cell restores
//! the realm instead of building it (`js.restore`). It writes the image twice: compressed to
//! OUT, for the wasm cell, and stored to STORED, for native cells.
//!
//! The cell reserves source 1 for the prelude. Both images keep its compiled function
//! in `Realm.host` and retain the source for stack traces and Function.toString.
//!
//! jsimage OUT STORED PRELUDE COMPRESSED_SOURCE
const std = @import("std");
const js = @import("js");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) {
        std.debug.print("usage: jsimage OUT STORED PRELUDE COMPRESSED_SOURCE\n", .{});
        std.process.exit(2);
    }
    const memory = try gpa.alignedAlloc(u8, .@"16", 16 << 20);
    defer gpa.free(memory);
    const stack = try gpa.alloc(js.heap.Value, 1 << 12);
    defer gpa.free(stack);
    const frames = try gpa.alloc(js.vm.Frame, 256);
    defer gpa.free(frames);
    const handlers = try gpa.alloc(js.vm.Handler, 256);
    defer gpa.free(handlers);
    const marks = try gpa.alloc(u32, 1 << 16);
    defer gpa.free(marks);
    const regexp = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(regexp);
    const engine = try gpa.create(js.vm.Vm);
    defer gpa.destroy(engine);
    const buffers: js.Buffers = .{
        .memory = memory,
        .stack = stack,
        .frames = frames,
        .handlers = handlers,
        .marks = marks,
        .regexp = regexp,
    };
    try js.init(engine, gpa, buffers);
    const script = try std.Io.Dir.cwd().readFileAlloc(io, args[3], gpa, .unlimited);
    defer gpa.free(script);
    switch (js.compile(engine, gpa, script, .script, 1)) {
        .value => |f| engine.realm.host = f.payload(),
        else => return error.ScriptFailed,
    }
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try js.lz.compressImage(gpa, script, &source.writer);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = source.written() });
    // A collection before writing leaves out what building the realm left behind.
    js.gc.collect(engine);
    const scratch = try gpa.alloc(u8, engine.heap.top);
    defer gpa.free(scratch);
    js.gc.partitionImage(engine, scratch);
    for ([_]bool{ false, true }, args[1..3]) |stored, path| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try js.writeImage(engine, gpa, &out.writer, stored);
        assert(out.written().len > 0);
        if (stored) {
            // Reuse the alignment gap for Function.toString and exception locations.
            if (script.len > js.stored_heap_offset - js.image_header) return error.PreludeTooLong;
            @memcpy(out.written()[js.image_header..][0..script.len], script);
        } else {
            // Keep the suffix table out of the public image writer's memory budget.
            try js.lz.decompress(out.written()[js.image_header..], scratch);
            out.writer.end = js.image_header;
            try js.realm.encode(init.arena.allocator(), scratch, &out.writer);
            // A cell may thaw a native snapshot on wasm. Both must hash the same realm.
            const decoded = try js.realm.decode(gpa, out.written()[js.image_header..], scratch);
            defer gpa.free(decoded);
            if (!std.mem.eql(u8, decoded, memory[0..engine.heap.top])) return error.RealmMismatch;
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
}
