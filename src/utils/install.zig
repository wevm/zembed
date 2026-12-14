//! Install one new file through a dedicated host. A plain write cannot confirm permissions.
const std = @import("std");
const kernel = @import("kernel");
const Bytes = []const u8;

/// Only leaf names in a host-selected directory. Exclude kernel scratch paths and aliases.
pub fn mode(args: []const Bytes) ?u9 {
    if (args.len != 2 and args.len != 4) return null;
    const paths = args[args.len - 2 ..];
    for (paths) |path| {
        if (path.len == 0 or path.len > 255 or path[0] == '-') return null;
        if (std.mem.findAny(u8, path, "/\\\x00") != null) return null;
        if (std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..")) return null;
    }
    if (std.mem.eql(u8, paths[0], paths[1])) return null;
    if (args.len == 2) return 0o755;
    if (!std.mem.eql(u8, args[0], "-m")) return null;
    const text = args[1];
    if (text.len == 0 or text.len > 4 or std.mem.findNone(u8, text, "01234567") != null) return null;
    return std.fmt.parseInt(u9, text, 8) catch null;
}

pub fn admit(name: Bytes, args: []const Bytes) bool {
    return std.mem.eql(u8, name, "install") and mode(args) != null;
}

/// Register only on a dedicated nonportable driver. It must check both paths before starting,
/// apply the requested mode, and acknowledge the observed permission bits as little-endian u16.
pub fn poll(ctx: *kernel.Context) kernel.Action {
    if (ctx.slot != 0 or ctx.host == null or !admit(ctx.name, ctx.args)) return .fail;
    const paths = ctx.args[ctx.args.len - 2 ..];
    if (ctx.initial) {
        ctx.state[0] = 1;
        return .{ .file = .{ .id = 1, .kind = .read, .path = paths[0] } };
    }
    const bytes = switch (ctx.reply orelse return .fail) {
        .ok => |data| data,
        .missing => return .{ .exit = 1 },
        .uncertain, .denied => return .fail,
    };
    if (ctx.state[0] == 1) {
        ctx.state[0] = 2;
        return .{ .file = .{ .id = 2, .kind = .write, .path = paths[1], .data = bytes } };
    }
    if (ctx.state[0] != 2 or bytes.len != 2) return .fail;
    if (std.mem.readInt(u16, bytes[0..2], .little) != mode(ctx.args).?) return .fail;
    return .{ .exit = 0 };
}
