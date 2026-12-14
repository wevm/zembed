//! SH-009. The outer job authenticates this body and grants shell bit 8. A body
//! holds one literal producer and an optional stdin cat. No file or error channel.
const std = @import("std");
const grammar = @import("parse.zig");
const kernel = @import("kernel");
const runtime = @import("execute.zig");
const portable = @import("portable.zig");
const pipe = @import("pipeline.zig");
const frames = @import("frames.zig");
const utils = @import("utils");
const allocator = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;
const Bytes = []const u8;
const capacity = 12288;
const memory = 8 << 20;
const limit = 128;
const names = &.{ "printf", "echo", "cat" };
pub const Step = struct { len: u32, exited: bool };

const Body = struct {
    source: Bytes,
    payload: Bytes = "",
    steps: u32 = 0,
    exited: bool = false,

    fn decode(bytes: Bytes) !Body {
        if (bytes.len < 32 or bytes.len > capacity) return error.InvalidHead;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[32..], &digest, .{});
        if (!std.mem.eql(u8, &digest, bytes[0..32])) return error.InvalidHead;
        var r: frames.Decoder = .{ .r = .fixed(bytes[32..]) };
        if (!std.mem.eql(u8, try r.span(4), "ZSL1")) return error.InvalidHead;
        const steps = try r.number(limit);
        const exited = try r.number(1) != 0;
        const source = try r.span(4096);
        const payload = r.r.buffered();
        if (source.len == 0 or (steps == 0 and (exited or payload.len != 0))) return error.InvalidHead;
        return .{ .source = source, .payload = payload, .steps = steps, .exited = exited };
    }
};

fn parse(gpa: std.mem.Allocator, source: Bytes) ![]const grammar.Command {
    if (source.len > 4096) return error.Limit;
    const commands = try grammar.parse(gpa, source);
    if (commands.len == 0 or commands.len > 2) return error.Unsupported;
    for (commands, 0..) |cmd, i| {
        if (cmd.function != null or cmd.unsupported != null or cmd.nested.len != 0 or
            cmd.redirects.len != 0 or cmd.words.len == 0) return error.Unsupported;
        if ((cmd.next == .pipe) != (i + 1 < commands.len)) return error.Unsupported;
        for (cmd.words) |word| if (word.dynamic or word.unsupported) return error.Unsupported;
        const name = cmd.words[0].text;
        if (!runtime.contains(names, name)) return error.Unsupported;
        if (std.mem.eql(u8, name, "cat")) {
            if (cmd.words.len != 1) return error.Denied;
        } else if (i != 0) return error.Unsupported;
        // One format pass bounds produced bytes by source length plus a newline.
        if (std.mem.eql(u8, name, "printf") and cmd.words.len > 3) return error.Unsupported;
        const args = try gpa.alloc(Bytes, cmd.words.len - 1);
        for (args, cmd.words[1..]) |*arg, word| arg.* = word.text;
        if (!utils.supportsOptions(name, args)) return error.Unsupported;
    }
    return commands;
}

fn restore(old: Body, im: *kernel.Image, host: *pipe.Host) !void {
    var r: frames.Decoder = .{ .r = .fixed(old.payload) };
    try r.load(im, host);
    if (im.fuel != old.steps or r.r.bufferedLen() != 0) return error.InvalidHead;
    for (host.processes, 1..) |*stage, slot| {
        const p = &im.processes[slot];
        if (p.response != null or p.phase == .file or stage.count != 0) return error.InvalidHead;
        if (stage.diagnostic or p.broken or (p.phase == .reading and stage.result != null))
            return error.InvalidHead;
        if (stage.result) |result| {
            if (result.status != 0 or result.stderr.len != 0) return error.InvalidHead;
        }
        if (p.phase == .writing and (p.last or !stage.writing or
            p.pending_bytes.len > stage.result.?.stdout.len)) return error.InvalidHead;
    }
}

