//! Independent checkpoint for a prefix copy. Only the benchmark host writes these records.
//! Each head keeps the copied prefix and the unconsumed suffix in one contiguous array.
const std = @import("std");
const assert = std.debug.assert;
// Match the pipeline's twelve durable quanta for a 4096-byte input.
const chunks = 12;
var scratch: [18 << 10]u8 = undefined;

export fn recovery_buffer() [*]u8 {
    return &scratch;
}

export fn recovery_run(buf: [*]u8, op: u32, len: u32, n: u32, _: u32, _: u32) u32 {
    if (len > 4098 or n > 4096) return 1;
    if (op == 0) {
        if (len != 0 or n != 0) return 1;
        @memset(buf[4..6], 0);
        std.mem.writeInt(u32, buf[0..4], 2, .little);
        return 0;
    }
    if (len < 2) return 1;
    const state = buf[128];
    const passes = buf[129];
    if (passes > chunks) return 1;
    const payload = buf[130..][0 .. len - 2];
    if (op == 6) {
        if (state != 1 and state != 4) return 1;
        const done = state == 4;
        const size = (len - 2) * passes / chunks;
        std.mem.writeInt(u32, buf[0..4], 5 + size, .little);
        buf[4] = @intFromBool(done);
        std.mem.writeInt(u32, buf[5..9], passes, .little);
        @memmove(buf[9..][0..size], payload[0..size]);
        return 0;
    }
    const next: u8 = switch (op) {
        9 => if (state == 0 and len == 2) 1 else return 1,
        2 => if (state == 1) 2 else return 1,
        3 => if (state != 2) return 1 else if (passes == chunks - 1) 4 else 1,
        4 => if (state == 1) 3 else return 1,
        5 => if (state == 3) 1 else return 1,
        else => return 1,
    };
    assert(next > 0);
    assert(next <= 4);
    buf[4] = next;
    buf[5] = passes + @as(u8, @intFromBool(op == 3));
    const size = if (op == 9) n else len - 2;
    @memmove(buf[6..][0..size], buf[130..][0..size]);
    std.mem.writeInt(u32, buf[0..4], size + 2, .little);
    return 0;
}
