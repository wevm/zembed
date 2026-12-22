//! Prefixes every symbol that the C runtime and its extensions define, in ELF and Mach-O
//! objects for native cores. A host links its own libc, libc++ and compiler-rt beside the
//! core, so the runtime's `malloc`, `printf`, `std::` and `__cxa_throw` must never bind to or
//! replace the host's.
//!
//! Usage: `capi_prefix PREFIX IN OUT [IN OUT]...`. The tool collects the names that any input
//! defines with global or weak binding, then renames each definition and reference to those
//! names in every input. Names that start with `zembed_`, `Py` or `_Py` keep their names,
//! since the bridge's Zig side defines or reads them: the runtime's hooks, the bridge's C
//! statics and the C API itself. References to names that no input defines, such as
//! `_Unwind_*`, also keep their names. A renamed string goes at the end of a new string table,
//! so the old table and its shared suffixes stay intact.
const std = @import("std");
const assert = std.debug.assert;

/// The prefixes of names the bridge's Zig side shares with C, which keep their names.
const kept = [_][]const u8{ "zembed_", "Py", "_Py" };

const Format = enum { elf, macho };

/// One symbol name in an object: where its string table offset lives and the name itself.
const Entry = struct { offset_at: usize, name: []const u8, defined: bool };

const Object = struct {
    bytes: []u8,
    format: Format,
    entries: []const Entry,
    /// The file offset of the word that holds the string table's offset, and of its size.
    table_offset_at: usize,
    table_size_at: usize,
    table: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or (args.len - 2) % 2 != 0) return error.Usage;
    const prefix = args[1];
    const cwd = std.Io.Dir.cwd();
    const count = (args.len - 2) / 2;
    const objects = try arena.alloc(Object, count);
    var defined: std.StringHashMapUnmanaged(void) = .empty;
    for (objects, 0..) |*object, i| {
        const bytes = try cwd.readFileAlloc(init.io, args[2 + 2 * i], arena, .limited(512 << 20));
        object.* = try parse(arena, bytes);
        for (object.entries) |entry| {
            if (entry.defined and !isKept(bare(object.format, entry.name)))
                try defined.put(arena, entry.name, {});
        }
    }
    for (objects, 0..) |object, i| {
        const out = try rename(arena, object, prefix, &defined);
        try cwd.writeFile(init.io, .{ .sub_path = args[3 + 2 * i], .data = out });
    }
}

/// Whether a defined name keeps its name, because Zig code outside the inputs uses it.
fn isKept(name: []const u8) bool {
    for (kept) |start| if (std.mem.startsWith(u8, name, start)) return true;
    assert(name.len > 0);
    return false;
}

/// Returns a name without Mach-O's leading underscore.
fn bare(format: Format, name: []const u8) []const u8 {
    if (format == .macho and name.len > 0 and name[0] == '_') return name[1..];
    return name;
}

fn parse(arena: std.mem.Allocator, bytes: []u8) !Object {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) return parseElf(arena, bytes);
    if (bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == 0xfeedfacf)
        return parseMachO(arena, bytes);
    return error.UnsupportedObject;
}

