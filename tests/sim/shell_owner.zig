//! One poll per owner. The test host supplies a trusted head and optional receipt.
const std = @import("std");
const shell = @import("shell");
const wasm = @import("builtin").cpu.arch.isWasm();
const allocator = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
var input: [12290]u8 = undefined;
var output: [12290]u8 = undefined;

export fn incoming() [*]u8 {
    return &input;
}

export fn outgoing() [*]u8 {
    return &output;
}

export fn advance(n: u32) u32 {
    if (n >= 2 and n <= input.len and input[0] == 0xff and input[1] <= 128) {
        const charge = input[1];
        output[0..2].* = .{ 0xff, charge + 1 };
        const body = output[2..];
        if (n == 2) return 2 + (shell.local.start(body, "printf hi | cat") orelse return 0);
        @memcpy(body[0 .. n - 2], input[2..n]);
        const step = shell.local.advance(body, n - 2) orelse return 0;
        if (!shell.local.valid(body[0..step.len], charge, step.exited)) return 0;
        if (step.exited) {
            const bytes = shell.local.output(body[0..step.len]) orelse return 0;
            @memmove(output[0..bytes.len], bytes);
            return @intCast(bytes.len);
        }
        return step.len + 2;
    }
    var req: shell.Slice = .{
        .tenant = "tenant",
        .workspace = "tree",
        .job = "job-17",
        .pipe_bytes = 2,
        .polls = 1,
        .options = .{
            .source = "x=123; y=4567; printf '%s' \"$x$y\" | cat >> log; cat log | cat",
            .programs = &.{ "sh", "printf", "cat", "fs" },
            .fuel = 512,
            .memory = 8 << 20,
        },
    };
    if (n != 0) {
        if (n < 40 or n > input.len) return 0;
        const end = std.mem.readInt(u32, input[32..36], .little);
        if (end > n - 40) return 0;
        req.previous = .{ .digest = input[0..32].*, .bytes = input[40..][0..end] };
        if (input[36] == 1) req.receipt = .{
            .intent = req.previous.?.digest,
            .slot = input[37],
            .id = input[38],
            .reply = .{ .ok = input[40 + end .. n] },
        };
    }
    const step = shell.advance(allocator, req, output[40..]) catch |err| {
        if (err != error.Uncertain) return 0;
        output[0] = 4;
        return 1;
    };
    output[0..32].* = step.head.digest;
    const size: u32 = @intCast(step.head.bytes.len);
    std.mem.writeInt(u32, output[32..36], size, .little);
    @memset(output[36..40], 0);
    const data = if (step.intent) |intent| blk: {
        if (!std.mem.eql(u8, intent.file.path, "log")) return 0;
        output[36..40].* = .{ 1, @intCast(intent.slot), @intCast(intent.file.id), @backingInt(intent.file.kind) };
        break :blk intent.file.data;
    } else if (step.result) |result| blk: {
        if (result.status != 0 or result.stderr.len != 0) return 0;
        output[36] = 2;
        break :blk result.stdout;
    } else "";
    if (data.len > output.len - 40 - size) return 0;
    @memcpy(output[40 + size ..][0..data.len], data);
    return @intCast(40 + size + data.len);
}

pub const main = if (wasm) struct {
    fn start() void {}
}.start else native;

fn native(init: std.process.Init) !void {
    var reader = std.Io.File.stdin().readerStreaming(init.io, &.{});
    const n = try reader.interface.readSliceShort(&input);
    const len = advance(@intCast(n));
    if (len == 0) return error.Invalid;
    try std.Io.File.stdout().writeStreamingAll(init.io, output[0..len]);
}
