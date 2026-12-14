//! Private transport for the Wasm cell's template. jsimage checks the decoded heap
//! byte for byte before embedding it. No snapshot or host input uses this format.
const std = @import("std");
const assert = std.debug.assert;
const heap = @import("heap.zig");
const bc = @import("bytecode.zig");
const lz = @import("lz.zig");
const Writer = std.Io.Writer;

const Kind = enum(u8) { string, symbol, object, code, instructions, lines, values, raw, other };
const Column = enum {
    kind,
    lengths,
    strings,
    objects,
    code,
    instructions,
    registers,
    lines,
    wide,
    tags,
    refs,
    raw,
    other,
};
const count = @typeInfo(Column).@"enum".field_names.len;
const blocks = .{ "code", "consts", "caps", "lines", "names" };

fn ptr(comptime T: type, bytes: []u8, i: u32) *align(1) T {
    return @ptrCast(bytes[i..][0..@sizeOf(T)]);
}

const effects = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]u8 = @splat(0);
    for (@typeInfo(bc.Op).@"enum".field_names) |name| {
        const op = @field(bc.Op, name);
        const e = bc.effect(op);
        table[@backingInt(op)] = e.push -% e.pop;
    }
    break :blk table;
};

const Group = struct {
    columns: [count]Writer.Allocating,

    fn col(g: *Group, c: Column) *Writer {
        return &g.columns[@backingInt(c)].writer;
    }

    fn append(g: *Group, k: Kind, h: heap.Header, x: []u8) !void {
        try g.col(.kind).writeByte(@backingInt(k));
        const n = h.len;
        switch (k) {
            .string, .symbol => {
                try g.col(.lengths).writeByte(@intCast(n));
                try g.col(.strings).writeAll(x[0..n]);
            },
            .object => try g.col(.objects).writeAll(x),
            .code => try g.col(.code).writeAll(x),
            .instructions => {
                try g.col(.lengths).writeInt(u16, @intCast(n), .little);
                try g.col(.instructions).writeAll(x[0..n]);
                var pos: u32 = 0;
                var expected: u8 = 0;
                while (pos < n) : (pos += bc.size(@fromBackingInt(x[pos]))) {
                    const depth = x[n + pos];
                    try g.col(.registers).writeByte(depth -% expected);
                    expected = depth +% effects[x[pos]];
                }
            },
            .lines => {
                try g.col(.lengths).writeByte(@intCast(n / 8));
                var i: u32 = 0;
                while (i < n) : (i += 4) {
                    const v = ptr(u32, x, i).*;
                    try g.col(.lines).writeByte(@intCast(@min(255, v)));
                    if (v >= 255) try g.col(.wide).writeInt(u32, v, .little);
                }
            },
            .values => {
                try g.col(.lengths).writeByte(@intCast(n / 8));
                var i: u32 = 0;
                while (i < x.len) : (i += 8) {
                    const v = ptr(u64, x, i).*;
                    if (v >> 48 == 0xfff9 and v & 0xfff0000f == 0) {
                        try g.col(.tags).writeByte(@truncate(v >> 32));
                        try g.col(.refs).writeInt(u16, @truncate(v >> 4), .little);
                    } else {
                        try g.col(.tags).writeByte(255);
                        try g.col(.wide).writeInt(u64, v, .little);
                    }
                }
            },
            .raw => {
                try g.col(.lengths).writeByte(h.flags);
                try g.col(.lengths).writeInt(u16, @intCast(x.len), .little);
                try g.col(.raw).writeAll(x);
            },
            .other => {
                try g.col(.other).writeAll(std.mem.asBytes(&h));
                try g.col(.other).writeAll(x);
            },
        }
    }

    fn flush(g: *Group, arena: std.mem.Allocator, w: *Writer, end: u32, limit: u32) !void {
        var raw = Writer.Allocating.init(arena);
        var offset: u32 = count * 4;
        for (&g.columns) |*c| {
            try raw.writer.writeInt(u32, offset, .little);
            offset += @intCast(c.written().len);
        }
        for (&g.columns, 0..) |*c, j| {
            const stride: u32 = if (j == @backingInt(Column.code)) 64 else 1;
            var i: u32 = 0;
            while (i < stride) : (i += 1) {
                var p = i;
                while (p < c.written().len) : (p += stride) try raw.writer.writeByte(c.written()[p]);
            }
            c.writer.end = 0;
        }
        if (offset > limit) return error.GroupTooLarge;
        var buf = Writer.Allocating.init(arena);
        // Large data tables contain long repeats. Avoid pricing every suffix of each run.
        if (raw.written().len > 1 << 20) {
            try lz.compress(arena, raw.written(), &buf.writer, 64);
        } else try lz.compressImage(arena, raw.written(), &buf.writer);
        try w.writeInt(u32, end, .little);
        try w.writeInt(u32, offset, .little);
        const bytes = buf.written();
        // Both the LZ input and its output must fit the first cell's mutable suffix.
        if (bytes.len <= limit - offset and try packPairs(arena, w, bytes)) return;
        try w.writeInt(u32, @intCast(bytes.len), .little);
        try w.writeAll(bytes);
    }
};

