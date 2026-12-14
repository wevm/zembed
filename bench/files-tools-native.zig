//! Compare fresh native owners and 64 KiB positional reads on Linux. One process per sample.
const std = @import("std");
const sdk = @import("sdk");
const Io = std.Io;
const names = [_][]const u8{
    "cell/cell.zig", "cell/cellrun.zig", "cell/main.zig", "cell/prelude.js", "cell/wasm.zig",
    "loop.zig",      "regexp.zig",       "run.zig",       "vm.zig",
};
const Corpus = [names.len]sdk.Os.Seed;
const length = 65536;
const Owner = union(enum) {
    zembed: sdk.Os,
    memory: [names.len][]u8,
    linux: Io.Dir,

    fn create(
        init: std.process.Init,
        kind: std.meta.Tag(Owner),
        files: *const Corpus,
        dir: []const u8,
    ) !Owner {
        switch (kind) {
            .zembed => return .{ .zembed = try sdk.Os.createLite(init.gpa, init.io, .{
                .programs = &.{sdk.fs()},
                .files = files,
            }) },
            .memory => {
                var copy: [names.len][]u8 = undefined;
                for (files, &copy) |file, *dest| dest.* = try init.gpa.dupe(u8, file.data);
                return .{ .memory = copy };
            },
            .linux => {
                try Io.Dir.cwd().createDir(init.io, dir, .default_dir);
                const root = try Io.Dir.cwd().openDir(init.io, dir, .{});
                try root.createDir(init.io, "cell", .default_dir);
                for (files, names) |file, name| {
                    try root.writeFile(init.io, .{ .sub_path = name, .data = file.data });
                }
                return .{ .linux = root };
            },
        }
    }

    fn close(self: *Owner, init: std.process.Init) void {
        switch (self.*) {
            .zembed => |*os| os.deinit(),
            .linux => |dir| dir.close(init.io),
            .memory => |data| for (data) |item| init.gpa.free(item),
        }
    }

    fn reads(self: *Owner, io: Io, source: []const u8, count: u32, warm: bool, into: bool) !void {
        std.debug.assert(source.len > length);
        std.debug.assert(count > 0);
        const handle = if (self.* == .zembed)
            try self.zembed.fs.open(.{ .path = "/work/src/run.zig" })
        else
            null;
        const fd = if (self.* == .linux) try self.linux.openFile(io, "run.zig", .{}) else null;
        defer if (fd) |file| file.close(io);
        var buf: [length]u8 align(64) = undefined;
        for (0..count) |i| {
            const at = (7919 * i) % (source.len - length + 1);
            const expected = source[at..][0..length];
            switch (self.*) {
                .memory => |*data| @memcpy(&buf, data[7][at..][0..length]),
                .linux => if (try fd.?.readPositionalAll(io, &buf, at) != length)
                    return error.Short,
                .zembed => {
                    const size = if (into)
                        try handle.?.readInto(.{ .buffer = &buf, .offset = at })
                    else
                        (try handle.?.read(.{ .buffer = &buf, .offset = at })).len;
                    if (size != length) return error.Short;
                },
            }
            std.mem.doNotOptimizeAway(&buf);
            if (buf[0] != expected[0] or buf[length - 1] != expected[length - 1])
                return error.BadRead;
            if (warm and !std.mem.eql(u8, &buf, expected)) return error.BadRead;
        }
        if (handle) |file| try file.close();
    }
};

fn rss(io: Io) !u64 {
    var buf: [4096]u8 = undefined;
    const data = try Io.Dir.cwd().readFile(io, "/proc/self/smaps_rollup", &buf);
    var fields = std.mem.tokenizeAny(u8, data, " \n");
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field, "Rss:"))
            return 1024 * try std.fmt.parseInt(u64, fields.next().?, 10);
    }
    return error.NoRss;
}

const Clock = struct {
    wall: i128,
    cpu: i128,

    fn now(io: Io) Clock {
        return .{
            .wall = Io.Timestamp.now(io, .awake).nanoseconds,
            .cpu = Io.Timestamp.now(io, .cpu_process).nanoseconds,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) return error.Arguments;
    const kind = std.meta.stringToEnum(std.meta.Tag(Owner), args[1]) orelse return error.Backend;
    const n = try std.fmt.parseInt(u32, args[2], 10);
    if (n != 1 and n != 10 and n != 50) return error.Fleet;
    var files: Corpus = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (names, &files) |name, *file| {
        const path = try arena.print("src/{s}", .{name});
        file.* = .{
            .path = try arena.print("/work/{s}", .{path}),
            .data = try Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 20)),
        };
        hash.update(file.path);
        hash.update(file.data);
    }
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    const expected = "47da245a46e19e1212c7c2572c2b3919683de7bd36754f126105de73e2b1ab00";
    if (!std.mem.eql(u8, &digest, expected)) return error.Corpus;
    // Probe slab boundaries without changing the offset schedule or the virtual paths.
    const into = args.len == 4 and std.mem.eql(u8, args[3], "into");
    if (args.len == 4 and !into) {
        const pages = try std.fmt.parseInt(u32, args[3], 10);
        if (pages < 25 or pages > 2048) return error.Pages;
        const data = try arena.alloc(u8, pages * 4096);
        const source = files[7].data;
        for (data, 0..) |*byte, i| byte.* = source[i % source.len];
        for (&files) |*file| file.data = "";
        files[7].data = data;
    }
    var nonce: u64 = undefined;
    init.io.random(std.mem.asBytes(&nonce));
    const root = try arena.print("bench/files-tools-{x}", .{nonce});
    if (kind == .linux) try Io.Dir.cwd().createDir(init.io, root, .default_dir);
    defer if (kind == .linux) Io.Dir.cwd().deleteTree(init.io, root) catch unreachable;
    const fleet = try arena.alloc(Owner, n);
    const dirs = try arena.alloc([]const u8, n);
    for (dirs, 0..) |*dir, i| dir.* = try arena.print("{s}/{d}", .{ root, i });
    const base = try rss(init.io);
    const start = Clock.now(init.io);
    for (fleet, dirs) |*owner, dir| owner.* = try Owner.create(init, kind, &files, dir);
    const seeded = Clock.now(init.io);
    defer for (fleet) |*owner| owner.close(init);
    const live = try rss(init.io);
    for (fleet) |*owner| try owner.reads(init.io, files[7].data, 500 / n, true, into);
    const warm = Clock.now(init.io);
    for (fleet) |*owner| try owner.reads(init.io, files[7].data, 500 / n, false, into);
    const end = Clock.now(init.io);
    var buf: [512]u8 = undefined;
    const row = try std.fmt.bufPrint(&buf, "{s},{d},{d},{d},{d},{d},{d},{d},{d}\n", .{
        args[1],
        n,
        seeded.wall - start.wall,
        seeded.cpu - start.cpu,
        end.wall - warm.wall,
        end.cpu - warm.cpu,
        base,
        live,
        try rss(init.io),
    });
    try Io.File.stdout().writeStreamingAll(init.io, row);
}