// A null destination validates a cut without driving a child. The first charged
// poll launches the root. Later calls rebuild only its topology before loading.
fn drive(old: Body, dest: ?[]u8, initial: bool) !Step {
    const ptr = allocator.rawAlloc(memory, .@"8", @returnAddress()) orelse return error.OutOfMemory;
    defer allocator.rawFree(ptr[0..memory], .@"8", @returnAddress());
    var arena = std.heap.FixedBufferAllocator.init(ptr[0..memory]);
    const gpa = arena.allocator();
    const commands = try parse(gpa, old.source);
    if (old.exited and old.payload.len > 4096) return error.InvalidHead;
    const steps = old.steps + @as(u32, @intFromBool(!initial and dest != null));
    if (steps > limit) return error.Limit;
    var w: frames.Encoder = .{ .w = .fixed(if (dest) |buf| buf[32..] else &.{}) };
    if (dest != null) {
        _ = try w.span("ZSL1");
        try w.number(steps);
        try w.number(0);
        _ = try w.span(old.source);
    }
    var exited = old.exited;
    if (!initial and !old.exited and (dest != null or old.steps != 0)) {
        var state: runtime.State = .{
            .gpa = gpa,
            .options = .{ .source = old.source, .memory = memory, .fuel = limit, .programs = names },
            .fuel = limit + commands.len,
            .out = .fixed(&.{}),
            .err = .fixed(&.{}),
            .stdout = &.{},
            .stderr = &.{},
            .scratch = &.{},
        };
        var host: pipe.Host = undefined;
        const job = try portable.launch(&state, &host, commands, 256);
        defer job.deinit();
        const im = &job.image;
        if (old.steps != 0) {
            try restore(old, im, &host);
            if (dest != null and !job.step()) return error.Limit;
        }
        if (host.failure != null or host.pending != null or im.status != null or im.stderr.len != 0 or im.processes[0].code != 0 or
            im.truncated or im.stdout.len > 4096 or im.fuel != steps) return error.InvalidHead;
        exited = im.processes[0].phase == .ready;
        if (dest != null and exited) {
            try w.w.writeAll(im.stdout.bytes[0..im.stdout.len]);
        } else if (dest != null) {
            // Captured bytes already live in stdout or the pipe. Keeping the acknowledged
            // prefix in the stage as well would overflow a 12 KiB body at maximum input.
            for (host.processes, 1..) |*stage, slot| {
                const p = &im.processes[slot];
                if (p.phase != .ready or !stage.writing) continue;
                const result = &stage.result.?;
                result.stdout = result.stdout[p.count..];
                stage.writing = false;
                p.count = 0;
            }
            try w.save(im, &host);
        }
    }
    if (dest) |buf| {
        const len: u32 = @intCast(32 + w.w.end);
        std.mem.writeInt(u32, buf[44..48], @intFromBool(exited), .little);
        std.crypto.hash.sha2.Sha256.hash(buf[32..len], buf[0..32], .{});
        return .{ .len = len, .exited = exited };
    }
    return .{ .len = 0, .exited = exited };
}

/// Admit without a poll. Source may alias the destination.
pub fn start(body: []u8, source: Bytes) ?u32 {
    var scratch: [capacity]u8 = undefined;
    const step = drive(.{ .source = source }, &scratch, true) catch return null;
    if (step.len > body.len) return null;
    @memcpy(body[0..step.len], scratch[0..step.len]);
    return step.len;
}

/// Commit one poll in place only after the entire next body fits.
pub fn advance(body: []u8, len: u32) ?Step {
    if (len > body.len) return null;
    const old = Body.decode(body[0..len]) catch return null;
    if (old.exited) return null;
    var scratch: [capacity]u8 = undefined;
    const step = drive(old, &scratch, false) catch return null;
    if (step.len > body.len) return null;
    @memcpy(body[0..step.len], scratch[0..step.len]);
    return step;
}

/// The caller authenticates the outer head and supplies its cumulative charge.
pub fn valid(body: Bytes, charge: u32, exited: bool) bool {
    const old = Body.decode(body) catch return false;
    if (old.steps > charge or old.exited != exited) return false;
    _ = drive(old, null, false) catch return false;
    return true;
}

/// Terminal stdout borrows the caller's body until reuse.
pub fn output(body: Bytes) ?Bytes {
    const old = Body.decode(body) catch return null;
    return if (old.exited) old.payload else null;
}
