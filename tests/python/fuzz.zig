//! Python's fuzz targets: the compiler and the machine. `compile` runs the lexer, parser,
//! symbol table and code generator over the input as a module. `run` starts a fresh machine
//! on the input as `__main__` and runs it to its end within a small fuel and heap budget.
//!
//! The oracle for `compile`: no panic, no safety-check trap and no failed assertion. A refused
//! source reports a non-empty message on a line between 1 and the source's line count plus 1,
//! where LF, CRLF and a lone CR each end a line, as CPython's tokenizer counts them.
//! The oracle for `run` adds no leaked allocation (`std.testing.allocator`), a run that ends
//! within its fuel and within `hang_ns` of wall time, a heap the collector verifies
//! afterwards, and a traceback on stderr for every status 1 that ends with output there.
//!
//! `zig build test-corpora` runs each committed corpus (`tests/python/fuzz/<target>.txt`) once.
//! `zig build fuzz-python -Dpython-fuzz=NAME --fuzz=N` builds a binary of one target and
//! searches it, since the fuzzer searches only the first fuzz test of a binary. A corpus file
//! holds entries split by a line `%%`.
const std = @import("std");
const python = @import("python");
const assert = std.debug.assert;
const testing = std.testing;
const Bytes = []const u8;

/// The most input bytes a run reads.
const max_input = 8 << 10;
const fuel = 2_000_000;
const heap_bytes = 8 << 20;
const mark_slots = 1 << 14;
/// The wall time a run may take. Work inside one instruction, such as a product of big
/// integers, charges fuel for its size, so a run within its fuel ends well before this.
const hang_ns: i96 = 10 * std.time.ns_per_s;

const Target = struct {
    name: Bytes,
    corpus: Bytes,
    one: *const fn (input: Bytes) anyerror!void, // tidy: vtable
};

const targets = [_]Target{
    .{ .name = "compile", .corpus = @embedFile("fuzz/compile.txt"), .one = compileOne },
    .{ .name = "run", .corpus = @embedFile("fuzz/run.txt"), .one = runOne },
};

fn compileOne(input: Bytes) anyerror!void { // tidy: vtable
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var failure: python.compiler.Failure = .{};
    _ = python.compiler.compileModule(arena.allocator(), input, &failure) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.SyntaxError, error.IndentationError => {
            const lines = lineCount(input);
            try testing.expect(failure.message.len > 0);
            try testing.expect(failure.line >= 1);
            try testing.expect(failure.line <= lines + 1);
            return;
        },
    };
}

/// Lines as Python counts them: LF, CRLF and a lone CR each end one.
fn lineCount(input: Bytes) u32 {
    var lines: u32 = 1;
    for (input, 0..) |c, i| {
        if (c == '\n') lines += 1;
        if (c == '\r' and (i + 1 == input.len or input[i + 1] != '\n')) lines += 1;
    }
    assert(lines >= 1);
    return lines;
}

fn runOne(input: Bytes) anyerror!void { // tidy: vtable
    const gpa = testing.allocator;
    const memory = try gpa.alignedAlloc(u8, .@"8", heap_bytes);
    defer gpa.free(memory);
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    try machine.init(.{ .memory = memory, .marks = marks, .gpa = gpa, .fuel = fuel });
    defer machine.deinit();
    const started = std.Io.Clock.awake.now(testing.io);
    try machine.start(input, "<fuzz>");
    const result = switch (machine.run(fuel + 1)) {
        .done => |r| r,
        .paused => return error.RunPastFuel,
    };
    const took = started.durationTo(std.Io.Clock.awake.now(testing.io));
    if (took.nanoseconds > hang_ns) return error.RunPastWallTime;
    try testing.expect(machine.verify());
    if (result.limited != null) return;
    const stderr = machine.stderr();
    if (result.status == 1 and stderr.len > 0) {
        const last = std.mem.trimEnd(u8, stderr, "\n");
        const line = last[if (std.mem.lastIndexOfScalar(u8, last, '\n')) |i| i + 1 else 0..];
        try testing.expect(line.len > 0);
    }
}

fn searchOne(target: *const Target, smith: *testing.Smith) anyerror!void { // tidy: vtable
    var buf: [max_input]u8 = undefined;
    const len = smith.slice(&buf);
    return target.one(buf[0..len]);
}

/// Encodes each corpus entry as `Smith.slice` reads it: a little-endian length, then bytes.
/// The entries live for the whole test binary.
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

fn run(comptime name: Bytes) !void {
    const target = comptime for (&targets) |*t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else unreachable;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    try testing.fuzz(target, searchOne, .{ .corpus = try corpus(arena.allocator(), target.corpus) });
}

test "fuzz: compile" {
    try run("compile");
}

test "fuzz: run" {
    try run("run");
}
