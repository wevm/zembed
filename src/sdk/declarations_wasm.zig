//! `declarations.zig` as a wasm32-freestanding module for the TypeScript host, built by
//! `zig build wasm-declarations` into `zembed-declarations.wasm`. It imports nothing.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Exports:
//!
//! - `zd_allocate(len) -> ptr` and `zd_free(ptr, len)`: memory for the document, where 0 means
//!   out of memory.
//! - `zd_write(ptr, len) -> (len << 32) | ptr`: `writeJson` of the document, in memory the host
//!   frees with `zd_free(ptr, len)`. It returns 0 when memory runs out and 1 for a document or
//!   schema that `writeJson` refuses. A declaration is never empty, so neither is an address.
const std = @import("std");
const declarations = @import("declarations.zig");
const assert = std.debug.assert;

const gpa = std.heap.wasm_allocator;

export fn zd_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zd_free(ptr: [*]u8, len: u32) void {
    assert(len > 0);
    gpa.free(ptr[0..len]);
}

export fn zd_write(ptr: [*]const u8, len: u32) u64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = declarations.writeJson(arena.allocator(), ptr[0..len]) catch |err|
        return switch (err) {
            error.OutOfMemory => 0,
            error.InvalidSchema => 1,
        };
    const out = gpa.dupe(u8, text) catch return 0;
    assert(out.len > 0);
    return @as(u64, out.len) << 32 | @intFromPtr(out.ptr);
}
