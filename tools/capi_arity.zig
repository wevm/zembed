//! Writes the arity table of one C or C++ source compiled for wasm. Wasm traps when a
//! `call_indirect` names a type other than the callee's, and C extensions cast callbacks to
//! other signatures, so the bridge looks up each callback's parameter count before it calls.
//!
//! Usage: `capi_arity OBJECT SOURCE INDEX OUT`. The tool reads OBJECT's linking section and
//! relocations, finds each defined function whose address the code takes, and writes OUT: a
//! source that includes SOURCE and appends `zembed_rt_arity_INDEX`, pairs of 32-bit words
//! (function, parameter count) that end in a zero pair. The registry lists every table, and
//! the runtime's `zembed_rt_arity` searches them.
const std = @import("std");
const Reader = std.Io.Reader;
const assert = std.debug.assert;

const symbol_table: u8 = 8;
const undefined_flag: u32 = 0x10;
const explicit_name: u32 = 0x40;
/// Relocation types whose target is a function's table index.
const table_index = [_]u8{ 1, 2, 12, 18, 19, 24 };
/// Relocation types that carry an addend.
const with_addend = [_]u8{ 3, 4, 5, 8, 9, 11, 14, 15, 16, 17, 21, 22, 23, 25 };

const Symbol = struct { kind: u8, flags: u32, index: u32, name: []const u8 };
const Taken = struct { name: []const u8, params: u32 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(init.io, args[1], arena, .limited(256 << 20));
    const taken = try addressTaken(arena, bytes);
    var out: std.Io.Writer.Allocating = .init(arena);
    // The wrapper lives in another directory, so it names the source by its absolute path.
    const source = try cwd.realPathFileAlloc(init.io, args[2], arena);
    try wrapper(&out.writer, source, args[3], taken);
    try cwd.writeFile(init.io, .{ .sub_path = args[4], .data = out.written() });
}

/// Writes a source that includes `source` and appends its table as assembly, which names
/// static functions and C++ mangled names alike.
fn wrapper(w: *std.Io.Writer, source: []const u8, index: []const u8, taken: []const Taken) !void {
    assert(source.len > 0);
    assert(index.len > 0);
    try w.print("#include \"{s}\"\n", .{source});
    try w.print(
        "__asm__(\".section .rodata.zembed_rt_arity_{0s},\\\"\\\",@\\n" ++
            ".globl zembed_rt_arity_{0s}\\n.p2align 2\\nzembed_rt_arity_{0s}:\\n\"\n",
        .{index},
    );
    for (taken) |entry| {
        try w.print("\".int32 {s}\\n.int32 {d}\\n\"\n", .{ entry.name, entry.params });
    }
    try w.print(
        "\".int32 0\\n.int32 0\\n.size zembed_rt_arity_{s}, {d}\\n.text\\n\");\n",
        .{ index, 8 * (taken.len + 1) },
    );
}

/// Returns the defined functions whose table index the object's relocations take, with
/// their parameter counts, sorted by name.
fn addressTaken(arena: std.mem.Allocator, bytes: []const u8) ![]const Taken {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], "\x00asm")) return error.NotWasm;
    var types: std.ArrayList(u32) = .empty;
    var functions: std.ArrayList(u32) = .empty;
    var symbols: std.ArrayList(Symbol) = .empty;
    var taken: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    var imported: u32 = 0;
    var r = Reader.fixed(bytes[8..]);
    while (r.seek < r.buffer.len) {
        const id = try r.takeByte();
        var section = Reader.fixed(try r.take(try r.takeLeb128(u32)));
        switch (id) {
            1 => try readTypes(arena, &section, &types),
            2 => imported = try countImports(&section),
            3 => for (0..try section.takeLeb128(u32)) |_| {
                try functions.append(arena, try section.takeLeb128(u32));
            },
            0 => {
                const name = try section.take(try section.takeLeb128(u32));
                if (std.mem.eql(u8, name, "linking")) try readLinking(arena, &section, &symbols);
                if (std.mem.startsWith(u8, name, "reloc.")) {
                    try readRelocations(arena, &section, &taken);
                }
            },
            else => {},
        }
    }
    var out: std.ArrayList(Taken) = .empty;
    for (taken.keys()) |at| {
        if (at >= symbols.items.len) return error.BadSymbol;
        const s = symbols.items[at];
        if (s.kind != 0 or s.flags & undefined_flag != 0 or s.index < imported) continue;
        if (!identifier(s.name)) continue;
        const local = s.index - imported;
        if (local >= functions.items.len) return error.BadFunction;
        if (functions.items[local] >= types.items.len) return error.BadFunction;
        try out.append(arena, .{ .name = s.name, .params = types.items[functions.items[local]] });
    }
    std.mem.sortUnstable(Taken, out.items, {}, lessByName);
    return out.items;
}

