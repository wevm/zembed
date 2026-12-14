//! Host allocator for a single serial owner. Cache at most two 16 MiB blocks.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Self = @This();
const Block = struct { bytes: []u8, alignment: Alignment };
backing: Allocator,
cache: [2]?Block = @splat(null),
hits: u32 = 0,

pub fn allocator(self: *Self) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .free = free,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
    } };
}

pub fn deinit(self: *Self) void {
    for (self.cache) |slot| if (slot) |block| {
        self.backing.rawFree(block.bytes, block.alignment, @returnAddress());
    };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Self = @ptrCast(@alignCast(ctx));
    for (&self.cache) |*slot| if (slot.*) |block| {
        if (block.bytes.len != len or block.alignment != alignment) continue;
        slot.* = null;
        self.hits += 1;
        return block.bytes.ptr;
    };
    return self.backing.rawAlloc(len, alignment, ra);
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    if (buf.len >= 1 << 20 and buf.len <= 16 << 20) {
        for (&self.cache) |*slot| if (slot.* == null) {
            slot.* = .{ .bytes = buf, .alignment = alignment };
            return;
        };
    }
    self.backing.rawFree(buf, alignment, ra);
}
