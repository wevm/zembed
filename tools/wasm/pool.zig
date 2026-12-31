//! `pool IN.wasm OUT.wasm` keeps each constant that a module repeats in an immutable global, and reads
//! it there. A `global.get` takes 2 or 3 bytes, where an address above the 16 MiB stack takes 5, the
//! tag of a JavaScript value 9 to 11, and a vector 18. A vector of zeros becomes a splat of 4 bytes.
//! `wasm-opt` folds both back, so this runs after it, and after the packer.
//!
//! `pool --self-test` rewrites a small module.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

/// The first index that takes two bytes, and the first that this does not use.
const near = 128;
const globals_max = 1024;

const Section = struct { id: u8, body: []const u8 };
const Constant = struct {
    bytes: []const u8,
    uses: u32,
    /// Its global, or 0 while it stays in the code.
    index: u32 = 0,

    /// The bytes that a global saves when each use takes `size`. The global holds its type, its
    /// value and an end.
    fn saved(constant: *const Constant, size: u32) i64 {
        const len: i64 = @intCast(constant.bytes.len);
        return @as(i64, constant.uses) * (len - size) - (len + 3);
    }
};
const Pool = std.StringArrayHashMapUnmanaged(Constant);

const Reader = struct {
    data: []const u8,
    at: u32 = 0,

    fn byte(r: *Reader) !u8 {
        if (r.at >= r.data.len) return error.Truncated;
        defer r.at += 1;
        return r.data[r.at];
    }

    fn int(r: *Reader) !u32 {
        var value: u64 = 0;
        for (0..5) |group| {
            const b = try r.byte();
            value |= @as(u64, b & 127) << @intCast(group * 7);
            if (b < 128) return std.math.cast(u32, value) orelse error.LargeInteger;
        }
        return error.LargeInteger;
    }

    /// Skips an integer of up to 64 bits.
    fn skipInt(r: *Reader) !void {
        for (0..10) |_| if (try r.byte() < 128) return;
        return error.LargeInteger;
    }

    fn skip(r: *Reader, count: u32) !void {
        if (count > r.data.len - r.at) return error.Truncated;
        r.at += count;
    }

    fn take(r: *Reader, count: u32) ![]const u8 {
        const from = r.at;
        try r.skip(count);
        return r.data[from..r.at];
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--self-test")) return selfTest(arena);
    if (args.len != 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const module = try cwd.readFileAlloc(init.io, args[1], arena, .limited(64 << 20));
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = try rewrite(arena, module) });
}

fn rewrite(arena: Allocator, module: []const u8) ![]const u8 {
    const magic = "\x00asm\x01\x00\x00\x00";
    if (!std.mem.startsWith(u8, module, magic)) return error.NotAModule;
    var sections: std.ArrayList(Section) = .empty;
    var r: Reader = .{ .data = module, .at = magic.len };
    var code: ?[]const u8 = null;
    var globals: ?[]const u8 = null;
    while (r.at < module.len) {
        const id = try r.byte();
        const body = try r.take(try r.int());
        try sections.append(arena, .{ .id = id, .body = body });
        // An imported global comes before the module's own, and this counts only those.
        if (id == 2 and try importsGlobal(body)) return error.ImportedGlobal;
        if (id == 6) globals = body;
        if (id == 10) code = body;
    }
    var pool: Pool = .empty;
    try walk(arena, code orelse return error.NoCode, &pool, null);
    const known = globals orelse return error.NoGlobals;
    var head: Reader = .{ .data = known };
    const first = try head.int();
    // Index 0 means that a constant stays where it is.
    if (first == 0) return error.NoGlobals;
    const added = try choose(arena, &pool, first);

    var out: Bytes = .empty;
    try out.appendSlice(arena, magic);
    for (sections.items) |section| {
        var body: Bytes = .empty;
        switch (section.id) {
            6 => {
                try writeInt(arena, &body, first + @as(u32, @intCast(added.len)));
                try body.appendSlice(arena, known[head.at..]);
                for (added) |constant| {
                    const kind: u8 = switch (constant.bytes[0]) {
                        0x41 => 0x7f,
                        0x42 => 0x7e,
                        0x44 => 0x7c,
                        0xfd => 0x7b,
                        else => unreachable,
                    };
                    try body.appendSlice(arena, &.{ kind, 0 });
                    try body.appendSlice(arena, constant.bytes);
                    try body.append(arena, 0x0b);
                }
            },
            10 => try walk(arena, section.body, &pool, &body),
            else => try body.appendSlice(arena, section.body),
        }
        try out.append(arena, section.id);
        try writeInt(arena, &out, @intCast(body.items.len));
        try out.appendSlice(arena, body.items);
    }
    std.debug.print("pool: {d} constants, {d} to {d} bytes\n", .{ added.len, module.len, out.items.len });
    return out.items;
}

