//! One memory worker for native and wasm. Only the guarded build links the mount check.
const std = @import("std");
const mount = @import("mount");
const assert = std.debug.assert;

const Session = struct {
    path: [6]u8,
    input: [64]u8,
    file: [64]u8 = undefined,
    output: [64]u8 = undefined,
    len: u32 = 0,
    revision: u32 = 1,
    rights: u32 = 3,

    noinline fn operate(s: *Session, op: u32) bool {
        assert(op <= 2);
        assert(s.len <= s.file.len);
        if (!@hasDecl(mount, "direct")) {
            const size: u32 = if (op == 0) 0 else 32;
            const revision = if (op == 2) s.revision else 0;
            if (mount.check(&s.path, op, s.rights, size, s.file.len, revision) != 0) return false;
        }
        switch (op) {
            2 => {
                @memcpy(s.file[0..32], s.input[0..32]);
                s.len = 32;
            },
            1 => {
                @memcpy(s.file[s.len..][0..32], s.input[32..]);
                s.len += 32;
            },
            0 => {},
            else => unreachable,
        }
        if (op != 0) s.revision += 1;
        @memcpy(s.output[0..s.len], s.file[0..s.len]);
        return std.mem.eql(u8, s.output[0..s.len], s.input[0..s.len]);
    }
};

var slots: [50]Session = undefined;

pub export fn prepare(count: u32) void {
    assert(count > 0);
    assert(count <= slots.len);
    for (slots[0..count], 0..) |*s, i| {
        const id: u8 = @intCast(i);
        s.* = .{ .path = "/w/f00".*, .input = undefined };
        s.path[4] += id / 10;
        s.path[5] += id % 10;
        for (&s.input, 0..) |*byte, j| byte.* = id + @as(u8, @intCast(j));
    }
}

pub export fn run(count: u32, rounds: u32) u32 {
    assert(count <= slots.len);
    assert(rounds > 0);
    var sum: u32 = 0;
    for (0..rounds) |_| {
        for (slots[0..count]) |*s| {
            if (!s.operate(2) or !s.operate(1) or !s.operate(0)) return 0;
            if (s.len != 64) return 0;
            sum += s.output[63];
        }
    }
    return sum;
}
