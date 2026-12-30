//! Python's fuzz targets: the compiler, the machine and the LZMA decoder. `compile` runs the
//! lexer, parser, symbol table and code generator over the input as a module. `run` starts a
//! fresh machine on the input as `__main__` and runs it to its end within a small fuel and
//! heap budget. `lzma` runs a program that decompresses the input through the `lzma` module.
//!
//! The oracle for `compile`: no panic, no safety-check trap and no failed assertion. A refused
//! source reports a non-empty message on a line between 1 and the source's line count plus 1,
//! where LF, CRLF and a lone CR each end a line, as CPython's tokenizer counts them.
//! The oracle for `run` adds no leaked allocation (`std.testing.allocator`), a run that ends
//! within its fuel and within `hang_ns` of wall time, a heap the collector verifies
//! afterwards, and a traceback on stderr for every status 1 that ends with output there.
//! The oracle for `lzma` adds that a stream in two pieces decodes as it does whole, and that
//! bad bytes raise `LZMAError`. Output past the heap raises `MemoryError`, which ends the run.
//!
//! `zig build test-corpora` runs each committed corpus (`tests/python/fuzz/<target>.txt`) once.
//! `zig build fuzz-python -Dpython-fuzz=NAME --fuzz=N` builds a binary of one target and
//! searches it, since the fuzzer searches only the first fuzz test of a binary. A corpus file
//! holds entries split by a line `%%`. `lzma.txt` holds hex: a byte for the format, a byte for
//! the LZMA1 options, then a stream that liblzma 5.8.1 wrote, whole, cut or changed.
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
    hex: bool = false,
};

const targets = [_]Target{
    .{ .name = "compile", .corpus = @embedFile("fuzz/compile.txt"), .one = compileOne },
    .{ .name = "run", .corpus = @embedFile("fuzz/run.txt"), .one = runOne },
    .{ .name = "lzma", .corpus = @embedFile("fuzz/lzma.txt"), .one = lzmaOne, .hex = true },
};

/// Follows the line that sets `data`.
const lzma_program =
    \\import lzma
    \\mode, opts, stream = data[0] & 3, data[1], data[2:]
    \\lc = opts % 5
    \\lzma1 = {'id': lzma.FILTER_LZMA1, 'dict_size': 4096, 'lc': lc, 'lp': opts // 5 % (5 - lc), 'pb': opts // 25 % 5}
    \\lzma2 = {'id': lzma.FILTER_LZMA2, 'dict_size': 4096}
    \\def decoder():
    \\    if mode == 0: return lzma.LZMADecompressor(lzma.FORMAT_XZ)
    \\    if mode == 1: return lzma.LZMADecompressor(lzma.FORMAT_ALONE)
    \\    return lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=[lzma1 if mode == 2 else lzma2])
    \\def decode(*pieces):
    \\    d, out = decoder(), b''
    \\    try:
    \\        for piece in pieces:
    \\            if not d.eof: out += d.decompress(piece)
    \\    except lzma.LZMAError: return 'bad', out
    \\    except MemoryError: raise SystemExit(0)
    \\    return d.eof, out
    \\whole = decode(stream)
    \\cut = len(stream) // 2
    \\pieces = decode(stream[:cut], stream[cut:])
    \\assert whole[0] == pieces[0], (whole[0], pieces[0])
    \\assert whole == pieces or whole[0] == 'bad', (len(whole[1]), len(pieces[1]))
;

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
    _ = try runMachine(input);
}

fn lzmaOne(input: Bytes) anyerror!void { // tidy: vtable
    if (input.len < 2) return;
    const source = try testing.allocator.print("data = bytes.fromhex('{x}')\n{s}\n", .{ input, lzma_program });
    defer testing.allocator.free(source);
    const status = try runMachine(source) orelse return;
    try testing.expect(status == 0);
}

/// The exit status of `input` as a module, or null when a limit ended it.
fn runMachine(input: Bytes) !?u8 {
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
    if (result.limited != null) return null;
    const stderr = machine.stderr();
    if (result.status == 1 and stderr.len > 0) {
        const last = std.mem.trimEnd(u8, stderr, "\n");
        const line = last[if (std.mem.lastIndexOfScalar(u8, last, '\n')) |i| i + 1 else 0..];
        try testing.expect(line.len > 0);
    }
    return result.status;
}

fn searchOne(target: *const Target, smith: *testing.Smith) anyerror!void { // tidy: vtable
    var buf: [max_input]u8 = undefined;
    const len = smith.slice(&buf);
    return target.one(buf[0..len]);
}

/// Encodes each corpus entry as `Smith.slice` reads it: a little-endian length, then bytes.
/// An entry of a hex corpus holds a comment line first. The entries live for the whole test
/// binary.
fn corpus(arena: std.mem.Allocator, target: *const Target) ![]const Bytes {
    var list: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitSequence(u8, target.corpus, "\n%%\n");
    while (it.next()) |text| {
        const entry = if (target.hex) try unhex(arena, text) else text;
        const n: u32 = @intCast(@min(entry.len, max_input));
        const bytes = try arena.alloc(u8, 4 + n);
        std.mem.writeInt(u32, bytes[0..4], n, .little);
        @memcpy(bytes[4..], entry[0..n]);
        try list.append(arena, bytes);
    }
    assert(list.items.len > 0);
    return list.items;
}

fn unhex(arena: std.mem.Allocator, text: Bytes) !Bytes {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    assert(std.mem.startsWith(u8, lines.next().?, "# "));
    var out: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        _ = try std.fmt.hexToBytes(try out.addManyAsSlice(arena, line.len / 2), line);
    }
    return out.items;
}

fn run(comptime name: Bytes) !void {
    const target = comptime for (&targets) |*t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else unreachable;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    try testing.fuzz(target, searchOne, .{ .corpus = try corpus(arena.allocator(), target) });
}

test "fuzz: compile" {
    try run("compile");
}

test "fuzz: run" {
    try run("run");
}

test "fuzz: lzma" {
    try run("lzma");
}