// Each mask describes eight pairs. A clear bit selects one byte from the stream
// as a dictionary index. A set bit takes both bytes literally.
const paired = 1 << 31;

fn frequent(freq: []const u32, a: u16, b: u16) bool {
    if (freq[a] != freq[b]) return freq[a] > freq[b];
    return a < b;
}

fn packPairs(arena: std.mem.Allocator, w: *Writer, bytes: []const u8) !bool {
    const groups = bytes.len / 16;
    if (groups * 8 <= 512 + groups) return false;
    const words = std.mem.bytesAsSlice(u16, bytes[0 .. groups * 16]);
    const freq = try arena.alloc(u32, 1 << 16);
    @memset(freq, 0);
    const keys = try arena.alloc(u16, freq.len);
    var used: u32 = 0;
    for (words) |word| {
        if (freq[word] == 0) {
            keys[used] = word;
            used += 1;
        }
        freq[word] += 1;
    }
    std.mem.sortUnstable(u16, keys[0..used], @as([]const u32, freq), frequent);
    const ranks = try arena.alloc(u16, freq.len);
    @memset(ranks, 256);
    var hits: u32 = 0;
    for (keys[0..@min(256, used)], 0..) |word, i| {
        hits += freq[word];
        ranks[word] = @intCast(i);
    }
    assert(hits <= words.len);
    // Pay for one additional pass only above a sixteenth in net savings.
    if (hits <= 513 + groups + bytes.len / 16) return false;
    assert(bytes.len < paired);
    try w.writeInt(u32, paired | @as(u32, @intCast(bytes.len)), .little);
    if (used < 256) @memset(keys[used..256], 0);
    try w.writeAll(std.mem.sliceAsBytes(keys[0..256]));
    for (0..groups) |j| {
        const group = words[j * 8 ..][0..8];
        var mask: u8 = 0;
        for (group, 0..) |word, i| mask |= @as(u8, @intFromBool(ranks[word] == 256)) << @intCast(i);
        try w.writeByte(mask);
        for (group) |word| {
            if (ranks[word] == 256) {
                try w.writeAll(std.mem.asBytes(&word));
            } else try w.writeByte(@intCast(ranks[word]));
        }
    }
    // The decoder fetches a full pair even for the last dictionary index.
    try w.writeByte(0);
    try w.writeAll(bytes[groups * 16 ..]);
    return true;
}

fn unpackPairs(p: *[*]const u8, dst: []u8) void {
    const dict: *align(1) const [256]u16 = @ptrCast(p.*);
    var src = p.* + 512;
    var at: u32 = 0;
    while (at + 16 <= dst.len) : (at += 16) {
        const mask = src[0];
        // Each earlier literal adds a byte. Count them in parallel across the mask.
        inline for (0..8) |i| {
            const off = 1 + i + @as(u32, @popCount(mask & ((1 << i) - 1)));
            const pair: *align(1) const u16 = @ptrCast(src + off);
            const literal = 0 -% @as(u16, (mask >> i) & 1);
            const out = ptr(u16, dst, at + @as(u32, 2 * i));
            out.* = (pair.* & literal) | (dict[src[off]] & ~literal);
        }
        src += 9 + @as(u32, @popCount(mask));
    }
    src += 1;
    @memcpy(dst[at..], src[0 .. dst.len - at]);
    p.* = src + (dst.len - at);
}

