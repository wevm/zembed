//! One stateless planning call per hop. The host lends nonoverlapping buffers to the bridge.
const std = @import("std");
const net = @import("root.zig");
const wasm = @import("builtin").cpu.arch.isWasm();
const heap = if (wasm) std.heap.wasm_allocator else std.heap.smp_allocator;
const bound = 4 << 20;

export fn znet_alloc(len: u32) ?[*]u8 {
    if (len == 0 or len > bound) return null;
    return (heap.alloc(u8, len) catch return null).ptr;
}

export fn znet_free(ptr: [*]u8, len: u32) void {
    heap.free(ptr[0..len]);
}

const Input = struct {
    hosts: net.Names,
    methods: net.Names,
    request: ?net.Request = null,
    argv: ?net.Names = null,
    stdin: []const u8 = "",
    maxRequestBytes: u32,
    maxResponseBytes: u32,
    maxRedirects: u32,
    previous: []const net.Hop,
};

fn decode(gpa: std.mem.Allocator, hex: []const u8) ![]const u8 {
    if (hex.len > 2 << 20) return error.Limit;
    if (hex.len % 2 != 0) return error.Invalid;
    const digits = comptime blk: {
        @setEvalBranchQuota(3000);
        var table: [256]u8 = undefined;
        for (&table, 0..) |*value, c| value.* = std.fmt.charToDigit(@intCast(c), 16) catch 255;
        break :blk table;
    };
    const body = try gpa.alloc(u8, hex.len / 2);
    for (body, 0..) |*byte, i| {
        const high = digits[hex[2 * i]];
        const low = digits[hex[2 * i + 1]];
        if (high | low > 15) return error.Invalid;
        byte.* = high << 4 | low;
    }
    return body;
}

fn plan(gpa: std.mem.Allocator, bytes: []const u8, out: *std.Io.Writer) !void {
    const input = try std.json.parseFromSliceLeaky(Input, gpa, bytes, .{});
    if (input.previous.len > 10) return error.Redirect;
    if ((input.request == null) == (input.argv == null)) return error.Invalid;
    var exchange: net.Exchange = .{
        .hosts = input.hosts,
        .methods = input.methods,
        .request = input.request orelse
            try net.command(gpa, input.argv.?, try decode(gpa, input.stdin)),
        .remaining = .{
            .request = input.maxRequestBytes,
            .response = input.maxResponseBytes,
            .redirects = input.maxRedirects,
        },
    };
    if (input.request) |r| exchange.request.body = try decode(gpa, r.body);
    try exchange.admit();
    for (input.previous) |hop| try exchange.redirect(gpa, hop);
    try exchange.write(out);
}

export fn znet_plan(input: [*]const u8, len: u32, output: [*]u8, cap: u32) u32 {
    if (len > bound) return 0;
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    var out = std.Io.Writer.fixed(output[0..cap]);
    plan(arena.allocator(), input[0..len], &out) catch |err| {
        const code: []const u8 = switch (err) {
            error.Denied => "denied",
            error.Unsupported => "unsupported",
            error.Limit => "limit",
            error.Redirect => "redirect",
            error.OutOfMemory, error.WriteFailed => return 0,
            else => "invalid",
        };
        return @intCast((std.fmt.bufPrint(output[0..cap], "{{\"error\":\"{s}\"}}", .{code}) catch
            return 0).len);
    };
    return @intCast(out.buffered().len);
}
