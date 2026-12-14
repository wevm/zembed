//! Rust borrows the path directly. Only standalone Wasm needs a transfer slab.
const mount = @import("mount");

comptime {
    if (@import("root") == @This()) @export(&input, .{ .name = "zfs_mount_input" });
}

var slab: [65536]u8 = undefined;

fn input() callconv(.c) [*]u8 {
    return &slab;
}

export fn zfs_mount_check(
    path: [*]const u8,
    len: u32,
    op: u32,
    rights: u32,
    size: u32,
    limit: u32,
    revision: u32,
) u32 {
    return mount.check(path[0..len], op, rights, size, limit, revision);
}

export fn zfs_mount_reply(op: u32, bytes: [*]const u8, len: u32) u32 {
    if (len > slab.len) return 3;
    return mount.reply(op, bytes[0..len]);
}
