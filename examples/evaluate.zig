//! Embeds the engine: builds a realm in buffers the host owns, evaluates a script, and reads its
//! value. The engine does no I/O and allocates nothing after `init` except compiler scratch.
const std = @import("std");
const zembed = @import("zembed");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // Every buffer the realm uses, sized up front: the heap, the value stack, call frames,
    // exception handlers, the collector's marks, and the regular expression scratch.
    const memory = try gpa.alignedAlloc(u8, .@"16", 16 << 20);
    defer gpa.free(memory);
    const stack = try gpa.alloc(zembed.heap.Value, 1 << 12);
    defer gpa.free(stack);
    const frames = try gpa.alloc(zembed.vm.Frame, 256);
    defer gpa.free(frames);
    const handlers = try gpa.alloc(zembed.vm.Handler, 256);
    defer gpa.free(handlers);
    const marks = try gpa.alloc(u32, 1 << 16);
    defer gpa.free(marks);
    const regexp = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(regexp);

    const engine = try gpa.create(zembed.vm.Vm);
    defer gpa.destroy(engine);
    try zembed.init(engine, gpa, .{ .memory = memory, .stack = stack, .frames = frames, .handlers = handlers, .marks = marks, .regexp = regexp });

    // A script defines a function on the global object. Each result comes back as an
    // `Outcome`, never as a Zig error for a JavaScript failure.
    const source = "function sumSquares(n) { let s = 0; for (let i = 1; i <= n; i++) s += i * i; return s }";
    if (zembed.evaluate(engine, gpa, source, .script, 1) != .value) return error.Unexpected;

    // The host reads the function from the global object and calls it with a number.
    const global = zembed.heap.Value.object(engine.realm.global);
    const f = try zembed.vm.getProp(engine, global, try engine.key("sumSquares"));
    const outcome = zembed.call(engine, f, .undefined, &.{zembed.heap.Value.number(6)});
    if (outcome != .value or !outcome.value.isNumber()) return error.Unexpected;
    if (outcome.value.asNumber() != 91) return error.Unexpected;

    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{d}\n", .{outcome.value.asNumber()});
    try stdout.interface.flush();
}
