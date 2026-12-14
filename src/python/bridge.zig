//! Zembed's single Python machine for C, freestanding Wasm and the line worker.
//! One caller owns both frames from start through the last file reply. A new start
//! replaces the invocation. Output bytes remain valid until the next exchange.
const std = @import("std");
const python = @import("root.zig");

pub const capacity = 256 << 10;
const slice = 10_000;
const Scanner = std.json.Scanner;
const ParseError = std.json.ParseError(Scanner);
const Options = std.json.ParseOptions;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

// SDKs send counters as unsigned JSON integers. The generic integer decoder also
// coerces floats through f128, which links a second float parser into both hosts.
const Counter = struct {
    value: u64,

    pub fn jsonParse(_: Allocator, source: *Scanner, _: Options) ParseError!Counter {
        const token = try source.next();
        if (token != .number) return error.UnexpectedToken;
        return .{ .value = try std.fmt.parseInt(u64, token.number, 10) };
    }
};

// Parsing []const u8 directly also accepts arrays of numbers through the same decoder.
const Text = struct {
    bytes: Bytes = "",

    pub fn jsonParse(alloc: Allocator, source: *Scanner, _: Options) ParseError!Text {
        return switch (try source.nextAllocMax(alloc, .alloc_if_needed, capacity)) {
            inline .string, .allocated_string => |s| .{ .bytes = s },
            else => error.UnexpectedToken,
        };
    }
};

const Strings = struct {
    items: []const Bytes = &.{},

    pub fn jsonParse(alloc: Allocator, source: *Scanner, options: Options) ParseError!Strings {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var list: std.ArrayList(Bytes) = .empty;
        while (try source.peekNextTokenType() != .array_end) {
            const text = try Text.jsonParse(alloc, source, options);
            try list.append(alloc, text.bytes);
        }
        _ = try source.next();
        return .{ .items = list.items };
    }
};

const Start = struct {
    argv: Strings,
    stdin: Text = .{},
    fuel: Counter = .{ .value = (python.Options{ .argv = &.{} }).fuel },
    packages: Strings = .{},
};

const Resume = struct {
    id: Counter,
    status: enum { ok, missing, denied, uncertain },
    data: Text = .{},
};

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
    var scratch = std.heap.FixedBufferAllocator.init(&output);
    const frame = std.json.parseFromSliceLeaky(Start, scratch.allocator(), bytes, .{}) catch return 0;
    waiting = false;
    machine.init(.{
        .argv = frame.argv.items,
        .stdin = frame.stdin.bytes,
        .fuel = frame.fuel.value,
        .packages = frame.packages.items,
    }) catch return 0;
    return drive();
}

fn settle(bytes: []const u8) u32 {
    if (!waiting) return 0;
    var scratch = std.heap.FixedBufferAllocator.init(&output);
    const frame = std.json.parseFromSliceLeaky(Resume, scratch.allocator(), bytes, .{}) catch
        return 0;
    const id = std.math.cast(u32, frame.id.value) orelse return 0;
    machine.@"resume"(id, switch (frame.status) {
        .ok => .{ .ok = frame.data.bytes },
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
