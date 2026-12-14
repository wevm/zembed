//! Run LatticeDB's unmodified MemoryVfs without adding a dependency to the SDK build.
const std = @import("std");
const MemoryVfs = @import("lattice").MemoryVfs;
const workload = @import("workload.zig");

pub fn main(init: std.process.Init) !void {
    try workload.measure(init, Store, "lattice");
}

const Store = struct {
    memory: MemoryVfs,

    pub fn init(process: std.process.Init) !Store {
        return .{ .memory = MemoryVfs.init(process.gpa) };
    }

    pub fn deinit(self: *Store) void {
        self.memory.deinit();
    }

    pub fn read(self: *Store, at: u32, buf: []u8) !u32 {
        const file = try self.memory.openFile(workload.path, .{});
        defer file.close();
        return @intCast(try file.read(at, buf));
    }

    pub fn replace(self: *Store, data: []const u8) !void {
        // writeWholeFile frees every chunk. A writer can retain existing storage instead.
        const file = try self.memory.openFile(workload.path, .{ .write = true, .create = true });
        defer file.close();
        try file.write(0, data);
        if (try file.size() > data.len) try file.truncate(data.len);
    }

    pub fn append(self: *Store, data: []const u8) !void {
        const file = try self.memory.openFile(workload.path, .{ .write = true });
        defer file.close();
        // One writer. The VFS only offers positional writes.
        try file.write(try file.size(), data);
    }
};
