//! Pack the active data segments of the linked Wasm reactor in place. Its start
//! function restores the original addresses before the host can call an export.
const std = @import("std");
const lz = @import("js").lz;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const base = try std.fmt.parseInt(u32, args[1], 10);
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(init.io, args[2], arena, .limited(64 << 20));
    var r = Reader.fixed(bytes);
    var out = Writer.Allocating.init(arena);
    const w = &out.writer;
    try w.writeAll(try r.take(8));
    var started = false;
    var restored = false;
    while (r.seek < bytes.len) {
        const id = try r.takeByte();
        const body = try r.take(try r.takeLeb128(u32));
        var section = Reader.fixed(body);
        var buf = Writer.Allocating.init(arena);
        switch (id) {
            7 => {
                const index = try exports(&section, &buf.writer);
                try emit(w, id, buf.written());
                var start: Writer.Allocating = .init(arena);
                try start.writer.writeUleb128(index);
                try emit(w, 8, start.written());
                started = true;
            },
            // No prior start function in the linked reactor.
            8 => return error.UnsupportedModule,
            // Bulk memory declares the data count, which becomes the two packed segments.
            12 => {
                if (try section.takeLeb128(u32) == 0) return error.UnsupportedModule;
                try emit(w, id, &.{2});
            },
            11 => {
                try pack(arena, base, &section, &buf.writer);
                try emit(w, id, buf.written());
                restored = true;
            },
            else => try emit(w, id, body),
        }
    }
    if (!started or !restored) return error.UnsupportedModule;
    assert(r.seek == bytes.len);
    assert(out.written().len < bytes.len);
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = out.written() });
}

fn emit(w: *Writer, id: u8, body: []const u8) !void {
    try w.writeByte(id);
    try w.writeUleb128(body.len);
    try w.writeAll(body);
}

fn exports(r: *Reader, w: *Writer) !u32 {
    const count = try r.takeLeb128(u32);
    try w.writeUleb128(count - 1);
    var start: ?u32 = null;
    for (0..count) |_| {
        const pos = r.seek;
        const name = try r.take(try r.takeLeb128(u32));
        const kind = try r.takeByte();
        const index = try r.takeLeb128(u32);
        if (std.mem.eql(u8, name, "zcc_unpack")) {
            assert(kind == 0);
            assert(start == null);
            start = index;
        } else try w.writeAll(r.buffer[pos..r.seek]);
    }
    return start orelse error.MissingStart;
}

fn pack(arena: std.mem.Allocator, base: u32, r: *Reader, w: *Writer) !void {
    var memory = Writer.Allocating.init(arena);
    const count = try r.takeLeb128(u32);
    for (0..count) |_| {
        if (try r.takeByte() != 0 or try r.takeByte() != 0x41) return error.UnsupportedSegment;
        const address: u32 = @intCast(try r.takeLeb128(i32));
        if (try r.takeByte() != 0x0b) return error.UnsupportedSegment;
        if (address < base + memory.written().len or address - base > 64 << 20)
            return error.UnsupportedSegment;
        try memory.writer.splatByteAll(0, address - base - memory.written().len);
        try memory.writer.writeAll(try r.take(try r.takeLeb128(u32)));
    }
    const original = memory.written();
    var stream = Writer.Allocating.init(arena);
    try lz.compressImage(arena, original, &stream.writer);
    const p = try lz.prefix(stream.written());
    if (p.gap < 8) return error.NoSavings;
    const image = try arena.dupe(u8, original);
    std.mem.writeInt(u32, image[0..4], p.gap, .little);
    std.mem.writeInt(u32, image[4..8], p.end, .little);
    @memset(image[8..p.gap], 0);
    @memcpy(image[p.gap..p.end], stream.written()[0 .. p.end - p.gap]);
    try w.writeByte(2);
    try segment(w, base, image[0..8]);
    try segment(w, base + p.gap, image[p.gap..]);
    lz.unpack(image.ptr);
    if (!std.mem.eql(u8, image, original)) return error.DataMismatch;
    assert(p.end <= image.len);
    assert(p.end > p.gap);
}

fn segment(w: *Writer, address: u32, bytes: []const u8) !void {
    try w.writeAll(&.{ 0, 0x41 });
    try w.writeSleb128(@as(i32, @intCast(address)));
    try w.writeByte(0x0b);
    try w.writeUleb128(bytes.len);
    try w.writeAll(bytes);
}