/// The input has the forwarding addresses and line positions from filterImage.
pub fn encode(arena: std.mem.Allocator, data: []u8, w: *Writer) !void {
    const kinds = try arena.alloc(Kind, data.len / 16);
    @memset(kinds, .other);
    var at: u32 = 16;
    var last: u32 = 0;
    while (at < data.len) : (at += ptr(heap.Header, data, at).size) {
        const h = ptr(heap.Header, data, at);
        switch (h.kind) {
            .string => kinds[at / 16] = if (h.flags == 0) .string else .symbol,
            .object => if (h.size == 64) {
                kinds[at / 16] = .object;
            },
            .raw => if (h.len == 0) {
                kinds[at / 16] = .raw;
            },
            .code => {
                kinds[at / 16] = .code;
                const c = ptr(heap.Code, data, at);
                kinds[c.code / 16] = .instructions;
                kinds[c.consts / 16] = .values;
                kinds[c.names / 16] = .values;
                kinds[c.lines / 16] = .lines;
                inline for (blocks) |field| {
                    const addr = @field(c, field);
                    @field(c, field) -%= last;
                    last = addr + ptr(heap.Header, data, addr).size;
                }
                c.text_start -%= c.pos;
                c.text_end -%= c.pos;
            },
        }
    }
    const frozen = ptr(u32, data, 0).*;
    const limit = at - frozen;
    try w.writeInt(u32, at, .little);
    try w.writeInt(u32, frozen, .little);
    var group = Group{ .columns = @splat(Writer.Allocating.init(arena)) };
    // Suffix costs and hash chains belong to one group, not the entire image.
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    at = 16;
    var start = at;
    var prev: Kind = .string;
    while (at < data.len) {
        const h = ptr(heap.Header, data, at);
        // Host scripts can exceed the compact columns. Preserve those blocks verbatim.
        const kind = kinds[at / 16];
        const payload = if (kind == .instructions) 2 * h.len else h.len;
        const exact = h.size == std.mem.alignForward(u32, payload + 16, 16);
        const compact = switch (kind) {
            .lines, .values => exact and h.len / 8 <= 255,
            .string, .symbol => exact and h.len <= 255 and (h.flags == 0 or h.flags == 2),
            .raw => h.size - 16 <= 65535,
            .instructions => exact and h.len <= 65535,
            else => true,
        };
        const k = if (compact) kind else .other;
        const strings_end = (prev == .string or prev == .symbol) and k != .symbol and k != .string;
        const full = at - start + h.size + count * 4 > limit;
        if (at != start and (full or at == frozen or (k == .code and prev != .code) or strings_end)) {
            try group.flush(scratch.allocator(), w, at, limit);
            _ = scratch.reset(.retain_capacity);
            start = at;
        }
        try group.append(k, h.*, data[at + 16 .. at + h.size]);
        prev = k;
        at += h.size;
    }
    try group.flush(scratch.allocator(), w, at, limit);
}

inline fn take(p: *[*]const u8, comptime T: type) T {
    const v = std.mem.readInt(T, p.*[0..@sizeOf(T)], .little);
    p.* += @sizeOf(T);
    return v;
}

const Input = struct {
    columns: [count][*]const u8,
    inline fn col(g: *Input, c: Column) *[*]const u8 {
        return &g.columns[@backingInt(c)];
    }
    fn copy(g: *Input, c: Column, dst: []u8) void {
        const p = g.col(c);
        @memcpy(dst, p.*[0..dst.len]);
        p.* += dst.len;
    }
};

