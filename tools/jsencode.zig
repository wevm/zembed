//! Codes the realm image a Wasm cell restores from the stored image that `jsimage` records, with
//! `js.encodeStoredImage`. The build runs it as a ReleaseSafe host tool beside the Debug
//! `jsimage`, since the suffix-cost search of `realm.encode` takes half a minute in Debug, and
//! native cells link only the stored image.
//!
//! jsencode STORED OUT
const std = @import("std");
const js = @import("js");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: jsencode STORED OUT\n", .{});
        std.process.exit(2);
    }
    const stored = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .unlimited);
    defer gpa.free(stored);
    if (stored.len < js.stored_heap_offset) return error.BadImage;
    const heap = stored[js.stored_heap_offset..];
    const scratch = try gpa.alloc(u8, heap.len);
    defer gpa.free(scratch);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try js.encodeStoredImage(init.arena.allocator(), stored, &out.writer, scratch);
    assert(out.written().len > js.image_header);
    // A cell may thaw a native snapshot on wasm. Both must hash the same realm.
    const decoded = try js.realm.decode(gpa, out.written()[js.image_header..], scratch);
    defer gpa.free(decoded);
    if (!std.mem.eql(u8, decoded, heap)) return error.RealmMismatch;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = out.written() });
}