/// Gives an index to the constants that a global makes shorter, those that save the most first.
fn choose(arena: Allocator, pool: *Pool, first: u32) ![]const Constant {
    var chosen: std.ArrayList(Constant) = .empty;
    var next = first;
    for ([_]u32{ 2, 3 }) |size| {
        var order: std.ArrayList(*Constant) = .empty;
        for (pool.values()) |*constant| {
            if (constant.index == 0 and constant.saved(size) > 0) try order.append(arena, constant);
        }
        std.mem.sort(*Constant, order.items, size, struct {
            fn before(width: u32, a: *Constant, b: *Constant) bool {
                const x = a.saved(width);
                const y = b.saved(width);
                return if (x != y) x > y else std.mem.lessThan(u8, a.bytes, b.bytes);
            }
        }.before);
        const end: u32 = if (size == 2) near else globals_max;
        for (order.items) |constant| {
            if (next >= end) break;
            constant.index = next;
            next += 1;
            try chosen.append(arena, constant.*);
        }
    }
    assert(chosen.items.len == next - first);
    return chosen.items;
}

/// Counts the constants of the code section in `pool`, or writes the section with `out` set.
fn walk(arena: Allocator, code: []const u8, pool: *Pool, out: ?*Bytes) !void {
    var r: Reader = .{ .data = code };
    const count = try r.int();
    if (out) |to| try writeInt(arena, to, count);
    for (0..count) |_| {
        const body = try r.take(try r.int());
        var edited: Bytes = .empty;
        var f: Reader = .{ .data = body };
        for (0..try f.int()) |_| {
            _ = try f.int();
            _ = try f.byte();
        }
        try edited.appendSlice(arena, body[0..f.at]);
        while (f.at < body.len) {
            const from = f.at;
            const opcode = try f.byte();
            try skipOperands(&f, opcode);
            const bytes = body[from..f.at];
            const vector = opcode == 0xfd and bytes.len == 18 and bytes[1] == 12;
            const constant = vector or opcode == 0x41 or opcode == 0x42 or opcode == 0x44;
            if (vector and std.mem.allEqual(u8, bytes[2..], 0)) {
                // i64.const 0, i64x2.splat
                try edited.appendSlice(arena, &.{ 0x42, 0, 0xfd, 0x12 });
            } else if (!constant or bytes.len <= 2) {
                try edited.appendSlice(arena, bytes);
            } else if (out == null) {
                const entry = try pool.getOrPut(arena, bytes);
                if (!entry.found_existing) entry.value_ptr.* = .{ .bytes = bytes, .uses = 0 };
                entry.value_ptr.uses += 1;
            } else {
                const index = pool.get(bytes).?.index;
                assert(index < globals_max);
                if (index == 0) {
                    try edited.appendSlice(arena, bytes);
                } else {
                    try edited.append(arena, 0x23);
                    try writeInt(arena, &edited, index);
                }
            }
        }
        if (out) |to| {
            try writeInt(arena, to, @intCast(edited.items.len));
            try to.appendSlice(arena, edited.items);
        }
    }
    if (r.at != code.len) return error.TrailingBytes;
}

fn importsGlobal(section: []const u8) !bool {
    var r: Reader = .{ .data = section };
    for (0..try r.int()) |_| {
        try r.skip(try r.int());
        try r.skip(try r.int());
        switch (try r.byte()) {
            0 => _ = try r.int(),
            3 => return true,
            else => return error.UnknownImport,
        }
    }
    return false;
}