/// Only jsimage's checked, embedded bytes reach this decoder. The first cell lends
/// its mutable suffix as scratch until restore copies the template over it.
pub fn decode(gpa: std.mem.Allocator, src: []const u8, memory: []u8) ![]u8 {
    var p = src.ptr;
    const top = take(&p, u32);
    const frozen = take(&p, u32);
    if (memory.len < top) return error.OutOfMemory;
    const data = try gpa.alloc(u8, top);
    errdefer gpa.free(data);
    @memset(data, 0);
    ptr(u32, data, 0).* = frozen;
    var at: u32 = 16;
    var last: u32 = 0;
    while (at < top) {
        const end = take(&p, u32);
        const scratch = memory[frozen..][0..take(&p, u32)];
        const size = take(&p, u32);
        if (size & paired != 0) {
            const bytes = memory[frozen + scratch.len ..][0 .. size ^ paired];
            unpackPairs(&p, bytes);
            try lz.decompress(bytes, scratch);
        } else {
            try lz.decompress(p[0..size], scratch);
            p += size;
        }
        var g: Input = undefined;
        var offsets: [*]const u8 = scratch.ptr;
        for (&g.columns) |*c| c.* = scratch.ptr + take(&offsets, u32);
        const stride = (g.col(.instructions).* - g.col(.code).*) / 64;
        while (at < end) {
            const k: Kind = @fromBackingInt(take(g.col(.kind), u8));
            const h = ptr(heap.Header, data, at);
            const x = data[at + 16 ..];
            const lens = g.col(.lengths);
            h.kind = .raw;
            switch (k) {
                .string, .symbol => {
                    h.kind = .string;
                    h.flags = if (k == .symbol) 2 else 0;
                    h.len = take(lens, u8);
                    g.copy(.strings, x[0..h.len]);
                },
                .object => {
                    h.kind = .object;
                    h.size = 64;
                    g.copy(.objects, x[0..48]);
                },
                .code => {
                    h.kind = .code;
                    h.size = 80;
                    const code = g.col(.code);
                    for (x[0..64], 0..) |*v, i| v.* = code.*[i * stride];
                    code.* += 1;
                    const c = ptr(heap.Code, data, at);
                    inline for (blocks) |field| {
                        @field(c, field) +%= last;
                        const addr = @field(c, field);
                        last = addr + ptr(heap.Header, data, addr).size;
                    }
                    c.text_start +%= c.pos;
                    c.text_end +%= c.pos;
                    const lines = ptr(heap.Header, data, c.lines);
                    var pc: u32 = 0;
                    var pos = c.pos;
                    var i = c.lines + 16;
                    while (i < c.lines + 16 + lines.len) : (i += 8) {
                        pc +%= ptr(u32, data, i).*;
                        pos +%= ptr(u32, data, i + 4).*;
                        ptr(u32, data, i).* = pc;
                        ptr(u32, data, i + 4).* = pos;
                    }
                },
                .instructions => {
                    const n: u32 = take(lens, u16);
                    h.len = n;
                    h.size = (2 * n + 31) & ~@as(u32, 15);
                    g.copy(.instructions, x[0..n]);
                    @memset(x[n..][0..n], 255);
                    var expected: u8 = 0;
                    var i: u32 = 0;
                    while (i < n) : (i += bc.size(@fromBackingInt(x[i]))) {
                        const depth = take(g.col(.registers), u8) +% expected;
                        x[n + i] = depth;
                        expected = depth +% effects[x[i]];
                    }
                },
                .lines => {
                    h.len = @as(u32, take(lens, u8)) * 8;
                    var i: u32 = 0;
                    while (i < h.len) : (i += 4) {
                        const v = take(g.col(.lines), u8);
                        ptr(u32, x, i).* = if (v == 255) take(g.col(.wide), u32) else v;
                    }
                },
                .values => {
                    h.flags = 1;
                    h.len = @as(u32, take(lens, u8)) * 8;
                    var i: u32 = 0;
                    while (i < std.mem.alignForward(u32, h.len, 16)) : (i += 8) {
                        const tag = take(g.col(.tags), u8);
                        ptr(u64, x, i).* = if (tag == 255) take(g.col(.wide), u64) else 0xfff9000000000000 | (@as(u64, tag) << 32) |
                            (@as(u64, take(g.col(.refs), u16)) << 4);
                    }
                },
                .raw => {
                    h.flags = take(lens, u8);
                    const len: u32 = take(lens, u16);
                    h.size = 16 + len;
                    g.copy(.raw, x[0..len]);
                },
                .other => {
                    g.copy(.other, data[at..][0..16]);
                    g.copy(.other, x[0 .. h.size - 16]);
                },
            }
            if (h.size == 0) h.size = (h.len + 31) & ~@as(u32, 15);
            h.forward ^= at;
            at += h.size;
        }
    }
    return data;
}