fn readAt(comptime T: type, bytes: []const u8, at: usize) !T {
    if (at + @sizeOf(T) > bytes.len) return error.Truncated;
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// Reads the symbol table of a little-endian ELF64 relocatable object.
fn parseElf(arena: std.mem.Allocator, bytes: []u8) !Object {
    if (bytes[4] != 2 or bytes[5] != 1) return error.UnsupportedObject;
    const shoff: usize = @intCast(try readAt(u64, bytes, 0x28));
    const shentsize = try readAt(u16, bytes, 0x3a);
    const shnum = try readAt(u16, bytes, 0x3c);
    if (shentsize != 64) return error.UnsupportedObject;
    for (0..shnum) |i| {
        const header = shoff + i * 64;
        if (try readAt(u32, bytes, header + 4) != 2) continue; // SHT_SYMTAB
        const offset: usize = @intCast(try readAt(u64, bytes, header + 0x18));
        const size: usize = @intCast(try readAt(u64, bytes, header + 0x20));
        const link = try readAt(u32, bytes, header + 0x28);
        const strtab = shoff + @as(usize, link) * 64;
        const table_at: usize = @intCast(try readAt(u64, bytes, strtab + 0x18));
        const table_size: usize = @intCast(try readAt(u64, bytes, strtab + 0x20));
        if (table_at + table_size > bytes.len or offset + size > bytes.len) return error.Truncated;
        const table = bytes[table_at..][0..table_size];
        var entries: std.ArrayList(Entry) = .empty;
        for (0..size / 24) |s| {
            const at = offset + s * 24;
            const name_at = try readAt(u32, bytes, at);
            const binding = bytes[at + 4] >> 4;
            const shndx = try readAt(u16, bytes, at + 6);
            if (name_at == 0 or (binding != 1 and binding != 2)) continue; // global or weak
            try entries.append(arena, .{
                .offset_at = at,
                .name = try nameAt(table, name_at),
                .defined = shndx != 0,
            });
        }
        return .{
            .bytes = bytes,
            .format = .elf,
            .entries = entries.items,
            .table_offset_at = strtab + 0x18,
            .table_size_at = strtab + 0x20,
            .table = table,
        };
    }
    return error.NoSymbolTable;
}

/// Reads the symbol table of a 64-bit Mach-O object.
fn parseMachO(arena: std.mem.Allocator, bytes: []u8) !Object {
    const ncmds = try readAt(u32, bytes, 16);
    var at: usize = 32;
    for (0..ncmds) |_| {
        const cmd = try readAt(u32, bytes, at);
        const size = try readAt(u32, bytes, at + 4);
        if (cmd == 2) { // LC_SYMTAB
            const symoff = try readAt(u32, bytes, at + 8);
            const nsyms = try readAt(u32, bytes, at + 12);
            const stroff = try readAt(u32, bytes, at + 16);
            const strsize = try readAt(u32, bytes, at + 20);
            if (@as(usize, stroff) + strsize > bytes.len) return error.Truncated;
            const table = bytes[stroff..][0..strsize];
            var entries: std.ArrayList(Entry) = .empty;
            for (0..nsyms) |s| {
                const entry = @as(usize, symoff) + s * 16;
                const name_at = try readAt(u32, bytes, entry);
                const kind = try readAt(u8, bytes, entry + 4);
                const value = try readAt(u64, bytes, entry + 8);
                if (name_at == 0 or kind & 0xe0 != 0 or kind & 1 == 0) continue; // N_STAB, N_EXT
                const undefined_kind = kind & 0x0e == 0;
                try entries.append(arena, .{
                    .offset_at = entry,
                    .name = try nameAt(table, name_at),
                    .defined = !undefined_kind or value != 0,
                });
            }
            return .{
                .bytes = bytes,
                .format = .macho,
                .entries = entries.items,
                .table_offset_at = at + 16,
                .table_size_at = at + 20,
                .table = table,
            };
        }
        at += size;
    }
    return error.NoSymbolTable;
}

fn nameAt(table: []const u8, at: u32) ![]const u8 {
    if (at >= table.len) return error.BadName;
    const end = std.mem.indexOfScalarPos(u8, table, at, 0) orelse return error.BadName;
    return table[at..end];
}

/// Returns the object with a new string table appended: the old table, then each renamed
/// name once, with every renamed symbol pointing at its new string.
fn rename(
    arena: std.mem.Allocator,
    object: Object,
    prefix: []const u8,
    defined: *const std.StringHashMapUnmanaged(void),
) ![]const u8 {
    const alignment: usize = if (object.format == .macho) 8 else 1;
    const table_at = std.mem.alignForward(usize, object.bytes.len, alignment);
    var table: std.ArrayList(u8) = .empty;
    try table.appendSlice(arena, object.table);
    var placed: std.StringHashMapUnmanaged(u32) = .empty;
    for (object.entries) |entry| {
        if (!defined.contains(entry.name)) continue;
        const slot = try placed.getOrPut(arena, entry.name);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(table.items.len);
            const underscore = bare(object.format, entry.name).len != entry.name.len;
            if (underscore) try table.append(arena, '_');
            try table.appendSlice(arena, prefix);
            try table.appendSlice(arena, bare(object.format, entry.name));
            try table.append(arena, 0);
        }
        std.mem.writeInt(u32, object.bytes[entry.offset_at..][0..4], slot.value_ptr.*, .little);
    }
    if (placed.count() == 0) return object.bytes;
    switch (object.format) {
        .elf => {
            const bytes = object.bytes;
            std.mem.writeInt(u64, bytes[object.table_offset_at..][0..8], table_at, .little);
            std.mem.writeInt(u64, bytes[object.table_size_at..][0..8], table.items.len, .little);
        },
        .macho => {
            const padded = std.mem.alignForward(usize, table.items.len, 8);
            try table.appendNTimes(arena, 0, padded - table.items.len);
            const bytes = object.bytes;
            const offset: u32 = @intCast(table_at);
            const size: u32 = @intCast(table.items.len);
            std.mem.writeInt(u32, bytes[object.table_offset_at..][0..4], offset, .little);
            std.mem.writeInt(u32, bytes[object.table_size_at..][0..4], size, .little);
        },
    }
    const out = try arena.alloc(u8, table_at + table.items.len);
    @memcpy(out[0..object.bytes.len], object.bytes);
    @memset(out[object.bytes.len..table_at], 0);
    @memcpy(out[table_at..], table.items);
    assert(out.len >= object.bytes.len);
    return out;
}
