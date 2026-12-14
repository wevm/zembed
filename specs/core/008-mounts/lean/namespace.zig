//! Compare namespace admission with the finite product below, not worker outcomes.
//! Run from the root with the shared guard:
//! zig run --dep mount -Mroot=specs/core/008-mounts/lean/namespace.zig -Mmount=src/mount/root.zig
const std = @import("std");
const mount = @import("mount");

pub fn main() !void {
    const max = std.math.maxInt(u32);
    const cap = 16 << 20;
    const limits = [_]u32{ 0, 1, cap, cap + 1 };
    const revisions = [_]u32{ 0, 1, 2, max };
    const sizes = [_]u32{ 0, 1, max };
    var long: [4097]u8 = @splat('a');
    @memcpy(long[0..3], "/w/");
    const paths = [_]struct { []const u8, bool }{
        .{ "/w/a", true },
        .{ "/w/.dir/\xc3\xa9", true },
        .{ long[0..4096], true },
        .{ &long, false },
        .{ "/w", false },
        .{ "/w/", false },
        .{ "/ww/a", false },
        .{ "/w/a/", false },
        .{ "/w/a//b", false },
        .{ "/w/./a", false },
        .{ "/w/a/..", false },
        .{ "/w/a\x00b", false },
        .{ "/w/a\\b", false },
        .{ "/w/\xff", false },
    };

    var cases: u32 = 0;
    var accepted: u32 = 0;
    for ([_]u32{ 4, 5 }) |op| for (0..16) |mask| {
        const rights: u32 = @intCast(mask);
        for (revisions) |revision| for (sizes) |size| for (limits) |limit| {
            // Enumerate grant supersets independently of the guard's bit tests.
            const granted = if (op == 4)
                (rights == 7 or rights == 15) and revision > 0
            else
                (rights == 9 or rights == 11 or rights == 13 or rights == 15) and revision == 0;
            for (paths, 0..) |entry, index| {
                const path, const child = entry;
                const allowed = child or (op == 5 and std.mem.eql(u8, path, "/w"));
                const admit = granted and allowed and size == 0 and limit > 0 and limit <= cap;
                const status = mount.check(path, op, rights, size, limit, revision);
                if ((status == 0) != admit) {
                    std.debug.print("op={} mask={} rev={} size={} limit={} path={} status={}\n", .{
                        op, rights, revision, size, limit, index, status,
                    });
                    return error.AdmissionMismatch;
                }
                cases += 1;
                accepted += @intFromBool(admit);
            }
        };
    };
    std.debug.assert(cases == 2 * 16 * 4 * 3 * 4 * paths.len);
    std.debug.assert(accepted == (2 * 3 * 3 + 4 * 4) * 2);
    std.debug.print("Namespace admission: {} cases, {} accepted.\n", .{ cases, accepted });
}