fn skipOperands(r: *Reader, opcode: u8) !void {
    switch (opcode) {
        // A block's type, a branch, a call, a local, a global, and `ref.func`.
        0x02...0x04, 0x0c, 0x0d, 0x10, 0x12, 0x20...0x26, 0x41, 0x42, 0xd0, 0xd2 => try r.skipInt(),
        0x0e => for (0..try r.int() + 1) |_| try r.skipInt(),
        0x11, 0x13, 0x28...0x3e => {
            try r.skipInt();
            try r.skipInt();
        },
        0x1c => try r.skip(try r.int()),
        0x3f, 0x40 => try r.skip(1),
        0x43 => try r.skip(4),
        0x44 => try r.skip(8),
        0xfc => switch (try r.int()) {
            0...7 => {},
            8, 10, 12, 14 => {
                try r.skipInt();
                try r.skipInt();
            },
            9, 11, 13, 15...17 => try r.skipInt(),
            else => return error.UnknownInstruction,
        },
        0xfd => switch (try r.int()) {
            0...11, 92, 93 => {
                try r.skipInt();
                try r.skipInt();
            },
            12, 13 => try r.skip(16),
            21...34 => try r.skip(1),
            84...91 => {
                try r.skipInt();
                try r.skipInt();
                try r.skip(1);
            },
            else => {},
        },
        0x00, 0x01, 0x05, 0x0b, 0x0f, 0x1a, 0x1b, 0x45...0xc4, 0xd1 => {},
        else => return error.UnknownInstruction,
    }
}

fn writeInt(arena: Allocator, out: *Bytes, value: u32) !void {
    var rest = value;
    while (rest >= 128) : (rest >>= 7) try out.append(arena, @intCast(rest & 127 | 128));
    try out.append(arena, @intCast(rest));
}

fn zeros(comptime count: u32) *const [count]u8 {
    return &@as([count]u8, @splat(0));
}

/// Rewrites a module written by hand. Its first function adds one constant of 6 bytes four times and
/// a vector of zeros. Its second holds the constant behind a table of 32 arms, beside a constant of 2
/// bytes that stays. The table's last label would read as an `f64.const`. No engine loads the module.
fn selfTest(arena: Allocator) !void {
    const mark = "\x42\x80\x80\x80\x80\x70";
    const types = "\x01\x05\x01\x60\x00\x01\x7e" ++ "\x03\x03\x02\x00\x00";
    const table = "\x00\x02\x40\x41\x00\x0e\x20" ++ zeros(32) ++ "\x44" ++ "\x0b" ++ mark ++ "\x0b";
    const pooled = "\x00\x02\x40\x41\x00\x0e\x20" ++ zeros(32) ++ "\x44" ++ "\x0b" ++ "\x23\x01" ++ "\x0b";
    const sum = "\x7c";
    const before = "\x00" ++ "\xfd\x0c" ++ zeros(16) ++ "\xfd\x1d\x00" ++ mark ++ sum ++ mark ++ sum ++ mark ++ sum ++ mark ++ sum ++ "\x0b";
    const after = "\x00" ++ "\x42\x00\xfd\x12" ++ "\xfd\x1d\x00" ++ "\x23\x01\x7c\x23\x01\x7c\x23\x01\x7c\x23\x01\x7c" ++ "\x0b";
    const magic = "\x00asm\x01\x00\x00\x00" ++ types;
    const stack = "\x7f\x01\x41\x00\x0b";
    const constant = "\x7e\x00" ++ mark ++ "\x0b";
    const given = magic ++ "\x06\x06\x01" ++ stack ++
        std.fmt.comptimePrint("\x0a{c}\x02{c}", .{ before.len + table.len + 3, before.len }) ++ before ++
        std.fmt.comptimePrint("{c}", .{table.len}) ++ table;
    const wanted = magic ++ "\x06\x0f\x02" ++ stack ++ constant ++
        std.fmt.comptimePrint("\x0a{c}\x02{c}", .{ after.len + pooled.len + 3, after.len }) ++ after ++
        std.fmt.comptimePrint("{c}", .{pooled.len}) ++ pooled;
    const made = try rewrite(arena, given);
    if (!std.mem.eql(u8, made, wanted)) {
        std.debug.print("made   {x}\nwanted {x}\n", .{ made, wanted });
        return error.WrongModule;
    }
    // Every shorter prefix is refused, so no read passes the end.
    for (magic.len + 1..given.len) |length| {
        if (rewrite(arena, given[0..length])) |_| return error.AcceptedPrefix else |_| {}
    }
}
