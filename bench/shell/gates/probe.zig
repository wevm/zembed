//! Isolate one private shell for each comparison. No host file descriptors reach the guest.
const std = @import("std");
const sdk = @import("sdk");
const M = sdk.Mount;
const Bytes = []const u8;
const max_bytes = 65536;

// A fresh single-owner worker retains the five files for the duration of one script.
const Worker = struct {
    backing: sdk.Os,
    gpa: std.mem.Allocator,
    revision: u32 = 1,
    calls: u32 = 0,
    const binding: M.Binding = .{
        .tenant = "bench",
        .provider = "local",
        .workspace = "stack",
        .incarnation = "one",
    };

    fn current(_: *anyopaque) M.Binding {
        return binding;
    }

    fn claim(_: *anyopaque, _: std.Io, actual: M.Binding, grants: M.Grants) M.Error!u32 {
        if (!actual.matches(binding) or !grants.read or !grants.write) return error.Denied;
        if (!grants.list or !grants.remove) return error.Denied;
        return 1;
    }

    fn less(_: void, a: Bytes, b: Bytes) bool {
        return std.mem.lessThan(u8, a, b);
    }

    fn list(self: *Worker, dir: Bytes, out: []u8) M.Error!M.Reply {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const files = self.backing.fs.glob(.{
            .arena = alloc,
            .path = dir,
            .pattern = "**/*",
        }) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.Limit => return error.Limit,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Invalid,
        };
        if (files.truncated) return error.Limit;

        // Sort after projection since a directory sorts before a sibling with a suffix.
        const names = try alloc.alloc(Bytes, files.paths.len);
        var n: u32 = 0;
        for (files.paths) |path| {
            std.debug.assert(std.mem.startsWith(u8, path, dir));
            std.debug.assert(path[dir.len] == '/');
            const name = std.mem.sliceTo(path[dir.len + 1 ..], '/');
            if (name[0] == '.') continue;
            if (std.mem.findAny(u8, name, "\r\n") != null) return error.Invalid;
            names[n] = name;
            n += 1;
        }
        std.sort.heap(Bytes, names[0..n], {}, less);
        var w = std.Io.Writer.fixed(out[0..@min(out.len, max_bytes)]);
        for (names[0..n], 0..) |name, i| {
            if (i != 0 and std.mem.eql(u8, names[i - 1], name)) continue;
            w.writeAll(name) catch return error.Limit;
            w.writeByte('\n') catch return error.Limit;
        }
        return .{ .bytes = w.buffered(), .revision = self.revision };
    }

    fn execute(ctx: *anyopaque, _: std.Io, epoch: u32, req: M.Request, out: []u8) M.Error!M.Reply {
        const self: *Worker = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (epoch != 1) return error.Invalid;
        if (!std.mem.startsWith(u8, req.path, "/w/") and
            !(req.op == .list and std.mem.eql(u8, req.path, "/w"))) return error.Invalid;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/work{s}", .{req.path[2..]}) catch return error.Limit;
        const fs = self.backing.fs;
        switch (req.op) {
            .read => {},
            .list => return self.list(path, out),
            .remove => {
                if (req.expected_revision != self.revision) return error.Fenced;
                fs.rm(.{ .path = path }) catch |err| switch (err) {
                    error.NotFound => return error.NotFound,
                    else => return error.Invalid,
                };
                self.revision += 1;
                return .{ .bytes = out[0..0], .revision = self.revision };
            },
            .append => {
                const result = fs.appendFile(.{
                    .path = path,
                    .data = req.bytes,
                }) catch return error.Invalid;
                if (result != .committed) return error.Invalid;
                self.revision += 1;
            },
            .create, .replace => {
                if (req.op == .replace and req.expected_revision != self.revision)
                    return error.Fenced;
                const result = fs.writeFile(.{
                    .mode = if (req.op == .create) .create else .replace,
                    .path = path,
                    .data = req.bytes,
                }) catch return error.Invalid;
                if (result != .committed) return error.Conflict;
                self.revision += 1;
            },
        }
        const data = fs.readFile(.{ .path = path, .buffer = out }) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            else => return error.Invalid,
        };
        return .{ .bytes = data, .revision = self.revision };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "-c")) return 2;
    var fields = std.mem.splitScalar(u8, args[2], 31);
    const first = fields.first();
    const live = std.mem.eql(u8, first, "mounted");
    const source = if (live) fields.next() orelse return error.Invalid else first;
    var seeds: [5]sdk.Os.Seed = undefined;
    var n: u32 = 0;
    while (fields.next()) |path| {
        if (n >= seeds.len) return error.Invalid;
        seeds[n] = .{ .path = path, .data = fields.next() orelse return error.Invalid };
        n += 1;
    }
    var worker: Worker = undefined;
    if (live) worker = .{
        .gpa = init.gpa,
        .backing = try sdk.Os.createLite(init.gpa, init.io, .{
            .programs = &.{sdk.fs()},
            .files = seeds[0..n],
        }),
    };
    defer if (live) worker.backing.deinit();
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.sh(), sdk.fs(), sdk.python() },
        .files = if (live) &.{} else seeds[0..n],
        .mount = if (live) .{
            .binding = Worker.binding,
            .grants = .{
                .read = true,
                .write = true,
                .list = true,
                .remove = true,
                .max_bytes = max_bytes,
            },
            .worker = .{
                .context = &worker,
                .supports_create = true,
                .binding = Worker.current,
                .claim = Worker.claim,
                .execute = Worker.execute,
            },
        } else null,
    });
    defer os.deinit();
    const out = std.Io.File.stdout();
    if (n != 0) {
        var check = try os.sh.inspect(.{ .source = source });
        defer check.deinit();
        try out.writeStreamingAll(init.io, if (check.supported) "workspace\x1f" else "unsupported\x1f");
    }
    var result = os.sh.exec(.{ .source = source }) catch |err| {
        if (n != 0) try snapshot(init.io, os, if (live) &worker else null);
        try std.Io.File.stderr().writeStreamingAll(init.io, @errorName(err));
        return 2;
    };
    defer result.deinit();
    if (n != 0) try snapshot(init.io, os, if (live) &worker else null);
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(init.io, result.stderr);
    return result.exit_code;
}

fn snapshot(io: std.Io, local: sdk.Os, worker: ?*Worker) !void {
    var buf: [4096]u8 = undefined;
    if (worker) |w| {
        const count = try std.fmt.bufPrint(&buf, "{d}\x1f", .{w.calls});
        try std.Io.File.stdout().writeStreamingAll(io, count);
    }
    const os = if (worker) |w| w.backing else local;
    for ([_][]const u8{ ".keep", "a.txt", "b.txt", "d/c.txt", "d/e/f.txt" }) |path| {
        const data = os.fs.readFile(.{ .path = path, .buffer = &buf }) catch |err| switch (err) {
            error.NotFound => "\x1e",
            else => return err,
        };
        try std.Io.File.stdout().writeStreamingAll(io, data);
        try std.Io.File.stdout().writeStreamingAll(io, "\x1f");
    }
}
