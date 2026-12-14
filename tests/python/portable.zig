//! Drive the no-host Python continuation through the same checkpoints on native and wasm.
//! Native stdout and wasm memory hold each body after its little-endian u32 length.
const std = @import("std");
const py = @import("py");
const expect = std.testing.expect;
const Body = [py.capacity]u8;
const limit = 64;
const cases = [_]struct { source: []const u8, output: []const u8 }{
    .{ .source = "x = 40\nprint(x + 2)", .output = "42\n" },
    // Multiplication precedes subtraction, so 2 - 3 * -4 yields 14.
    .{ .source = "s = 'answer'\nprint(s)\nx = -4\nprint(2 - 3 * x)", .output = "answer\n14\n" },
};
var transcript: [cases.len * (limit + 1) * (py.capacity + 4)]u8 = undefined;

fn reject(body: *Body, len: u32) !void {
    const before = body.*;
    try expect(py.advance(body, len) == null);
    try expect(std.mem.eql(u8, &before, body));
}

fn damaged(bytes: []const u8, charge: u32) !void {
    var copy: Body = @splat(0xaa);
    @memcpy(copy[0..bytes.len], bytes);
    const len: u32 = @intCast(bytes.len);
    try expect(!py.valid(copy[0 .. len - 1], charge, false));
    try reject(&copy, len - 1);
    copy[0] ^= 0xff;
    try expect(!py.valid(copy[0..len], charge, false));
    try reject(&copy, len);
}

fn run() !u32 {
    var used: u32 = 0;
    var body: Body = @splat(0x55);
    var restored: Body = @splat(0xaa);
    for (cases) |case| {
        var len = py.start(&body, case.source) orelse return error.Start;
        const initial = py.start(&restored, case.source) orelse return error.Restart;
        try expect(len == initial);
        try expect(std.mem.eql(u8, body[0..len], restored[0..len]));
        var charge: u32 = 0;
        var exited = false;
        while (charge <= limit) : (charge += 1) {
            const bytes = body[0..len];
            try expect(py.valid(bytes, charge, exited));
            try expect(!py.valid(bytes, charge, !exited));
            if (charge != 0) try expect(!py.valid(bytes, charge - 1, exited));

            std.mem.writeInt(u32, transcript[used..][0..4], len, .little);
            used += 4;
            @memcpy(transcript[used..][0..len], bytes);
            used += len;
            if (exited) {
                try expect(charge > 2);
                const output = py.output(bytes) orelse return error.Output;
                try expect(std.mem.eql(u8, case.output, output));
                try reject(&body, len);
                break;
            }

            try damaged(bytes, charge);
            // Lose a reserved step before checkpoint. Takeover pays for it but resumes old bytes.
            @memset(&restored, 0xaa);
            @memcpy(restored[0..len], bytes);
            const lost = py.advance(&body, len) orelse return error.Advance;
            try expect(py.valid(restored[0..len], charge + 1, false));
            const retry = py.advance(&restored, len) orelse return error.Resume;
            try expect(retry.len == lost.len);
            try expect(retry.exited == lost.exited);
            len = retry.len;
            exited = retry.exited;
            try expect(std.mem.eql(u8, body[0..len], restored[0..len]));
            try expect(py.valid(restored[0..len], charge + 2, exited));
        } else return error.StepLimit;
    }
    for ([_][]const u8{ "if True:\n    print(1)", "while True:\n    print(1)", "open('x')" }) |bad| {
        const before = body;
        try expect(py.start(&body, bad) == null);
        try expect(std.mem.eql(u8, &before, &body));
    }
    return used;
}

test "portable Python checkpoints survive a lost reservation without duplicate output" {
    try expect(try run() > 0);
}

pub const main = if (@import("builtin").cpu.arch.isWasm()) struct {
    fn entry() void {}
}.entry else native;

fn native(init: std.process.Init) !void {
    const len = try run();
    try std.Io.File.stdout().writeStreamingAll(init.io, transcript[0..len]);
}

export fn portable_run() u32 {
    return run() catch 0;
}

export fn portable_bytes() [*]const u8 {
    return &transcript;
}