fn lessByName(_: void, a: Taken, b: Taken) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn readTypes(arena: std.mem.Allocator, r: *Reader, types: *std.ArrayList(u32)) !void {
    for (0..try r.takeLeb128(u32)) |_| {
        if (try r.takeByte() != 0x60) return error.BadType;
        const params = try r.takeLeb128(u32);
        _ = try r.take(params);
        _ = try r.take(try r.takeLeb128(u32));
        try types.append(arena, params);
    }
}

fn countImports(r: *Reader) !u32 {
    var functions: u32 = 0;
    for (0..try r.takeLeb128(u32)) |_| {
        _ = try r.take(try r.takeLeb128(u32));
        _ = try r.take(try r.takeLeb128(u32));
        switch (try r.takeByte()) {
            0 => {
                _ = try r.takeLeb128(u32);
                functions += 1;
            },
            1 => {
                _ = try r.takeByte();
                try skipLimits(r);
            },
            2 => try skipLimits(r),
            3 => _ = try r.take(2),
            else => {
                _ = try r.takeByte();
                _ = try r.takeLeb128(u32);
            },
        }
    }
    return functions;
}

fn skipLimits(r: *Reader) !void {
    const flags = try r.takeByte();
    _ = try r.takeLeb128(u64);
    if (flags & 1 != 0) _ = try r.takeLeb128(u64);
}

fn readLinking(arena: std.mem.Allocator, r: *Reader, symbols: *std.ArrayList(Symbol)) !void {
    _ = try r.takeLeb128(u32);
    while (r.seek < r.buffer.len) {
        const kind = try r.takeByte();
        var body = Reader.fixed(try r.take(try r.takeLeb128(u32)));
        if (kind != symbol_table) continue;
        for (0..try body.takeLeb128(u32)) |_| try symbols.append(arena, try readSymbol(&body));
    }
}

fn readSymbol(r: *Reader) !Symbol {
    const kind = try r.takeByte();
    const flags = try r.takeLeb128(u32);
    switch (kind) {
        1 => {
            const name = try r.take(try r.takeLeb128(u32));
            if (flags & undefined_flag == 0) {
                for (0..3) |_| _ = try r.takeLeb128(u32);
            }
            return .{ .kind = kind, .flags = flags, .index = 0, .name = name };
        },
        3 => return .{ .kind = kind, .flags = flags, .index = try r.takeLeb128(u32), .name = "" },
        else => {
            const index = try r.takeLeb128(u32);
            const named = flags & undefined_flag == 0 or flags & explicit_name != 0;
            const name = if (named) try r.take(try r.takeLeb128(u32)) else "";
            return .{ .kind = kind, .flags = flags, .index = index, .name = name };
        },
    }
}

fn readRelocations(
    arena: std.mem.Allocator,
    r: *Reader,
    taken: *std.AutoArrayHashMapUnmanaged(u32, void),
) !void {
    _ = try r.takeLeb128(u32);
    for (0..try r.takeLeb128(u32)) |_| {
        const kind = try r.takeByte();
        _ = try r.takeLeb128(u32);
        const symbol = try r.takeLeb128(u32);
        if (std.mem.indexOfScalar(u8, &with_addend, kind) != null) _ = try r.takeLeb128(i64);
        if (std.mem.indexOfScalar(u8, &table_index, kind) != null) try taken.put(arena, symbol, {});
    }
}

/// Reports whether an assembler can name the symbol without quotes.
fn identifier(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
